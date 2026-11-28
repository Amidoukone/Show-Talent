import 'dart:io';

import 'package:adfoot/models/event.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/offre.dart';
import 'package:adfoot/models/user.dart';
import 'package:flutter_test/flutter_test.dart';

String _read(String path) => File(path).readAsStringSync();

/// Les chaines d'une fonction `function <nom>() { return [ ... ]; }` des
/// regles.
Set<String> _rulesList(String rules, String name) {
  final start = rules.indexOf('function $name()');
  expect(start, greaterThan(-1), reason: '$name doit exister');
  final end = rules.indexOf('];', start);
  expect(end, greaterThan(start));

  return RegExp(r'"([^"]+)"')
      .allMatches(rules.substring(start, end))
      .map((match) => match.group(1)!)
      .toSet();
}

/// Les chaines d'un `export const <nom> ... = [ ... ]` cote serveur.
Set<String> _serverList(String source, String name) {
  final match = RegExp(
    'export const $name[^=]*= \\[(.*?)\\]',
    dotAll: true,
  ).firstMatch(source);

  expect(match, isNotNull, reason: '$name a disparu du serveur');

  return RegExp('"([^"]+)"')
      .allMatches(match!.group(1)!)
      .map((m) => m.group(1)!)
      .toSet();
}

AppUser _author() => AppUser.fromMap(<String, dynamic>{
  'uid': 'club-1',
  'nom': 'AS Bamako',
  'role': 'club',
  'email': 'contact@asbamako.ml',
});

Offre _offer() => Offre(
  id: 'offer-1',
  titre: 'Recherche lateral gauche',
  description: 'Essais en janvier.',
  dateDebut: DateTime.utc(2027, 1, 5),
  dateFin: DateTime.utc(2027, 1, 20),
  recruteur: _author(),
  candidats: const <AppUser>[],
  statut: 'ouverte',
  dateCreation: DateTime.utc(2026, 11, 19),
  localisation: 'Bamako',
  remuneration: 'A discuter',
  positionCodes: const <FootballPosition>[],
  ageCategories: const <AgeCategory>[],
  clubLevel: ClubLevel.amateur,
  pieceJointeUrl: 'gs://bucket/offres/offer-1.pdf',
  vues: 0,
  viewedBy: const <String>[],
  archivedAt: null,
  lastUpdated: null,
);

Event _event() => Event(
  id: 'event-1',
  titre: 'Detection U17',
  description: 'Inscriptions sur place.',
  dateDebut: DateTime.utc(2027, 2, 1),
  dateFin: DateTime.utc(2027, 2, 2),
  organisateur: _author(),
  participants: const <AppUser>[],
  statut: 'ouvert',
  lieu: 'Stade Modibo Keita',
  estPublic: true,
  createdAt: DateTime.utc(2026, 11, 19),
  positionCodes: const <FootballPosition>[],
  ageCategories: const <AgeCategory>[],
  clubLevel: ClubLevel.academy,
  capaciteMax: 40,
  tags: const <String>['detection'],
  streamingUrl: 'https://example.org/live',
  flyerUrl: 'https://example.org/flyer.jpg',
  views: 0,
  viewedBy: const <String>[],
  archivedAt: DateTime.utc(2027, 3, 1),
  lastUpdated: DateTime.utc(2026, 11, 19),
);

void main() {
  final rules = _read('firestore.rules');

  group('les cles ecrites sont exactement celles que la regle admet', () {
    test('une offre publiee passe la liste blanche', () {
      // Le piege que ce test existe pour fermer : un champ ajoute au modele
      // sans etre ajoute a la regle fait echouer *toute* la publication, pas
      // seulement ce champ, et le formulaire repond « permission refusee » a
      // un recruteur qui n'a rien fait de mal.
      final written = _offer().toMap().keys.toSet()..add('lastUpdated');
      final allowed = _rulesList(rules, 'offerKeys');

      expect(written.difference(allowed), isEmpty);
      // Et l'inverse : une cle admise que plus rien n'ecrit est une porte
      // ouverte sans usage.
      expect(allowed.difference(written), isEmpty);
    });

    test('un evenement publie passe la liste blanche', () {
      final written = _event().toMap().keys.toSet()..add('lastUpdated');
      final allowed = _rulesList(rules, 'eventKeys');

      expect(written.difference(allowed), isEmpty);
      expect(allowed.difference(written), isEmpty);
    });

    test('le bloc d auteur est le meme aux trois endroits', () {
      // Le mobile ecrit, la regle borne, le serveur nettoie. Trois copies de
      // la meme liste, et une divergence se paie differemment a chaque
      // endroit : une publication refusee, une cle admise sans usage, ou une
      // adresse e-mail laissee dans un document que tout compte connecte lit.
      final mobile = _author().toEmbeddedMap().keys.toSet();
      final allowed = _rulesList(rules, 'embeddedOwnerKeys');
      final server = _serverList(
        _read('functions/src/opportunity_redaction.ts'),
        'EMBEDDED_OWNER_KEYS',
      );

      expect(allowed, mobile);
      expect(server, mobile);
      // Les coordonnees n'y sont pas, et c'est tout l'objet de la liste.
      for (final key in const <String>['email', 'phone']) {
        expect(mobile, isNot(contains(key)), reason: key);
      }
    });
  });

  group('le texte libre est controle des deux cotes', () {
    final server = _read('functions/src/opportunity_redaction.ts');

    test('les champs scannes existent sur le document', () {
      final offerFields = _serverList(server, 'OFFER_SCANNED_FIELDS');
      final eventFields = _serverList(server, 'EVENT_SCANNED_FIELDS');

      expect(offerFields, isNotEmpty);
      expect(
        offerFields.difference(_offer().toMap().keys.toSet()),
        isEmpty,
        reason: 'un champ scanne qui n existe pas ne protege rien',
      );
      expect(eventFields.difference(_event().toMap().keys.toSet()), isEmpty);
    });

    test('l exemption du champ de salaire est declaree des deux cotes', () {
      // « 1 500 000 FCFA par mois » compte sept chiffres, soit le seuil
      // telephonique, et la remuneration est le champ dont la raison d etre
      // est de porter un nombre. Si l exemption n existait que d un cote, le
      // formulaire refuserait un salaire que le serveur accepte, ou
      // l inverse.
      expect(server, contains('MONEY_FIELDS'));
      expect(_serverList(server, 'MONEY_FIELDS'), {'remuneration'});
      expect(
        _read('functions/src/contact_redaction.ts'),
        contains('scanDigitRuns'),
      );
      expect(
        _read('lib/utils/contact_redaction.dart'),
        contains('bool scanDigitRuns = true'),
      );
      expect(
        _read('lib/screens/offres_form.dart'),
        contains('scanDigitRuns: false'),
      );
    });

    test('les formulaires refusent a la saisie ce que le serveur retire', () {
      // Le client explique, le serveur decide. Sans ce refus, le texte
      // disparait de l'annonce sans un mot, et une disparition silencieuse
      // passe pour un bogue jusqu'a ce que quelqu'un ecrive au support.
      for (final path in const <String>[
        'lib/screens/offres_form.dart',
        'lib/screens/event_form_screen.dart',
      ]) {
        final source = _read(path);
        expect(source, contains('_validateNoContactDetails'), reason: path);
        expect(
          source,
          contains('opportunityContactDetailsValidator'),
          reason: path,
        );
      }
    });
  });

  group('le signalement ne fuit pas ce qu il consigne', () {
    test('les signalements sont fermes aux clients, ouverts a l admin', () {
      // Le texte d origine y vit, c est-a-dire exactement ce que le nettoyage
      // a retire de la surface publique : aucun client ne le lit, et d abord
      // pas l auteur du signalement, qui est celui qu il concerne. Mais
      // l administration en est la seule audience, et fermee aux deux sens la
      // collection ne servait a personne.
      final start = rules.indexOf('match /contact_leak_reports/{docId}');
      expect(start, greaterThan(-1));
      final end = rules.indexOf('\n    }', start);
      final block = rules.substring(start, end);

      expect(block, contains('allow get, list: if signedInAndActive() &&'));
      expect(block, contains('isAdminOperator()'));
      expect(block, contains('allow write: if false'));
      // Aucune ecriture, pas meme pour un operateur : les declencheurs
      // ecrivent par le SDK Admin, qui ne passe pas par ces regles.
      expect(block, isNot(contains('allow write: if isAdminOperator')));
    });

    test('les declencheurs et le rattrapage sont exportes', () {
      final index = _read('functions/src/index.ts');
      for (final name in const <String>[
        'redactOfferContactDetails',
        'redactEventContactDetails',
        'backfillOpportunityContactRedaction',
      ]) {
        expect(index, contains(name), reason: name);
      }
    });
  });
}
