import 'package:adfoot/models/club_enrollment.dart';
import 'package:adfoot/models/club_link.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/services/clubs/club_link_repository.dart';
import 'package:adfoot/services/videos/data/upload_client.dart';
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
      final link = ClubLink.fromMap(<String, dynamic>{
        'clubUid': 'club-1',
        'clubName': '  AS Test  ',
        'playerUid': 'player-1',
        'status': 'declared',
        'declaredFacts': <String, dynamic>{
          'positionCodes': <String>['ST'],
        },
        'reviewRequired': true,
      }, fallbackId: 'lien-1');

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
    test(
      'une video en traitement ne bloque pas les videos a examiner',
      () async {
        final firestore = FakeFirebaseFirestore();
        final videos = firestore.collection('videos');
        for (final entry in <String, Map<String, dynamic>>{
          'a-processing': <String, dynamic>{'optimized': false},
          'b-ready': <String, dynamic>{
            'optimized': true,
            'finalizedAt': DateTime(2026, 11, 19),
          },
          'c-decided': <String, dynamic>{
            'optimized': true,
            'finalizedAt': DateTime(2026, 11, 19),
            'playerConsentDecision': 'accepted',
          },
          'd-unfinalized': <String, dynamic>{'optimized': true},
        }.entries) {
          await videos.doc(entry.key).set(<String, dynamic>{
            'playerUid': 'player-1',
            'playerConsentRequired': true,
            ...entry.value,
          });
        }
        final repository = ClubLinkRepository(firestore: firestore);
        final pending = await repository
            .watchVideosAwaitingConsent('player-1')
            .first;
        expect(pending.map((video) => video['id']).toList(), <String>[
          'b-ready',
          'a-processing',
          'd-unfinalized',
        ]);
      },
    );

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

      expect(pending.map((link) => link.id).toSet(), <String>{'a', 'b'});
    });

    test('un uid vide ne declenche aucune requete', () async {
      // Le profil se construit parfois avant que l'identite soit connue.
      // Interroger Firestore avec un uid vide ramenerait tous les
      // rattachements de la base, que les regles refuseraient, et la banniere
      // afficherait une erreur la ou il n'y a simplement rien a dire.
      final repository = ClubLinkRepository(firestore: FakeFirebaseFirestore());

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

  group('ClubEnrollment', () {
    final now = DateTime(2026, 11, 18, 12);

    test('un club sans habilitation n autorise rien', () {
      // Champ absent ou illisible : aucune habilitation n'a jamais ete
      // enregistree, ce qui n'est pas la meme chose qu'une habilitation echue.
      for (final raw in <Object?>[null, 'texte', 42, <String>[]]) {
        final enrollment = ClubEnrollment.fromMap(raw);
        expect(enrollment.granted, isFalse, reason: '${raw.runtimeType}');
        expect(enrollment.activeAt(now), isFalse);
        expect(enrollment.expiredAt(now), isFalse);
      }
    });

    test('une habilitation vide est accordee mais inactive', () {
      // Une carte presente mais sans terme : l'habilitation existe dans le
      // document, elle n'autorise rien. C'est ce que `granted` sans `active`
      // raconte, et l'ecran le traduit par « habilitation echue » plutot que
      // par « non habilite ».
      final enrollment = ClubEnrollment.fromMap(<String, dynamic>{});

      expect(enrollment.granted, isTrue);
      expect(enrollment.activeAt(now), isFalse);
      expect(enrollment.expiredAt(now), isTrue);
    });

    test('une habilitation en cours autorise, et porte sa reference', () {
      final enrollment = ClubEnrollment.fromMap(<String, dynamic>{
        'agreementRef': 'ACCORD-2026-011',
        'validUntil': now.add(const Duration(days: 180)),
      });

      expect(enrollment.granted, isTrue);
      expect(enrollment.activeAt(now), isTrue);
      expect(enrollment.agreementRef, 'ACCORD-2026-011');
    });

    test('une habilitation echue est accordee mais inactive', () {
      // « Pas habilite » demande un accord signe, « echue » un
      // renouvellement : l'ecran dit deux choses differentes, donc le modele
      // doit les distinguer.
      final enrollment = ClubEnrollment.fromMap(<String, dynamic>{
        'agreementRef': 'ACCORD-2025-003',
        'validUntil': now.subtract(const Duration(days: 1)),
      });

      expect(enrollment.granted, isTrue);
      expect(enrollment.expiredAt(now), isTrue);
      expect(enrollment.activeAt(now), isFalse);
    });

    test('une habilitation sans terme lisible ne vaut pas autorisation', () {
      // Meme sens sur que cote serveur : un document a moitie ecrit ne doit
      // pas valoir un oui, sinon l'application propose un enrolement que le
      // callable refusera.
      for (final value in <Object?>[null, '', 'bientot', <String>[]]) {
        final enrollment = ClubEnrollment.fromMap(<String, dynamic>{
          'agreementRef': 'ACCORD-X',
          'validUntil': value,
        });
        expect(enrollment.granted, isTrue);
        expect(
          enrollment.activeAt(now),
          isFalse,
          reason: 'autorise a tort avec ${value.runtimeType}',
        );
      }
    });

    test('une reference vide se lit comme absente', () {
      final enrollment = ClubEnrollment.fromMap(<String, dynamic>{
        'agreementRef': '   ',
        'validUntil': now.add(const Duration(days: 10)),
      });

      expect(enrollment.activeAt(now), isTrue);
      expect(enrollment.agreementRef, isNull);
    });
  });

  group('ClubLinkRepository, cote club', () {
    test('l effectif remonte tous les etats, departs compris', () async {
      // L'historique est ce qui permet au club de repondre a « ou est passe
      // untel ». Le masquer l'obligerait a tenir sa propre liste a cote.
      final firestore = FakeFirebaseFirestore();
      final links = firestore.collection('player_club_links');

      await links.doc('a').set(<String, dynamic>{
        'id': 'a',
        'clubUid': 'club-1',
        'playerUid': 'p1',
        'status': 'declared',
        'declaredAt': DateTime(2026, 11, 1),
      });
      await links.doc('b').set(<String, dynamic>{
        'id': 'b',
        'clubUid': 'club-1',
        'playerUid': 'p2',
        'status': 'ended',
        'declaredAt': DateTime(2026, 10, 1),
      });
      await links.doc('c').set(<String, dynamic>{
        'id': 'c',
        'clubUid': 'club-2',
        'playerUid': 'p3',
        'status': 'confirmed',
        'declaredAt': DateTime(2026, 11, 10),
      });

      final repository = ClubLinkRepository(firestore: firestore);
      final squad = await repository.watchClubSquad('club-1').first;

      expect(squad.map((link) => link.id).toList(), <String>['a', 'b']);
    });

    test('un club sans uid ne declenche aucune requete', () async {
      final repository = ClubLinkRepository(firestore: FakeFirebaseFirestore());
      expect(await repository.watchClubSquad('').first, isEmpty);
    });
  });

  group('UploadSessionState, sujet du depot', () {
    test('le joueur concerne survit a la persistance', () {
      // Le point delicat de ce lot. Une reprise rappelle
      // createUploadSession avec le meme identifiant : sans ce champ, le
      // serveur resoudrait le sujet comme etant le club, exigerait le role
      // joueur, et refuserait au club son propre renvoi.
      final session = UploadSessionState(
        sessionId: 's1',
        uploadUrl: 'https://example.invalid/u',
        expiresAt: DateTime(2026, 11, 18, 14),
        videoPath: 'videos/s1.mp4',
        thumbnailPath: 'thumbnails/s1.jpg',
        localFilePath: '/tmp/clip.mp4',
        playerUid: 'player-1',
      );

      final restored = UploadSessionState.fromJson(session.toJson());
      expect(restored.playerUid, 'player-1');
      expect(restored.copyWith(uploadedBytes: 10).playerUid, 'player-1');
    });

    test('une session anterieure sans ce champ reste lisible', () {
      // Les sessions ecrites par une version precedente ne le portent pas, et
      // elles portaient toutes un depot de joueur sur lui-meme : null est
      // exactement ce que le serveur attend pour ce cas.
      final restored = UploadSessionState.fromJson(<String, dynamic>{
        'sessionId': 's2',
        'uploadUrl': 'https://example.invalid/u',
        'expiresAt': DateTime(2026, 11, 18).toIso8601String(),
        'videoPath': 'videos/s2.mp4',
        'thumbnailPath': 'thumbnails/s2.jpg',
        'localFilePath': '/tmp/clip2.mp4',
      });

      expect(restored.playerUid, isNull);
      expect(restored.toJson().containsKey('playerUid'), isFalse);
    });
  });
}
