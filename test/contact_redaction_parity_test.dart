import 'dart:io';

import 'package:adfoot/utils/contact_redaction.dart';
import 'package:flutter_test/flutter_test.dart';

/// Le meme controle existe deux fois : en TypeScript pour expurger avant
/// publication, en Dart pour refuser a la saisie. Il doit.
///
/// Le serveur est l'autorite et le client est l'explication, mais si les deux
/// divergent, l'explication devient fausse : un champ refuse a la saisie que le
/// serveur aurait laisse passer fait perdre du texte legitime, et un champ
/// accepte que le serveur expurge ramene exactement la disparition silencieuse
/// que ce lot existe pour supprimer.
///
/// La panne est muette dans les deux sens, donc ce test est le seul endroit qui
/// la voit. Les cas de comportement, eux, sont dupliques entre
/// `test/contact_redaction_test.dart` et
/// `test/functions/contact-redaction.test.mjs`.
String _read(String path) => File(path).readAsStringSync();

List<String> _serverFieldList(String source, String constantName) {
  final match = RegExp(
    'const $constantName = \\[(.*?)\\]',
    dotAll: true,
  ).firstMatch(source);

  expect(match, isNotNull, reason: '$constantName a disparu');

  return RegExp('"([^"]+)"')
      .allMatches(match!.group(1)!)
      .map((m) => m.group(1)!)
      .toList();
}

void main() {
  final server = _read('functions/src/contact_redaction.ts');
  final client = _read('lib/utils/contact_redaction.dart');

  test('la liste des champs controles est identique des deux cotes', () {
    expect(
      _serverFieldList(server, 'CONTACT_SCANNED_FIELDS'),
      contactScannedFields,
    );
  });

  // Trouve par une revue de code le 2026-11-25 : cette seconde liste
  // (identifiants officiels, jamais scannes pour les chiffres) n'avait
  // aucun miroir cote client, et ce test de parite ne la regardait pas non
  // plus -- exactement le trou que ce fichier existe pour fermer, pour la
  // moitie des champs controles.
  test(
    'la liste des champs sans la passe sur les chiffres est identique des deux cotes',
    () {
      expect(
        _serverFieldList(server, 'NON_DIGIT_CONTACT_SCANNED_FIELDS'),
        nonDigitContactScannedFields,
      );
    },
  );

  test('le seuil de chiffres est le meme des deux cotes', () {
    final match = RegExp(r'const PHONE_MIN_DIGITS = (\d+);').firstMatch(server);
    expect(match, isNotNull, reason: 'PHONE_MIN_DIGITS a disparu');
    expect(int.parse(match!.group(1)!), contactPhoneMinDigits);
  });

  test('le separateur final des adresses obfusquees reste obligatoire', () {
    // Rendu optionnel, il faisait de « player at Real Madrid » une adresse
    // e-mail, et une biographie en anglais aurait ete refusee a chaque phrase.
    //
    // Chaque source porte son orthographe : le motif TypeScript est assemble
    // depuis des chaines, donc ses antislashs sont doubles, la ou le Dart
    // utilise une chaine brute. Comparer la meme orthographe des deux cotes
    // faisait echouer ce test sur une difference de langage et non de
    // comportement.
    expect(server, contains(r'(?:\\.(?!\\s)|\\s+\\.\\s+|\\s*(?:\\(|\\[)?\\s*\\b(?:point|dot)\\b\\s*(?:\\)|\\])?\\s*)'));
    expect(client, contains(r'(?:\.(?!\s)|\s+\.\s+|\s*(?:\(|\[)?\s*\b(?:point|dot)\b\s*(?:\)|\])?\s*)'));
  });

  test('les saisons sont neutralisees avant l analyse des chiffres', () {
    // Sinon « 2022-2023 », qui porte huit chiffres, est lu comme un numero, et
    // le faux positif devient la regle plutot que l'exception.
    final passes = <String, List<String>>{
      'serveur': <String>[server, 'preservedYears.push', 'DIGIT_RUN,'],
      'client': <String>[client, 'preservedYears.add', '_digitRun,'],
    };

    for (final entry in passes.entries) {
      final source = entry.value[0];
      final yearPass = source.indexOf(entry.value[1]);
      expect(
        yearPass,
        greaterThan(-1),
        reason: '${entry.key} : passe des saisons introuvable',
      );
      final digitPass = source.indexOf(entry.value[2], yearPass);
      expect(
        digitPass,
        greaterThan(-1),
        reason: '${entry.key} : passe des chiffres introuvable',
      );
      expect(
        yearPass,
        lessThan(digitPass),
        reason: '${entry.key} : les saisons doivent passer avant les chiffres',
      );
    }
  });

  test('le marqueur de saison reste en zone a usage prive', () {
    // Revenir a un index entoure d'espaces reintroduit la perte des nombres
    // legitimes : « 5 buts » devenait le contenu de l'index 5, donc rien.
    expect(server, contains('ue000'));
    expect(client, contains('0xE000'));
  });

  test('le formulaire d edition porte le refus, et nomme ses exceptions', () {
    // Le controle est pose une fois dans le constructeur de champ, pas champ
    // par champ : le risque n'est pas qu'un champ soit controle a tort, c'est
    // qu'un champ ajoute plus tard soit oublie. Ce test verifie que le defaut
    // reste actif et que les seules exemptions sont celles qui se justifient.
    final screen = _read('lib/screens/edit_profil_screen.dart');

    expect(screen, contains('bool screenForContactDetails = true'));
    expect(screen, contains('containsContactDetails(value)'));
    expect(screen, contains('editProfileContactDetailsValidator'));

    // Deux exemptions, et deux seulement : le champ telephone, dont le contenu
    // est un numero par definition et qui va dans l'espace prive, et le
    // compteur de recrutements, qui n'est pas du texte libre.
    expect(
      RegExp('screenForContactDetails: false').allMatches(screen).length,
      2,
      reason: 'une exemption a ete ajoutee ou retiree sans justification',
    );

    // Le formulaire avance porte le seul autre champ libre qui part dans une
    // surface publique : le nom du club actuel, qui ecrit `currentClubName`.
    final advancedForm = _read('lib/widgets/advanced/player_advanced_form.dart');
    expect(advancedForm, contains('containsContactDetails(value)'));
    expect(advancedForm, contains('editProfileContactDetailsValidator'));

    // Le message existe dans les deux langues, sans quoi la moitie des
    // utilisateurs recevrait un refus muet.
    for (final arb in <String>['lib/l10n/app_fr.arb', 'lib/l10n/app_en.arb']) {
      expect(
        _read(arb),
        contains('"editProfileContactDetailsValidator"'),
        reason: '$arb ne porte pas le message de refus',
      );
    }
  });

  test('aucun caractere invisible ni tiret cadratin en clair', () {
    // Les deux fichiers construisent leurs caracteres speciaux depuis des
    // points de code. Un octet de controle litteral rend le source illisible
    // aux outils, et un tiret cadratin ecrit tel quel finit par voyager.
    final sources = <String, String>{
      'functions/src/contact_redaction.ts': server,
      'lib/utils/contact_redaction.dart': client,
    };

    for (final entry in sources.entries) {
      final offenders = entry.value.runes
          .where(
            (rune) =>
                rune == 0x2014 ||
                (rune < 0x20 &&
                    rune != 0x09 &&
                    rune != 0x0a &&
                    rune != 0x0d) ||
                (rune >= 0xE000 && rune <= 0xF8FF),
          )
          .map((rune) => rune.toRadixString(16))
          .toList();
      expect(
        offenders,
        isEmpty,
        reason: '${entry.key} contient des caracteres a echapper : $offenders',
      );
    }
  });
}
