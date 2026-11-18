import 'package:adfoot/models/club_link.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/services/clubs/club_link_repository.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ClubLinkStatus', () {
    test('les quatre etats du serveur se lisent, le reste est inconnu', () {
      expect(ClubLinkStatus.parse('declared'), ClubLinkStatus.declared);
      expect(ClubLinkStatus.parse('CONFIRMED'), ClubLinkStatus.confirmed);
      expect(ClubLinkStatus.parse(' contested '), ClubLinkStatus.contested);
      expect(ClubLinkStatus.parse('ended'), ClubLinkStatus.ended);

      // Un etat ecrit par une version plus recente du serveur ne doit pas se
      // faire passer pour un etat connu : le client se tait plutot que de
      // deviner, et une banniere qui n'apparait pas vaut mieux qu'une
      // banniere qui propose une action impossible.
      for (final raw in <Object?>[null, '', 'suspended', 42]) {
        expect(ClubLinkStatus.parse(raw), ClubLinkStatus.unknown);
      }
    });

    test('seuls declared et contested attendent le joueur', () {
      expect(ClubLinkStatus.declared.awaitsPlayer, isTrue);
      expect(ClubLinkStatus.contested.awaitsPlayer, isTrue);
      expect(ClubLinkStatus.confirmed.awaitsPlayer, isFalse);
      expect(ClubLinkStatus.ended.awaitsPlayer, isFalse);
      expect(ClubLinkStatus.unknown.awaitsPlayer, isFalse);
    });
  });

  group('ClubLinkFacts', () {
    test('les faits declares se lisent par le vocabulaire partage', () {
      final facts = ClubLinkFacts.fromMap(<String, dynamic>{
        'positionCodes': <String>['ST', 'AM'],
        'nationalities': <String>['ml', 'ci'],
        'strongFoot': 'right',
        'currentClubLevel': 'amateur',
        'heightCm': 178,
        'weightKg': 72,
      });

      expect(facts.positionCodes, <FootballPosition>[
        FootballPosition.striker,
        FootballPosition.attackingMidfielder,
      ]);
      expect(facts.nationalities, <String>['ML', 'CI']);
      expect(facts.strongFoot, StrongFoot.right);
      expect(facts.heightCm, 178);
      expect(facts.weightKg, 72);
      expect(facts.isEmpty, isFalse);
    });

    test('une declaration vide ou illisible donne des faits vides', () {
      for (final raw in <Object?>[null, 'texte', 42, <String, dynamic>{}]) {
        expect(ClubLinkFacts.fromMap(raw).isEmpty, isTrue);
      }
    });

    test('la charge de correction n envoie que ce qui est renseigne', () {
      // Le serveur fusionne les corrections sur la declaration, donc omettre
      // un champ veut dire « je garde ce que le club a ecrit » et non
      // « efface-le ». Envoyer un champ vide effacerait par accident.
      final payload = const ClubLinkFacts(
        positionCodes: <FootballPosition>[FootballPosition.goalkeeper],
      ).toCorrectionPayload();

      expect(payload, <String, dynamic>{
        'positionCodes': <String>['GK'],
      });
    });
  });

  group('ClubLink', () {
    test('le rattachement se lit, identifiant de repli compris', () {
      final link = ClubLink.fromMap(
        <String, dynamic>{
          'clubUid': 'club-1',
          'clubName': '  AS Test  ',
          'playerUid': 'player-1',
          'status': 'declared',
          'declaredFacts': <String, dynamic>{
            'positionCodes': <String>['ST'],
          },
          'reviewRequired': true,
        },
        fallbackId: 'lien-1',
      );

      expect(link.id, 'lien-1');
      expect(link.clubName, 'AS Test');
      expect(link.status, ClubLinkStatus.declared);
      expect(link.declaredFacts.positionCodes, <FootballPosition>[
        FootballPosition.striker,
      ]);
      expect(link.reviewRequired, isTrue);
    });

    test('un nom de club vide se lit comme absent', () {
      // L'ecran affiche alors « votre club » plutot qu'une ligne vide : le
      // serveur ecrit ce nom depuis le compte du club, et un club sans nom
      // renseigne ne doit pas produire un titre tronque.
      final link = ClubLink.fromMap(<String, dynamic>{
        'id': 'lien-2',
        'clubName': '   ',
        'status': 'confirmed',
      });

      expect(link.clubName, isNull);
    });
  });

  group('ClubLinkRepository', () {
    test('seuls les rattachements qui attendent le joueur remontent', () async {
      final firestore = FakeFirebaseFirestore();
      final links = firestore.collection('player_club_links');

      await links.doc('a').set(<String, dynamic>{
        'id': 'a',
        'playerUid': 'player-1',
        'clubUid': 'club-1',
        'status': 'declared',
      });
      await links.doc('b').set(<String, dynamic>{
        'id': 'b',
        'playerUid': 'player-1',
        'clubUid': 'club-1',
        'status': 'contested',
      });
      // Confirme : il n'attend plus rien du joueur.
      await links.doc('c').set(<String, dynamic>{
        'id': 'c',
        'playerUid': 'player-1',
        'clubUid': 'club-1',
        'status': 'confirmed',
      });
      // Un autre joueur : ne doit jamais remonter ici.
      await links.doc('d').set(<String, dynamic>{
        'id': 'd',
        'playerUid': 'player-2',
        'clubUid': 'club-1',
        'status': 'declared',
      });

      final repository = ClubLinkRepository(firestore: firestore);
      final pending = await repository.watchPendingLinks('player-1').first;

      expect(
        pending.map((link) => link.id).toSet(),
        <String>{'a', 'b'},
      );
    });

    test('un uid vide ne declenche aucune requete', () async {
      // Le profil se construit parfois avant que l'identite soit connue.
      // Interroger Firestore avec un uid vide ramenerait tous les
      // rattachements de la base, que les regles refuseraient, et la banniere
      // afficherait une erreur la ou il n'y a simplement rien a dire.
      final repository = ClubLinkRepository(
        firestore: FakeFirebaseFirestore(),
      );

      expect(await repository.watchPendingLinks('').first, isEmpty);
      expect(await repository.watchActiveLink('').first, isNull);
    });

    test('le rattachement actif est celui qui est confirme', () async {
      final firestore = FakeFirebaseFirestore();
      await firestore.collection('player_club_links').doc('a').set(
        <String, dynamic>{
          'id': 'a',
          'playerUid': 'player-1',
          'clubUid': 'club-1',
          'clubName': 'AS Test',
          'status': 'confirmed',
        },
      );

      final repository = ClubLinkRepository(firestore: firestore);
      final active = await repository.watchActiveLink('player-1').first;

      expect(active, isNotNull);
      expect(active!.clubName, 'AS Test');
    });
  });
}
