import 'dart:io';

import 'package:adfoot/services/messaging_policy_service.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('MessagingPolicy', () {
    test(
      'le mode mediatise laisse les demandes mineurs a l administration',
      () {
        const policy = MessagingPolicy(mediatedOnly: true);
        expect(
          policy.canOpenConversationWith('minor', senderUid: 'scout'),
          isFalse,
        );
        expect(
          policy.canRequestProfileContact(
            'minor',
            senderUid: 'scout',
            targetIsMinor: true,
            senderIsVerifiedRecruiter: true,
          ),
          isTrue,
        );
        expect(
          policy.canRequestProfileContact(
            'minor',
            senderUid: 'scout',
            targetIsMinor: true,
            senderIsVerifiedRecruiter: false,
          ),
          isFalse,
        );
        // Un adulte ordinaire ne depend jamais de mediatedOnly ici : a la
        // difference d'un mineur, qui reste tenu par l'administration,
        // ChatRepository.startGuidedConversation route sa demande vers
        // Adfoot Support plutot que de la refuser. Bloquer ce cas dans ce
        // garde-fou laisserait ce routage mort, inatteignable depuis les
        // ecrans qui s'appuient sur ce controle avant d'appeler
        // startGuidedConversation.
        expect(
          policy.canRequestProfileContact(
            'adult',
            senderUid: 'scout',
            targetIsMinor: false,
            senderIsVerifiedRecruiter: true,
          ),
          isTrue,
        );
      },
    );
    test('un compte support peut repondre a un utilisateur ordinaire', () {
      const policy = MessagingPolicy(
        mediatedOnly: true,
        supportUids: ['support'],
      );
      expect(
        policy.canOpenConversationWith('player', senderUid: 'support'),
        isTrue,
      );
      expect(
        policy.canOpenConversationWith('player', senderUid: 'other'),
        isFalse,
      );
    });
    test('le defaut est la messagerie directe', () {
      // Un document absent, vide ou illisible laisse le produit tel qu'il
      // etait. Refermer la messagerie de tout le monde sur un echec de
      // lecture serait un degat de disponibilite pour rien : la regle
      // Firestore reste l'autorite et refuse ce qui doit l'etre.
      for (final data in <Map<String, dynamic>>[
        <String, dynamic>{},
        <String, dynamic>{'mediatedOnly': 'oui'},
        <String, dynamic>{'supportUids': 'support'},
      ]) {
        final policy = MessagingPolicy.fromData(data);
        expect(policy.mediatedOnly, isFalse);
        expect(policy.canOpenConversationWith('nimporte-qui'), isTrue);
      }
    });

    test('en mode mediatise, seul un compte Adfoot est joignable', () {
      final policy = MessagingPolicy.fromData(<String, dynamic>{
        'mediatedOnly': true,
        'supportUids': <String>['support-1', 'support-2'],
      });

      expect(policy.canOpenConversationWith('support-1'), isTrue);
      expect(policy.canOpenConversationWith('support-2'), isTrue);
      expect(policy.canOpenConversationWith('joueur-1'), isFalse);
      expect(policy.supportUid, 'support-1');
    });

    test('les identifiants vides sont ecartes de la liste', () {
      final policy = MessagingPolicy.fromData(<String, dynamic>{
        'mediatedOnly': true,
        'supportUids': <Object?>['  support-1  ', '', '   ', null],
      });

      expect(policy.supportUids, <String>['support-1']);
      expect(policy.canOpenConversationWith('support-1'), isTrue);
    });

    test('le mode mediatise sans compte Adfoot ferme tout', () {
      // Etat de configuration incoherent, et le refus est le bon echec : il se
      // voit tout de suite, la ou autoriser silencieusement les conversations
      // directes laisserait croire que le mode est actif alors qu'il ne
      // protege rien.
      final policy = MessagingPolicy.fromData(<String, dynamic>{
        'mediatedOnly': true,
      });

      expect(policy.supportUid, isNull);
      expect(policy.canOpenConversationWith('joueur-1'), isFalse);
    });
  });

  group('MessagingPolicyService', () {
    test('la politique se lit depuis config/messaging', () async {
      final firestore = FakeFirebaseFirestore();
      await firestore.collection('config').doc('messaging').set(
        <String, dynamic>{
          'mediatedOnly': true,
          'supportUids': <String>['support-1'],
        },
      );

      final service = MessagingPolicyService()..reset();
      final policy = await service.fetch(
        maxAge: Duration.zero,
        firestore: firestore,
      );

      expect(policy.mediatedOnly, isTrue);
      expect(service.cached.canOpenConversationWith('support-1'), isTrue);
      service.reset();
    });

    test('un document absent laisse la messagerie directe', () async {
      final service = MessagingPolicyService()..reset();
      final policy = await service.fetch(
        maxAge: Duration.zero,
        firestore: FakeFirebaseFirestore(),
      );

      expect(policy.mediatedOnly, isFalse);
      service.reset();
    });
  });

  group('parite avec firestore.rules', () {
    // La regle est l'autorite, et ce miroir n'existe que pour eviter de
    // proposer un bouton que le serveur refusera. Les deux doivent lire le
    // meme document et les memes champs : une divergence rendrait le miroir
    // menteur dans un sens ou dans l'autre, et un bouton qui echoue se lit
    // comme un bogue plutot que comme une regle.
    final rules = File('firestore.rules').readAsStringSync();

    test('le meme document et les memes champs des deux cotes', () {
      expect(rules, contains('config/messaging'));
      expect(rules, contains('get("mediatedOnly", false)'));
      expect(rules, contains('get("supportUids", [])'));
      expect(rules, contains('function conversationPairIsAllowed('));
    });

    test('la regle ferme l ouverture et l envoi', () {
      // Decide le 2026-11-25 : les clubs partenaires exigent que *tout*
      // message passe par Adfoot, y compris dans un echange ouvert avant
      // l'activation du mode mediatise. Avant cette date, seule l'ouverture
      // d'une nouvelle conversation etait fermee -- voir le commentaire sur
      // `messagingConfig()`.
      final conversations = rules.substring(
        rules.indexOf('match /conversations/{conversationId}'),
        rules.indexOf('match /messages/{messageId}'),
      );
      expect(conversations, contains('conversationPairIsAllowed('));

      final messageCreate = rules.substring(
        rules.indexOf('allow create:', rules.indexOf('match /messages/{messageId}')),
        rules.indexOf('allow update:', rules.indexOf('match /messages/{messageId}')),
      );
      expect(
        messageCreate,
        contains('conversationPairIsAllowed('),
        reason:
            'un echange deja ouvert avant l activation ne doit pas garder '
            'le droit d en envoyer de nouveaux',
      );
    });
  });
}
