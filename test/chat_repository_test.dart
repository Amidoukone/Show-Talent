import 'package:adfoot/services/messaging_policy_service.dart';
import 'dart:io';

import 'package:adfoot/l10n/video_ui_translations.dart';
import 'package:adfoot/models/contact_intake.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/chat/chat_repository.dart';
import 'package:adfoot/services/users/block_repository.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

void main() {
  // buildGuidedFirstMessage resolves reason/context labels through GetX's
  // `.tr`, which needs Get.locale/Get.translations populated -- set
  // directly (no widget to pump in a pure test) so the assertions below
  // check real French text, not `.tr` silently falling back to the bare key.
  setUp(() {
    Get.testMode = true;
    Get.addTranslations(VideoUiTranslations().keys);
    Get.locale = const Locale('fr');
    Get.fallbackLocale = const Locale('fr');
  });
  tearDown(() {
    Get.clearTranslations();
    Get.reset();
  });

  test('ordinary adults can write to support only when mediation is enabled', () async {
    final db = FakeFirebaseFirestore();
    await db.collection('config').doc('messaging').set({'mediatedOnly':true, 'supportUids':['support']});
    final policy = MessagingPolicyService()..reset();
    addTearDown(policy.reset);
    expect(policy.cached.canOpenConversationWith('player'), isFalse);
    for (final id in ['player', 'club']) {
      await db.collection('public_profiles').doc(id).set({'allowMessages':true});
    }
    final repo = ChatRepository(firestore:db);
    expect(await repo.canSendMessage(senderId:'player', recipientId:'club'), isFalse);
    expect(await repo.canSendMessage(senderId:'player', recipientId:'support'), isTrue);
    expect(await repo.canSendMessage(senderId:'support', recipientId:'player'), isTrue);
  });

  test('mediated first contact writes the support message and the intake '
      'atomically, in a single batch', () async {
    final db = FakeFirebaseFirestore();
    await db.collection('config').doc('messaging').set({
      'mediatedOnly': true,
      'supportUids': ['support'],
    });
    final policy = MessagingPolicyService()..reset();
    addTearDown(policy.reset);

    final now = DateTime(2026, 5, 12, 12);
    AppUser buildUser(String uid, String role) => AppUser(
      uid: uid,
      nom: uid,
      email: '$uid@example.com',
      role: role,
      photoProfil: '',
      estActif: true,
      emailVerified: true,
      followers: 0,
      followings: 0,
      dateInscription: now,
      dernierLogin: now,
      followersList: <String>[],
      followingsList: <String>[],
      profilePublic: true,
      allowMessages: true,
    );
    final player = buildUser('player', 'joueur');
    final club = buildUser('club', 'club');

    final repo = ChatRepository(firestore: db);
    final result = await repo.startGuidedConversation(
      currentUser: player,
      otherUser: club,
      context: const ContactContext(type: ContactContextType.profile, id: 'club'),
      contactReason: ContactReasonCode.opportunity,
      introMessage: 'Je cherche un essai au club.',
    );

    expect(result.conversationCreated, isTrue);
    expect(result.conversationPartnerUid, 'support');
    expect(result.conversationId, isNotEmpty);

    final messages = await db
        .collection('conversations')
        .doc(result.conversationId)
        .collection('messages')
        .get();
    expect(messages.docs, hasLength(1));

    final intakes = await db.collection('contact_intakes').get();
    expect(intakes.docs, hasLength(1));
    final intakeData = intakes.docs.single.data();
    expect(intakeData['requesterUid'], 'player');
    expect(intakeData['targetUid'], 'club');
    expect(intakeData['conversationId'], result.conversationId);

    final rateLimit = await db
        .collection('contact_intake_limits')
        .doc('player')
        .get();
    expect(rateLimit.data()?['lastIntakeAt'], isNotNull);
  });

  test('createOrGetConversation snapshots both names so support can identify '
      'a sender who has no public profile yet', () async {
    final db = FakeFirebaseFirestore();
    final repo = ChatRepository(firestore: db);

    final conversationId = await repo.createOrGetConversation(
      currentUserId: 'player',
      otherUserId: 'adfoot-support',
      currentUserName: 'Awa Traoré',
      otherUserName: 'Adfoot Support',
    );

    final stored = await db.collection('conversations').doc(conversationId).get();
    expect(stored.data()?['participantNames'], <String, String>{
      'player': 'Awa Traoré',
      'adfoot-support': 'Adfoot Support',
    });

    // Calling again for the same pair must not overwrite the snapshot with
    // a blank one -- the conversation already exists, so the names are never
    // re-read from here.
    final secondCall = await repo.createOrGetConversation(
      currentUserId: 'player',
      otherUserId: 'adfoot-support',
    );
    expect(secondCall, conversationId);
    final afterSecondCall = await db
        .collection('conversations')
        .doc(conversationId)
        .get();
    expect(afterSecondCall.data()?['participantNames'], <String, String>{
      'player': 'Awa Traoré',
      'adfoot-support': 'Adfoot Support',
    });
  });

  test('createOrGetConversation omits participantNames entirely when no name '
      'was supplied, instead of writing blank entries', () async {
    final db = FakeFirebaseFirestore();
    final repo = ChatRepository(firestore: db);

    final conversationId = await repo.createOrGetConversation(
      currentUserId: 'player',
      otherUserId: 'adfoot-support',
    );

    final stored = await db.collection('conversations').doc(conversationId).get();
    expect(stored.data()?.containsKey('participantNames'), isFalse);
  });

  test('conversation id is deterministic and order-independent', () {
    final first = ChatRepository.buildConversationId('user_b', 'user_a');
    final second = ChatRepository.buildConversationId('user_a', 'user_b');

    expect(first, equals('user_a__user_b'));
    expect(second, equals('user_a__user_b'));
    expect(first, equals(second));
  });

  test('guided first contact message keeps context and reason explicit', () {
    final message = ChatRepository.buildGuidedFirstMessage(
      context: ContactContext.event(
        eventId: 'event-1',
        title: 'Tournoi Détection',
      ),
      reasonCode: ContactReasonCode.trial,
      introMessage: 'Nous souhaitons vous observer samedi.',
    );

    expect(message, contains('Premier contact Adfoot.'));
    expect(message, contains('Essai / Évaluation'));
    expect(message, contains('Tournoi Détection'));
    expect(message, contains('observer samedi'));
  });

  // Ce garde-fou interdisait tout `get()` direct sur la conversation, parce
  // qu'un document inexistant etait *refuse* par les regles au lieu de
  // repondre « introuvable » : `resource` est null et la regle lisait
  // `resource.data`. La cause est corrigee a la source (regle `get` de
  // `conversations`, meme correction que pour `blocks`), donc la lecture
  // directe redevient legitime -- elle evite de telecharger toutes les
  // conversations du lecteur a chaque appui sur « Message ».
  //
  // Ce que ce test exige desormais : la lecture directe doit rester une
  // optimisation repliable. Elle precede le balayage, et son echec ne doit
  // jamais faire echouer la recherche -- un deploiement de regles peut
  // toujours arriver apres un build publie.
  test('chat repository falls back when the direct conversation read fails', () {
    final repository = File(
      'lib/services/chat/chat_repository.dart',
    ).readAsStringSync();
    final lookupStart = repository.indexOf(
      'Future<String?> findExistingConversationId',
    );
    final lookupEnd = repository.indexOf(
      'Future<GuidedConversationStartResult>',
    );

    expect(lookupStart, greaterThanOrEqualTo(0));
    expect(lookupEnd, greaterThan(lookupStart));

    final lookupSnippet = repository.substring(lookupStart, lookupEnd);

    expect(repository, contains(".where('readableBy', arrayContains:"));
    expect(
      repository,
      contains(
        'final existingConversationId = await findExistingConversationId(',
      ),
    );
    expect(
      repository,
      contains("await conversationRef.set({...newConversation.toMap(), 'readableBy': ids});"),
    );
    expect(lookupSnippet, contains('_normalizeParticipantIds(doc.data())'));
    expect(lookupSnippet, contains('legacyConversationId'));
    expect(repository, isNot(contains('.limit(100)')));
    expect(lookupSnippet, contains('.doc(conversationId).get()'));
    // La lecture directe est tentee dans un try, et le balayage reste
    // atteignable apres son echec : sans cela, une regle non encore deployee
    // rendrait la recherche impossible au lieu de la ralentir.
    final directReadIndex = lookupSnippet.indexOf('.doc(conversationId).get()');
    final tryIndex = lookupSnippet.lastIndexOf('try {', directReadIndex);
    final catchIndex = lookupSnippet.indexOf('} catch (', directReadIndex);
    final scanIndex = lookupSnippet.indexOf(
      ".where('readableBy', arrayContains:",
    );
    expect(tryIndex, greaterThanOrEqualTo(0));
    expect(catchIndex, greaterThan(directReadIndex));
    expect(scanIndex, greaterThan(catchIndex));
    expect(
      lookupSnippet,
      isNot(contains('final snap = await txn.get(conversationRef);')),
    );
  });

  test(
    'chat repository keeps delete-message summary and unread state coherent',
    () {
      final repository = File(
        'lib/services/chat/chat_repository.dart',
      ).readAsStringSync();

      expect(repository, contains('await messageRef.delete();'));
      expect(
        repository,
        contains("patch['lastMessage'] = FieldValue.delete();"),
      );
      expect(
        repository,
        contains("patch['lastMessageDate'] = null;"),
      );
      expect(
        repository,
        contains(
          "patch['unreadCountByUser'] = <String, dynamic>{",
        ),
      );
      expect(
        repository,
        isNot(contains("'unreadCountByUser.")),
      );
    },
  );

  test('chat repository chunks large message mutations below batch limits', () {
    final repository = File(
      'lib/services/chat/chat_repository.dart',
    ).readAsStringSync();

    expect(repository, contains('_messageWriteBatchLimit = 450'));
    expect(repository, contains('.limit(_messageWriteBatchLimit)'));
    expect(repository, contains('while (true)'));
    expect(repository, contains('await batch.commit();'));
    expect(repository, contains('await conversationRef.delete();'));
  });

  test('chat repository stores admin-readable user snapshots without private email', () {
    final repository = File(
      'lib/services/chat/chat_repository.dart',
    ).readAsStringSync();

    expect(repository, contains("'displayName': user.nom"));
    expect(repository, isNot(contains("'email': user.email.trim()")));
    expect(repository, contains("'organisation': ?organization"));
    expect(repository, contains('_resolveUserOrganization(AppUser user)'));
  });

  group('isBlockedPair', () {
    test('true once either side has blocked the other', () async {
      final firestore = FakeFirebaseFirestore();
      final chatRepository = ChatRepository(
        firestore: firestore,
        blockRepository: BlockRepository(firestore: firestore),
      );

      expect(
        await chatRepository.isBlockedPair(uidA: 'player', uidB: 'recruiter'),
        isFalse,
      );

      await BlockRepository(
        firestore: firestore,
      ).blockUser(blockerUid: 'recruiter', blockedUid: 'player');

      // Symmetric: it doesn't matter which side is asked first.
      expect(
        await chatRepository.isBlockedPair(uidA: 'player', uidB: 'recruiter'),
        isTrue,
      );
      expect(
        await chatRepository.isBlockedPair(uidA: 'recruiter', uidB: 'player'),
        isTrue,
      );
    });

    test(
      'canSendMessage stays about allowMessages alone, not blocking',
      () async {
        // Deliberate separation of concerns: ChatController checks
        // isBlockedPair itself (to throw a distinct "blocked" message)
        // before ever calling canSendMessage, which stays a pure
        // allowMessages check.
        final firestore = FakeFirebaseFirestore();
        await firestore.collection('public_profiles').doc('player').set({
          'allowMessages': true,
        });
        await firestore.collection('public_profiles').doc('recruiter').set({
          'allowMessages': true,
        });
        await BlockRepository(
          firestore: firestore,
        ).blockUser(blockerUid: 'recruiter', blockedUid: 'player');

        final chatRepository = ChatRepository(firestore: firestore);

        expect(
          await chatRepository.canSendMessage(
            senderId: 'player',
            recipientId: 'recruiter',
          ),
          isTrue,
        );
      },
    );
  });
}
