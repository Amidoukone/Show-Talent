import 'package:adfoot/models/contact_intake.dart';
import 'package:adfoot/models/message_converstion.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/app_logger.dart';
import 'package:adfoot/services/messaging_policy_service.dart';
import 'package:adfoot/services/users/block_repository.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:get/get.dart';

class ContactIntakeCooldownException implements Exception {
  const ContactIntakeCooldownException();
}

/// Un [ContactIntake] pas encore ecrit, avec les references de document ou
/// l'ecrire -- pour que l'appelant puisse l'ajouter a un lot plus large
/// (voir [ChatRepository._buildMediatedContactIntake]).
class _BuiltMediatedContactIntake {
  const _BuiltMediatedContactIntake({
    required this.intake,
    required this.intakeRef,
    required this.rateLimitRef,
  });

  final ContactIntake intake;
  final DocumentReference<Map<String, dynamic>> intakeRef;
  final DocumentReference<Map<String, dynamic>> rateLimitRef;
}

class ChatRepository {
  ChatRepository({
    FirebaseFirestore? firestore,
    BlockRepository? blockRepository,
  }) : _firestore = firestore ?? FirebaseFirestore.instance,
       _blockRepository = blockRepository ?? BlockRepository();

  static const int _messageWriteBatchLimit = 450;

  /// Messages fetched when a conversation opens.
  ///
  /// [watchMessages] used to open a live listener over the *entire* message
  /// history, with no `limit()` at all: opening a thread downloaded every
  /// message it had ever held, kept them all in memory, and paid the same
  /// cost again on every reopen. A 5 000-message thread is 5 000 document
  /// reads per open. Nothing in production has hit that yet — there are no
  /// conversations at all — which is exactly why it was never noticed, and
  /// exactly why it has to be fixed before the first recruiter starts using
  /// the feature the whole product is built around.
  ///
  /// 50 fills more than a screen; [growMessageWindow] widens it when the
  /// reader scrolls back through the history.
  static const int defaultMessageWindow = 50;

  /// Extra messages loaded each time the reader reaches the top of a thread.
  static const int messageWindowIncrement = 50;

  /// Conversations fetched for the inbox.
  ///
  /// Bounded for the same reason, with the same honesty as
  /// `UserRepository.directoryWatchLimit`: the query below already orders by
  /// `lastMessageDate` server-side (with the composite index that requires),
  /// so the most recent conversations are the ones kept when a user holds
  /// more than this cap — never an arbitrary id-ordered slice.
  static const int defaultConversationWindow = 50;
  static const int conversationWindowIncrement = 50;

  final FirebaseFirestore _firestore;
  final BlockRepository _blockRepository;

  Future<bool> isBlockedPair({required String uidA, required String uidB}) =>
      _blockRepository.isBlockedEitherWay(uidA, uidB);

  CollectionReference<Map<String, dynamic>> get _conversationsCollection =>
      _firestore.collection('conversations');

  CollectionReference<Map<String, dynamic>> get _usersCollection =>
      _firestore.collection('users');

  CollectionReference<Map<String, dynamic>> get _publicProfilesCollection =>
      _firestore.collection('public_profiles');

  CollectionReference<Map<String, dynamic>> get _contactIntakesCollection =>
      _firestore.collection('contact_intakes');

  int _extractUnreadCount(Map<String, dynamic>? data, String userId) {
    final raw = data?['unreadCountByUser'];
    if (raw is! Map) {
      return 0;
    }

    final value = raw[userId];
    if (value is int) {
      return value;
    }

    return int.tryParse('$value') ?? 0;
  }

  static Map<String, String> _buildParticipantNames(
    Map<String, String?> namesByUid,
  ) {
    final result = <String, String>{};
    namesByUid.forEach((uid, name) {
      final trimmedUid = uid.trim();
      final trimmedName = name?.trim() ?? '';
      if (trimmedUid.isNotEmpty && trimmedName.isNotEmpty) {
        result[trimmedUid] = trimmedName;
      }
    });
    return result;
  }

  static String buildConversationId(String uid1, String uid2) {
    final pair = <String>[uid1, uid2]..sort();
    return "${pair.first}__${pair.last}";
  }

  Stream<QuerySnapshot<Map<String, dynamic>>> watchConversationsForUser(
    String userId, {
    int limit = defaultConversationWindow,
  }) {
    return _conversationsCollection
        .where('readableBy', arrayContains: userId)
        .orderBy('lastMessageDate', descending: true)
        .limit(limit + 1)
        .snapshots();
  }

  Stream<Conversation?> watchConversationById(String conversationId) {
    return _conversationsCollection.doc(conversationId).snapshots().map((doc) {
      if (!doc.exists) {
        return null;
      }

      final data = doc.data();
      if (data == null) {
        return null;
      }

      data['id'] = doc.id;
      return Conversation.fromMap(data);
    });
  }

  /// The [limit] most recent messages of a conversation, newest first.
  ///
  /// See [defaultMessageWindow] for why this is bounded at all.
  Stream<List<Message>> watchMessages(
    String conversationId, {
    int limit = defaultMessageWindow,
  }) {
    return _conversationsCollection
        .doc(conversationId)
        .collection('messages')
        .orderBy('dateEnvoi', descending: true)
        .limit(limit)
        .snapshots()
        .map(
          (snapshot) => snapshot.docs
              .map((doc) {
                final data = doc.data();
                data['id'] = doc.id;
                return Message.fromMap(data);
              })
              .toList(growable: false),
        );
  }

  Future<String> createOrGetConversation({
    required String currentUserId,
    required String otherUserId,
    String? currentUserName,
    String? otherUserName,
  }) async {
    final ids = <String>[currentUserId, otherUserId]..sort();
    final conversationId = buildConversationId(currentUserId, otherUserId);
    final conversationRef = _conversationsCollection.doc(conversationId);
    final existingConversationId = await findExistingConversationId(
      currentUserId: currentUserId,
      otherUserId: otherUserId,
    );
    if (existingConversationId != null) {
      return existingConversationId;
    }
    final newConversation = Conversation(
      id: conversationRef.id,
      utilisateur1Id: ids[0],
      utilisateur2Id: ids[1],
      utilisateurIds: ids,
      unreadCountByUser: <String, int>{ids[0]: 0, ids[1]: 0},
      participantNames: _buildParticipantNames({
        currentUserId: currentUserName,
        otherUserId: otherUserName,
      }),
    );

    await conversationRef.set({...newConversation.toMap(), 'readableBy': ids});

    return conversationRef.id;
  }

  Future<String?> findExistingConversationId({
    required String currentUserId,
    required String otherUserId,
  }) async {
    final normalizedCurrentUserId = currentUserId.trim();
    final normalizedOtherUserId = otherUserId.trim();
    if (normalizedCurrentUserId.isEmpty ||
        normalizedOtherUserId.isEmpty ||
        normalizedCurrentUserId == normalizedOtherUserId) {
      return null;
    }

    final conversationId = buildConversationId(
      normalizedCurrentUserId,
      normalizedOtherUserId,
    );

    // The deterministic id first, as a single document read.
    //
    // The scan below exists only to recognise conversations created before
    // ids were derived from the pair, and it downloads *every* conversation
    // the reader takes part in to find at most one of them. Paying that on
    // every "Message" tap is the kind of cost a weak connection turns into a
    // ten-second wait on a button; the overwhelming majority of lookups are
    // answered by this one read.
    try {
      final direct = await _conversationsCollection.doc(conversationId).get();
      if (direct.exists) {
        return direct.id;
      }
    } catch (error, stackTrace) {
      // Not fatal: the scan can still find it (and will find a legacy id
      // this read never could).
      AppLogger.warning(
        'direct conversation lookup failed for $conversationId; falling back '
        'to the participant scan',
        source: 'ChatRepository.findExistingConversationId',
        error: error,
        stackTrace: stackTrace,
      );
    }

    final snapshot = await _conversationsCollection
        .where('readableBy', arrayContains: normalizedCurrentUserId)
        .get();

    String? legacyConversationId;
    for (final doc in snapshot.docs) {
      final participantIds = _normalizeParticipantIds(doc.data());
      if (!participantIds.contains(normalizedOtherUserId)) {
        continue;
      }

      if (doc.id == conversationId) {
        return doc.id;
      }

      legacyConversationId ??= doc.id;
    }

    return legacyConversationId;
  }

  Future<GuidedConversationStartResult> startGuidedConversation({
    required AppUser currentUser,
    required AppUser otherUser,
    required ContactContext context,
    required String contactReason,
    required String introMessage,
  }) async {
    // Un joueur gere n'a personne pour repondre, mineur ou pas : meme
    // chemin medie que le contact d'un mineur, jamais de conversation
    // directe. Voir targetIsManagedProfile() dans firestore.rules, qui
    // impose la meme condition cote serveur.
    if (otherUser.isMinorProfile || otherUser.isManagedProfile) {
      if (!currentUser.isVerifiedRecruiter) {
        throw StateError(
          otherUser.isMinorProfile
              ? 'Seuls les recruteurs vérifiés peuvent contacter un mineur.'
              : 'Seuls les recruteurs vérifiés peuvent contacter un joueur géré par une structure.',
        );
      }
      final intake = await _createMediatedContactIntake(
        currentUser: currentUser,
        otherUser: otherUser,
        context: context,
        contactReason: contactReason,
        introMessage: introMessage,
      );
      return GuidedConversationStartResult(
        conversationId: '',
        conversationCreated: false,
        contactIntake: intake,
      );
    }

    final normalizedReason = ContactIntake.normalizeReasonCode(contactReason);
    final normalizedIntro = introMessage.trim();
    final normalizedContext = ContactContext(
      type: context.type,
      id: context.id,
      title: context.title,
      sourceLabel: context.sourceLabel,
    );

    // La regle Firestore sur `conversations` (conversationPairIsAllowed)
    // refuse desormais toute paire ou aucun des deux cotes n'est le
    // support : ecrire la conversation directe plus bas serait rejetee.
    // Le contact_intake garde le vrai destinataire -- c'est lui qui rend la
    // demande exploitable par le suivi agence -- mais le fil de discussion
    // ouvert est celui avec le support, exactement comme
    // ConversationsScreen._newConversation le fait deja pour une nouvelle
    // conversation.
    final policy = await MessagingPolicyService().fetch(firestore: _firestore);
    if (policy.mediatedOnly &&
        !policy.isSupport(otherUser.uid) &&
        !policy.isSupport(currentUser.uid)) {
      return _startMediatedGuidedConversation(
        currentUser: currentUser,
        otherUser: otherUser,
        context: normalizedContext,
        contactReason: normalizedReason,
        introMessage: normalizedIntro,
        supportUid: policy.supportUid,
      );
    }

    final conversationId = buildConversationId(currentUser.uid, otherUser.uid);
    final conversationRef = _conversationsCollection.doc(conversationId);
    final ids = <String>[currentUser.uid, otherUser.uid]..sort();
    final existingConversationId = await findExistingConversationId(
      currentUserId: currentUser.uid,
      otherUserId: otherUser.uid,
    );
    if (existingConversationId != null) {
      final recoveredIntake = await _recoverMissingGuidedContactIntake(
        conversationRef: _conversationsCollection.doc(existingConversationId),
        currentUser: currentUser,
        otherUser: otherUser,
        context: normalizedContext,
        contactReason: normalizedReason,
        introMessage: normalizedIntro,
      );

      return GuidedConversationStartResult(
        conversationId: existingConversationId,
        conversationCreated: false,
        contactIntake: recoveredIntake,
      );
    }

    await _assertContactIntakeCooldownReady(currentUser.uid);

    final newConversation = Conversation(
      id: conversationRef.id,
      utilisateur1Id: ids[0],
      utilisateur2Id: ids[1],
      utilisateurIds: ids,
      unreadCountByUser: <String, int>{ids[0]: 0, ids[1]: 0},
      participantNames: _buildParticipantNames({
        currentUser.uid: currentUser.nom,
        otherUser.uid: otherUser.nom,
      }),
      createdVia: 'guided_first_contact',
      contextType: normalizedContext.normalizedType,
      contextId: normalizedContext.normalizedId,
      contextTitle:
          normalizedContext.normalizedTitle ?? normalizedContext.displayLabel,
      contactReason: normalizedReason,
      initiatedByUid: currentUser.uid,
      initiatedByRole: currentUser.role,
      agencyFollowUpStatus: AgencyFollowUpStatus.newLead,
      createdAt: DateTime.now(),
    );
    await conversationRef.set({...newConversation.toMap(), 'readableBy': ids});

    final firstMessageBody = buildGuidedFirstMessage(
      context: normalizedContext,
      reasonCode: normalizedReason,
      introMessage: normalizedIntro,
    );
    final firstMessage = Message(
      id: '',
      expediteurId: currentUser.uid,
      destinataireId: otherUser.uid,
      contenu: firstMessageBody,
      dateEnvoi: DateTime.now(),
      estLu: false,
    );

    final firstMessageId = await persistMessageAndConversation(
      conversationId: conversationId,
      message: firstMessage,
      senderId: currentUser.uid,
      recipientId: otherUser.uid,
    );

    final intake = await _createAndLinkGuidedContactIntake(
      conversationRef: conversationRef,
      currentUser: currentUser,
      otherUser: otherUser,
      context: normalizedContext,
      contactReason: normalizedReason,
      introMessage: normalizedIntro,
    );

    return GuidedConversationStartResult(
      conversationId: conversationId,
      conversationCreated: true,
      contactIntake: intake,
      firstMessageId: firstMessageId,
      firstMessageBody: firstMessageBody,
    );
  }

  static const Duration _contactIntakeCooldown = Duration(seconds: 60);

  Future<void> _assertContactIntakeCooldownReady(String requesterUid) async {
    try {
      final limitSnap = await _firestore
          .collection('contact_intake_limits')
          .doc(requesterUid)
          .get();
      if (!limitSnap.exists) return;
      final raw = limitSnap.data()?['lastIntakeAt'];
      final lastIntakeAt = raw is Timestamp ? raw.toDate() : null;
      if (lastIntakeAt != null &&
          DateTime.now().difference(lastIntakeAt) < _contactIntakeCooldown) {
        throw const ContactIntakeCooldownException();
      }
    } on ContactIntakeCooldownException {
      rethrow;
    } catch (_) {
      // Non-blocking best-effort pre-check; firestore.rules remains authority.
    }
  }

  /// Route une demande de mise en relation vers Adfoot Support.
  ///
  /// Appele quand la messagerie est mediatisee et qu'aucun des deux comptes
  /// n'est le support : la branche ordinaire de [startGuidedConversation]
  /// ecrirait une conversation directe que `conversationPairIsAllowed`
  /// refuserait desormais.
  Future<GuidedConversationStartResult> _startMediatedGuidedConversation({
    required AppUser currentUser,
    required AppUser otherUser,
    required ContactContext context,
    required String contactReason,
    required String introMessage,
    required String? supportUid,
  }) async {
    // Aucun compte de support nomme : la mediation ferme alors toute
    // messagerie (voir MessagingConfig.closesAllMessaging cote admin), donc
    // il n'y a nulle part ou router. La demande reste consignee pour le
    // suivi agence, sans conversation -- meme forme que pour un mineur.
    //
    // `supportUid == currentUser.uid` n'a pas besoin d'etre teste ici : le
    // seul appelant (startGuidedConversation) n'atteint cette methode qu'une
    // fois `!policy.isSupport(currentUser.uid)` deja verifie.
    if (supportUid == null) {
      final intake = await _createMediatedContactIntake(
        currentUser: currentUser,
        otherUser: otherUser,
        context: context,
        contactReason: contactReason,
        introMessage: introMessage,
      );
      return GuidedConversationStartResult(
        conversationId: '',
        conversationCreated: false,
        contactIntake: intake,
      );
    }

    // Rejette tot un requerant en cooldown, avant meme de resoudre la
    // conversation support : le message et le dossier plus bas sont de
    // toute facon ecrits dans un seul lot, donc une reussite precedente
    // reelle est ce que ce garde-fou protege, pas une ecriture partielle.
    await _assertContactIntakeCooldownReady(currentUser.uid);

    // Nom resolu au cas ou cette conversation support n'existe pas encore
    // -- ConversationsScreen._newConversation le fait deja de la meme
    // facon avant d'appeler ce meme createOrGetConversation.
    String? supportName;
    try {
      final supportDoc = await _publicProfilesCollection.doc(supportUid).get();
      supportName = supportDoc.data()?['nom']?.toString();
    } catch (_) {
      // Non bloquant : _buildParticipantNames omet simplement l'entree.
    }

    final conversationId = await createOrGetConversation(
      currentUserId: currentUser.uid,
      otherUserId: supportUid,
      currentUserName: currentUser.nom,
      otherUserName: supportName,
    );

    final firstMessageBody = buildGuidedFirstMessage(
      context: context,
      reasonCode: contactReason,
      introMessage: introMessage,
    );
    final firstMessage = Message(
      id: '',
      expediteurId: currentUser.uid,
      destinataireId: supportUid,
      contenu: firstMessageBody,
      dateEnvoi: DateTime.now(),
      estLu: false,
    );
    // Le message au support et le dossier de mise en relation sont ecrits
    // dans le meme lot plutot qu'en deux commits successifs : une coupure
    // entre les deux laissait sinon un message livre sans dossier, et une
    // nouvelle tentative le repetait (le cooldown ne protege que contre une
    // vraie reussite precedente, pas contre cette fenetre intermediaire).
    final messageRef = _conversationsCollection
        .doc(conversationId)
        .collection('messages')
        .doc();
    final conversationRef = _conversationsCollection.doc(conversationId);
    final built = _buildMediatedContactIntake(
      currentUser: currentUser,
      otherUser: otherUser,
      context: context,
      contactReason: contactReason,
      introMessage: introMessage,
      conversationId: conversationId,
    );

    final batch = _firestore.batch();
    batch.set(messageRef, firstMessage.copyWithId(messageRef.id).toMap());
    batch.set(conversationRef, <String, dynamic>{
      'lastMessage': firstMessage.contenu,
      'lastMessageDate': Timestamp.fromDate(firstMessage.dateEnvoi),
      'updatedAt': FieldValue.serverTimestamp(),
      'unreadCountByUser': <String, dynamic>{
        supportUid: FieldValue.increment(1),
        currentUser.uid: 0,
      },
    }, SetOptions(merge: true));
    batch.set(built.intakeRef, built.intake.toMap());
    batch.set(built.rateLimitRef, <String, dynamic>{
      'lastIntakeAt': FieldValue.serverTimestamp(),
    });
    await batch.commit();

    final firstMessageId = messageRef.id;
    final intake = built.intake;

    return GuidedConversationStartResult(
      conversationId: conversationId,
      conversationCreated: true,
      contactIntake: intake,
      firstMessageId: firstMessageId,
      firstMessageBody: firstMessageBody,
      conversationPartnerUid: supportUid,
    );
  }

  /// Construit (sans rien ecrire) une demande mediatisee et les references
  /// qui doivent etre posees dans le meme lot qu'elle -- le dossier et le
  /// relevement du cooldown, et pour [_startMediatedGuidedConversation]
  /// aussi le premier message, pour qu'une interruption entre les deux
  /// n'arrive jamais : soit tout est ecrit, soit rien ne l'est.
  _BuiltMediatedContactIntake _buildMediatedContactIntake({
    required AppUser currentUser,
    required AppUser otherUser,
    required ContactContext context,
    required String contactReason,
    required String introMessage,
    String? conversationId,
  }) {
    final normalizedIntro = introMessage.trim();
    if (normalizedIntro.isEmpty || normalizedIntro.length > 3000) {
      throw ArgumentError.value(introMessage, 'introMessage');
    }
    final intakeRef = _contactIntakesCollection.doc();
    final now = DateTime.now();
    final intake = ContactIntake(
      id: intakeRef.id,
      requesterUid: currentUser.uid,
      targetUid: otherUser.uid,
      requesterRole: currentUser.role,
      targetRole: otherUser.role,
      contextType: context.normalizedType,
      contextId: context.normalizedId,
      contextTitle: context.normalizedTitle,
      contactReason: ContactIntake.normalizeReasonCode(contactReason),
      introMessage: normalizedIntro,
      status: ContactIntakeStatus.newRequest,
      agencyFollowUpStatus: AgencyFollowUpStatus.newLead,
      conversationId: conversationId,
      requesterSnapshot: buildUserSnapshot(currentUser),
      targetSnapshot: buildUserSnapshot(otherUser),
      createdAt: now,
      updatedAt: now,
    );
    final rateLimitRef = _firestore
        .collection('contact_intake_limits')
        .doc(currentUser.uid);
    return _BuiltMediatedContactIntake(
      intake: intake,
      intakeRef: intakeRef,
      rateLimitRef: rateLimitRef,
    );
  }

  /// Consigne une demande mediatisee sans jamais ouvrir de conversation
  /// directe avec [otherUser] -- mineur, joueur gere, ou adulte ordinaire
  /// quand la messagerie est mediatisee et sans compte de support joignable.
  Future<ContactIntake> _createMediatedContactIntake({
    required AppUser currentUser,
    required AppUser otherUser,
    required ContactContext context,
    required String contactReason,
    required String introMessage,
    String? conversationId,
  }) async {
    await _assertContactIntakeCooldownReady(currentUser.uid);
    final built = _buildMediatedContactIntake(
      currentUser: currentUser,
      otherUser: otherUser,
      context: context,
      contactReason: contactReason,
      introMessage: introMessage,
      conversationId: conversationId,
    );
    final intake = built.intake;
    final intakeRef = built.intakeRef;
    final rateLimitRef = built.rateLimitRef;
    final batch = _firestore.batch();
    batch.set(intakeRef, intake.toMap());
    batch.set(rateLimitRef, <String, dynamic>{
      'lastIntakeAt': FieldValue.serverTimestamp(),
    });
    await batch.commit();
    return intake;
  }

  Future<ContactIntake?> _recoverMissingGuidedContactIntake({
    required DocumentReference<Map<String, dynamic>> conversationRef,
    required AppUser currentUser,
    required AppUser otherUser,
    required ContactContext context,
    required String contactReason,
    required String introMessage,
  }) async {
    final conversationSnap = await conversationRef.get();
    if (!conversationSnap.exists) {
      return null;
    }

    final conversationData = conversationSnap.data() ?? <String, dynamic>{};
    final createdVia = conversationData['createdVia']?.toString().trim();
    if (createdVia != 'guided_first_contact') {
      return null;
    }

    final existingIntakeId = conversationData['contactIntakeId']
        ?.toString()
        .trim();
    if (existingIntakeId != null && existingIntakeId.isNotEmpty) {
      final existingIntake = await _contactIntakesCollection
          .doc(existingIntakeId)
          .get();
      if (existingIntake.exists) {
        return ContactIntake.fromMap(
          existingIntake.data() ?? <String, dynamic>{},
          fallbackId: existingIntake.id,
        );
      }
    }

    return _createAndLinkGuidedContactIntake(
      conversationRef: conversationRef,
      currentUser: currentUser,
      otherUser: otherUser,
      context: context,
      contactReason: contactReason,
      introMessage: introMessage,
    );
  }

  Future<ContactIntake> _createAndLinkGuidedContactIntake({
    required DocumentReference<Map<String, dynamic>> conversationRef,
    required AppUser currentUser,
    required AppUser otherUser,
    required ContactContext context,
    required String contactReason,
    required String introMessage,
  }) async {
    final intakeRef = _contactIntakesCollection.doc();
    final now = DateTime.now();
    final intake = ContactIntake(
      id: intakeRef.id,
      requesterUid: currentUser.uid,
      targetUid: otherUser.uid,
      requesterRole: currentUser.role,
      targetRole: otherUser.role,
      contextType: context.normalizedType,
      contextId: context.normalizedId,
      contextTitle: context.normalizedTitle,
      contactReason: contactReason,
      introMessage: introMessage,
      status: ContactIntakeStatus.newRequest,
      agencyFollowUpStatus: AgencyFollowUpStatus.newLead,
      conversationId: conversationRef.id,
      requesterSnapshot: buildUserSnapshot(currentUser),
      targetSnapshot: buildUserSnapshot(otherUser),
      createdAt: now,
      updatedAt: now,
    );

    // contact_intakes has no Cloud Function in front of it, so the
    // 60s-per-requester cooldown lives in firestore.rules
    // (contactIntakeCooldownOk) instead — it reads this same-uid doc, which
    // must be bumped in the same batch as the intake create for the rule to
    // see a consistent before/after state.
    final rateLimitRef = _firestore
        .collection('contact_intake_limits')
        .doc(currentUser.uid);

    final batch = _firestore.batch();
    batch.set(intakeRef, intake.toMap());
    batch.set(conversationRef, <String, dynamic>{
      'contactIntakeId': intake.id,
      'agencyFollowUpStatus': AgencyFollowUpStatus.newLead,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
    batch.set(rateLimitRef, <String, dynamic>{
      'lastIntakeAt': FieldValue.serverTimestamp(),
    });
    await batch.commit();

    return intake;
  }

  Future<String> persistMessageAndConversation({
    required String conversationId,
    required Message message,
    required String senderId,
    required String recipientId,
  }) async {
    final messageRef = _conversationsCollection
        .doc(conversationId)
        .collection('messages')
        .doc();
    final conversationRef = _conversationsCollection.doc(conversationId);

    final batch = _firestore.batch();
    batch.set(messageRef, message.copyWithId(messageRef.id).toMap());
    batch.set(conversationRef, <String, dynamic>{
      'lastMessage': message.contenu,
      'lastMessageDate': Timestamp.fromDate(message.dateEnvoi),
      'updatedAt': FieldValue.serverTimestamp(),
      'unreadCountByUser': <String, dynamic>{
        recipientId: FieldValue.increment(1),
        senderId: 0,
      },
    }, SetOptions(merge: true));

    await batch.commit();
    return messageRef.id;
  }

  Future<bool> canSendMessage({
    required String senderId,
    required String recipientId,
  }) async {
    // Concurrent, not sequential: two independent document reads that used
    // to be awaited one after the other, so the check cost two full
    // round-trips before the send could even start.
    final policy = await MessagingPolicyService().fetch(firestore: _firestore);
    if (!policy.canOpenConversationWith(recipientId, senderUid: senderId)) return false;
    if (policy.mediatedOnly) {
      // The deployed rules check both adults, blocking and recipient preferences.
      // A support conversation may precede publication of the user's profile.
      return true;
    }
    final profiles = await Future.wait(<
      Future<DocumentSnapshot<Map<String, dynamic>>>
    >[
      _publicProfilesCollection.doc(senderId).get(),
      _publicProfilesCollection.doc(recipientId).get(),
    ]);
    final senderDoc = profiles[0];
    final recipientDoc = profiles[1];

    if (!senderDoc.exists || !recipientDoc.exists) {
      return false;
    }

    final senderAllow = senderDoc.data()?['allowMessages'] as bool? ?? true;
    final recipientAllow =
        recipientDoc.data()?['allowMessages'] as bool? ?? true;

    return senderAllow && recipientAllow;
  }

  Future<void> markMessageAsRead({
    required String conversationId,
    required String messageId,
  }) {
    return _conversationsCollection
        .doc(conversationId)
        .collection('messages')
        .doc(messageId)
        .update(<String, dynamic>{'estLu': true});
  }

  Future<void> setConversationUnreadToZero({
    required String conversationId,
    required String userId,
  }) {
    return _conversationsCollection.doc(conversationId).set(<String, dynamic>{
      'unreadCountByUser': <String, dynamic>{userId: 0},
    }, SetOptions(merge: true));
  }

  Future<void> markMessagesAsRead({
    required String conversationId,
    required String userId,
  }) async {
    final messagesRef = _conversationsCollection
        .doc(conversationId)
        .collection('messages');

    while (true) {
      final unreadMessages = await messagesRef
          .where('destinataireId', isEqualTo: userId)
          .where('estLu', isEqualTo: false)
          .limit(_messageWriteBatchLimit)
          .get();

      if (unreadMessages.docs.isEmpty) {
        break;
      }

      final batch = _firestore.batch();
      for (final doc in unreadMessages.docs) {
        batch.update(doc.reference, <String, dynamic>{'estLu': true});
      }
      await batch.commit();
    }

    await _conversationsCollection.doc(conversationId).set(<String, dynamic>{
      'unreadCountByUser': <String, dynamic>{userId: 0},
    }, SetOptions(merge: true));
  }

  Future<Map<String, dynamic>?> fetchConversationData(
    String conversationId,
  ) async {
    final doc = await _conversationsCollection.doc(conversationId).get();
    return doc.data();
  }

  Future<void> deleteMessage({
    required String conversationId,
    required String messageId,
  }) async {
    final conversationRef = _conversationsCollection.doc(conversationId);
    final messageRef = conversationRef.collection('messages').doc(messageId);

    final messageSnapshot = await messageRef.get();
    if (!messageSnapshot.exists) {
      return;
    }

    final messageData = messageSnapshot.data() ?? <String, dynamic>{};
    messageData['id'] = messageSnapshot.id;
    final deletedMessage = Message.fromMap(messageData);

    final conversationSnapshot = await conversationRef.get();
    final conversationData = conversationSnapshot.data();
    final currentRecipientUnread = deletedMessage.destinataireId.trim().isEmpty
        ? 0
        : _extractUnreadCount(conversationData, deletedMessage.destinataireId);

    await messageRef.delete();

    final latestMessageSnapshot = await conversationRef
        .collection('messages')
        .orderBy('dateEnvoi', descending: true)
        .limit(1)
        .get();

    final patch = <String, dynamic>{'updatedAt': FieldValue.serverTimestamp()};

    if (latestMessageSnapshot.docs.isEmpty) {
      patch['lastMessage'] = FieldValue.delete();
      patch['lastMessageDate'] = null;
    } else {
      final latestMessage = Message.fromMap(
        latestMessageSnapshot.docs.first.data(),
      );
      patch['lastMessage'] = latestMessage.contenu;
      patch['lastMessageDate'] = Timestamp.fromDate(latestMessage.dateEnvoi);
    }

    if (!deletedMessage.estLu &&
        deletedMessage.destinataireId.trim().isNotEmpty) {
      patch['unreadCountByUser'] = <String, dynamic>{
        deletedMessage.destinataireId: currentRecipientUnread > 0
            ? currentRecipientUnread - 1
            : 0,
      };
    }

    await conversationRef.set(patch, SetOptions(merge: true));
  }

  Future<void> deleteConversation(String conversationId) async {
    // Firestore rules intentionally prohibit a participant from deleting
    // messages authored by the other participant. Deleting the conversation
    // document triggers `cleanupDeletedConversationMessages` server-side to
    // purge the subcollection cleanly.
    final conversationRef = _conversationsCollection.doc(conversationId);
    await conversationRef.delete();
  }

  Stream<AppUser?> watchUserById(String uid) {
    return _publicProfilesCollection.doc(uid).snapshots().map((snapshot) {
      if (!snapshot.exists) {
        return null;
      }
      final data = snapshot.data();
      if (data == null) {
        return null;
      }
      // A withheld profile (see withheldProjection() in
      // functions/src/public_profile_projection.ts) is still a document --
      // treated as absent here too, exactly as before the tombstone existed,
      // rather than parsed into a bogus "Nom inconnu" chat partner identity.
      if (data['profileState'] == 'withheld') {
        return null;
      }
      return AppUser.fromPublicProfile(data);
    });
  }

  Future<void> setActiveConversation({
    required String uid,
    required String? conversationId,
  }) {
    return _usersCollection.doc(uid).update(<String, dynamic>{
      'activeConversationId': conversationId,
      'activeAt': FieldValue.serverTimestamp(),
    });
  }

  Future<void> touchActiveConversation(String uid) {
    return _usersCollection.doc(uid).update(<String, dynamic>{
      'activeAt': FieldValue.serverTimestamp(),
    });
  }

  static Map<String, dynamic> buildUserSnapshot(AppUser user) {
    final organization = _resolveUserOrganization(user);

    // Private contact fields (`email`, `phone`) must never be copied into
    // `contact_intakes` snapshots because `targetUid` has read access to the
    // intake document.
    return <String, dynamic>{
      'uid': user.uid,
      'nom': user.nom,
      'displayName': user.nom,
      'role': user.role,
      'photoProfil': user.photoProfil,
      'organisation': ?organization,
    };
  }

  static String? _resolveUserOrganization(AppUser user) {
    for (final value in <String?>[
      user.nomClub,
      user.entreprise,
      // Le club type d'abord ; les deux anciens champs ne servent plus qu'aux
      // comptes anterieurs a la bascule, que le premier enregistrement du
      // profil convertit.
      user.football.currentClubName,
      user.clubActuel,
      user.team,
    ]) {
      final normalized = value?.trim();
      if (normalized != null && normalized.isNotEmpty) {
        return normalized;
      }
    }
    return null;
  }

  static List<String> _normalizeParticipantIds(Map<String, dynamic> data) {
    final rawIds = data['utilisateurIds'];
    if (rawIds is Iterable) {
      return rawIds
          .map((value) => value.toString().trim())
          .where((value) => value.isNotEmpty)
          .toList(growable: false);
    }

    final ids = <String>[
      data['utilisateur1Id']?.toString().trim() ?? '',
      data['utilisateur2Id']?.toString().trim() ?? '',
    ]..removeWhere((value) => value.isEmpty);
    return ids;
  }

  // Composed in the requester's own locale at creation time, not each
  // reader's -- this text is stored once on the conversation/intake
  // document, not re-rendered per viewer. Same limitation as the event/offer
  // push notification bodies.
  static String buildGuidedFirstMessage({
    required ContactContext context,
    required String reasonCode,
    required String introMessage,
  }) {
    final reasonLabel = ContactIntake.reasonLabel(reasonCode);
    final parts = <String>[
      'chatGuidedFirstContactIntro'.tr,
      'chatGuidedFirstContactReasonPart'.trParams({'reason': reasonLabel}),
    ];

    final contextLabel = context.displayLabel;
    final contextTitle = context.normalizedTitle;
    if (contextLabel.isNotEmpty && contextTitle != null) {
      parts.add(
        'chatGuidedFirstContactContextWithTitlePart'.trParams({
          'label': contextLabel,
          'title': contextTitle,
        }),
      );
    } else if (contextLabel.isNotEmpty &&
        context.normalizedType != ContactContextType.none) {
      parts.add(
        'chatGuidedFirstContactContextPart'.trParams({'label': contextLabel}),
      );
    }

    if (introMessage.trim().isNotEmpty) {
      parts.add(introMessage.trim());
    }

    return parts.join(' ');
  }
}

extension on Message {
  Message copyWithId(String id) {
    return Message(
      id: id,
      expediteurId: expediteurId,
      destinataireId: destinataireId,
      contenu: contenu,
      dateEnvoi: dateEnvoi,
      estLu: estLu,
    );
  }
}
