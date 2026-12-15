import 'dart:async';

import 'package:adfoot/models/contact_intake.dart';
import 'package:adfoot/controller/auth_controller.dart';
import 'package:adfoot/controller/push_notification.dart';
import 'package:adfoot/controller/user_controller.dart';
import 'package:adfoot/models/message_converstion.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/auth/auth_diagnostics.dart';
import 'package:adfoot/services/auth/auth_session_service.dart';
import 'package:adfoot/services/chat/chat_repository.dart';
import 'package:adfoot/services/messaging_policy_service.dart';
import 'package:adfoot/utils/video_ui_strings.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:get/get.dart';
import 'package:adfoot/services/app_logger.dart';

typedef ChatNotificationSender =
    Future<void> Function({
      required String title,
      required String body,
      required String recipientUid,
      required String contextType,
      required String contextData,
      required String messageId,
    });

class ChatFlowException implements Exception {
  const ChatFlowException(this.message);

  final String message;

  @override
  String toString() => message;
}

class ChatController extends GetxController {
  ChatController({
    AuthSessionService? authSessionService,
    ChatRepository? chatRepository,
    ChatNotificationSender? notificationSender,
    this._protectedAccessDeniedHandler,
    this._currentUidResolver,
  }) : _authSessionService = authSessionService ?? AuthSessionService(),
       _chatRepository = chatRepository ?? ChatRepository(),
       _notificationSender =
           notificationSender ?? PushNotificationService.sendNotification;

  final AuthSessionService _authSessionService;
  final ChatRepository _chatRepository;
  final ChatNotificationSender _notificationSender;
  final Future<void> Function()? _protectedAccessDeniedHandler;
  final String? Function()? _currentUidResolver;

  final Rx<List<Conversation>> _conversations = Rx<List<Conversation>>(
    <Conversation>[],
  );
  List<Conversation> get conversations => _conversations.value;

  final RxInt _totalUnread = 0.obs;
  int get totalUnread => _totalUnread.value;
  final RxBool _hasMoreConversations = false.obs;
  bool get hasMoreConversations => _hasMoreConversations.value;
  int _conversationWindow = ChatRepository.defaultConversationWindow;

  StreamSubscription<User?>? _authSub;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _convSub;

  int _bindEpoch = 0;
  String? _boundUid;

  bool _isPermissionDenied(Object error) =>
      error is FirebaseException && error.code == 'permission-denied';

  String? _resolvedCurrentUid() {
    final injected = _currentUidResolver?.call()?.trim();
    if (injected != null && injected.isNotEmpty) {
      return injected;
    }

    if (Get.isRegistered<AuthController>()) {
      final authController = Get.find<AuthController>();
      final currentUid = authController.currentUid?.trim();
      if (currentUid != null && currentUid.isNotEmpty) {
        return currentUid;
      }
    }

    return _authSessionService.currentUser?.uid;
  }

  Future<void> _handleProtectedAccessDenied() async {
    final protectedAccessDeniedHandler = _protectedAccessDeniedHandler;
    if (protectedAccessDeniedHandler != null) {
      await protectedAccessDeniedHandler();
      return;
    }

    if (!Get.isRegistered<UserController>()) {
      return;
    }

    await Get.find<UserController>().handleProtectedAccessDenied(
      fallbackTitle: VideoUiStrings.protectedAccessTitle,
      fallbackMessage: VideoUiStrings.protectedAccessMessage,
    );
  }

  @override
  void onInit() {
    super.onInit();

    _authSub = _authSessionService.idTokenChanges().listen(
      (user) {
        if (user == null) {
          _resetLocalState();
          _unbindConversations();
          _boundUid = null;
          return;
        }
        _bindConversationsFor(user.uid);
      },
      // Nothing re-subscribes. From here on chat stops reacting to auth at
      // all: conversations stay bound to whoever was signed in, a sign-out
      // leaves them on screen, and a sign-in never binds. `debug` writes
      // nowhere in a release build, so it looked like chat simply not
      // working. Same stream and same failure as UserController's, hence the
      // same stage — one incident, not two.
      onError: (Object error) => AuthDiagnostics.failure(
        'auth state stream failed; chat has stopped following the session',
        stage: 'auth_stream',
        error: error,
      ),
    );

    final uid = _resolvedCurrentUid();
    if (uid != null) {
      _bindConversationsFor(uid);
    }
  }

  @override
  void onClose() {
    _authSub?.cancel();
    _unbindConversations();
    super.onClose();
  }

  void refreshConversations() {
    final uid = _resolvedCurrentUid();
    if (uid == null) {
      _resetLocalState();
      _unbindConversations();
      _boundUid = null;
      return;
    }

    if (_boundUid == uid && _convSub != null) {
      _unbindConversations();
      _boundUid = null;
      _bindConversationsFor(uid);
      return;
    }

    _bindConversationsFor(uid);
  }

  void loadMoreConversations() {
    if (!_hasMoreConversations.value || _boundUid == null) return;
    _conversationWindow += ChatRepository.conversationWindowIncrement;
    final uid = _boundUid!;
    _unbindConversations();
    _boundUid = null;
    _bindConversationsFor(uid);
  }

  Stream<AppUser?> watchUserById(String uid) {
    return _chatRepository.watchUserById(uid);
  }

  Stream<Conversation?> watchConversationById(String conversationId) {
    return _chatRepository.watchConversationById(conversationId);
  }

  Future<void> setActiveConversation({
    required String uid,
    String? conversationId,
  }) {
    return _chatRepository.setActiveConversation(
      uid: uid,
      conversationId: conversationId,
    );
  }

  Future<void> touchActiveConversation(String uid) {
    return _chatRepository.touchActiveConversation(uid);
  }

  void _resetLocalState() {
    _conversations.value = <Conversation>[];
    _totalUnread.value = 0;
    _hasMoreConversations.value = false;
    _conversationWindow = ChatRepository.defaultConversationWindow;
    _conversations.refresh();
    update();
  }

  void _bindConversationsFor(String userId) {
    final currentProfile = Get.isRegistered<UserController>()
        ? Get.find<UserController>().user
        : null;
    if (currentProfile != null &&
        currentProfile.uid == userId &&
        currentProfile.isMinorProfile) {
      _resetLocalState();
      _unbindConversations();
      _boundUid = null;
      return;
    }

    if (_boundUid == userId && _convSub != null) {
      return;
    }

    _boundUid = userId;
    _unbindConversations();

    final myEpoch = ++_bindEpoch;

    _convSub = _chatRepository
        .watchConversationsForUser(userId, limit: _conversationWindow)
        .listen(
          (snapshot) {
            try {
              if (myEpoch != _bindEpoch) {
                return;
              }

              _hasMoreConversations.value =
                  snapshot.docs.length > _conversationWindow;
              final items = snapshot.docs.take(_conversationWindow).map((doc) {
                final data = doc.data();
                data['id'] = doc.id;

                final conv = Conversation.fromMap(data);
                final unread = _extractUnreadCount(data, userId);
                conv.unreadMessagesCount = unread;
                conv.unreadCountByUser[userId] = unread;
                return conv;
              }).toList();

              if (myEpoch != _bindEpoch) {
                return;
              }

              _conversations.value = items;
              _recalculateTotalUnread();
              _conversations.refresh();
              update();
            } catch (error, st) {
              AppLogger.warning(
                "Erreur lors du chargement des conversations : $error",
                source: 'ChatController._bindConversationsFor',
                error: error,
                stackTrace: st,
              );
            }
          },
          onError: (Object error) {
            // Cleared because the subscription is dead, and saying so is what
            // lets the app recover on its own.
            //
            // `_bindConversationsFor` returns early while `_convSub` is not
            // null, so a stale handle here blocked the one automatic path
            // back: the `idTokenChanges` event that fires on every token
            // refresh, roughly hourly, calls it and would otherwise rebind.
            // Only a manual pull-to-refresh could clear it, because
            // `refreshConversations` unbinds first.
            _convSub = null;

            final isMinorAccount =
                Get.isRegistered<UserController>() &&
                Get.find<UserController>().user?.isMinorProfile == true;
            if (_isPermissionDenied(error) && isMinorAccount) {
              _resetLocalState();
              return;
            }

            // And it was invisible. The conversation list and the unread
            // badge in the navigation bar simply froze on their last value:
            // messages kept arriving, the badge never moved, and `debug` is
            // dropped outright by AppLogger in a release build.
            AppLogger.error(
              'conversation watch stopped; the list and the unread badge '
              'will not update until it is rebound',
              source: 'chat/conversation_watch',
              error: error,
            );

            if (_isPermissionDenied(error)) {
              _resetLocalState();
              unawaited(_handleProtectedAccessDenied());
            }
          },
        );
  }

  void _unbindConversations() {
    _convSub?.cancel();
    _convSub = null;
  }

  int _extractUnreadCount(Map<String, dynamic> data, String userId) {
    final raw = data['unreadCountByUser'];
    if (raw is! Map) {
      return 0;
    }
    final value = raw[userId];
    if (value is int) {
      return value;
    }
    return int.tryParse('$value') ?? 0;
  }

  void _recalculateTotalUnread() {
    final total = _conversations.value.fold<int>(
      0,
      (totalUnread, c) => totalUnread + c.unreadMessagesCount,
    );
    _totalUnread.value = total;
  }

  Future<String> createOrGetConversation({
    required String currentUserId,
    required String otherUserId,
    String? currentUserName,
    String? otherUserName,
  }) async {
    if (currentUserId.trim().isEmpty || otherUserId.trim().isEmpty) {
      throw ChatFlowException('chatInvalidConversationIdsMessage'.tr);
    }

    if (currentUserId == otherUserId) {
      throw ChatFlowException('chatCannotChatWithSelfMessage'.tr);
    }

    try {
      // Inside the try, not before it. The block pre-check is a Firestore
      // read like any other; when it threw from out here the exception
      // reached the screen raw, and every caller's generic `catch` turned it
      // into "impossible de démarrer la conversation" with no clue as to
      // which read had failed. Mapped errors are the point of this method.
      if (await _chatRepository.isBlockedPair(
        uidA: currentUserId,
        uidB: otherUserId,
      )) {
        throw ChatFlowException('chatBlockedMessage'.tr);
      }

      return await _chatRepository.createOrGetConversation(
        currentUserId: currentUserId,
        otherUserId: otherUserId,
        currentUserName: currentUserName,
        otherUserName: otherUserName,
      );
    } on ChatFlowException {
      // Already a message for the user ("vous ne pouvez plus échanger…");
      // the generic clause below would relabel it as a start failure.
      rethrow;
    } on FirebaseException catch (error, st) {
      AppLogger.warning(
        "Erreur création conversation firebase : $error",
        source: 'ChatController.createOrGetConversation',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        throw ChatFlowException('sessionClosedReconnectMessage'.tr);
      }
      throw ChatFlowException('chatStartConversationFailedMessage'.tr);
    } catch (error, st) {
      AppLogger.warning(
        "Erreur création conversation : $error",
        source: 'ChatController.createOrGetConversation',
        error: error,
        stackTrace: st,
      );
      throw ChatFlowException('chatStartConversationFailedMessage'.tr);
    }
  }

  Future<String?> findExistingConversationId({
    required String currentUserId,
    required String otherUserId,
  }) async {
    try {
      final policy = await MessagingPolicyService().fetch();
      if (!policy.canOpenConversationWith(otherUserId, senderUid: currentUserId)) {
        return null;
      }
      return await _chatRepository.findExistingConversationId(
        currentUserId: currentUserId,
        otherUserId: otherUserId,
      );
    } on FirebaseException catch (error, st) {
      AppLogger.warning(
        "Erreur recherche conversation firebase : $error",
        source: 'ChatController.findExistingConversationId',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
      }
      return null;
    } catch (error, st) {
      AppLogger.warning(
        "Erreur recherche conversation : $error",
        source: 'ChatController.findExistingConversationId',
        error: error,
        stackTrace: st,
      );
      return null;
    }
  }

  Future<GuidedConversationStartResult> startGuidedConversation({
    required AppUser currentUser,
    required AppUser otherUser,
    required ContactContext context,
    required String contactReason,
    required String introMessage,
  }) async {
    try {
      // See createOrGetConversation: the pre-check belongs inside the try,
      // so a failed Firestore read becomes a mapped ChatFlowException instead
      // of escaping raw into each screen's generic `catch`.
      if (await _chatRepository.isBlockedPair(
        uidA: currentUser.uid,
        uidB: otherUser.uid,
      )) {
        throw ChatFlowException('chatBlockedMessage'.tr);
      }

      final result = await _chatRepository.startGuidedConversation(
        currentUser: currentUser,
        otherUser: otherUser,
        context: context,
        contactReason: contactReason,
        introMessage: introMessage,
      );

      if (result.conversationCreated && result.conversationId.isNotEmpty) {
        final notificationBody =
            (result.firstMessageBody?.trim().isNotEmpty ?? false)
            ? result.firstMessageBody!.trim()
            : introMessage.trim();
        final notificationMessageId =
            (result.firstMessageId?.trim().isNotEmpty ?? false)
            ? result.firstMessageId!.trim()
            : (result.contactIntake?.id ?? '');
        if (notificationBody.isNotEmpty && notificationMessageId.isNotEmpty) {
          try {
            await _notificationSender(
              title: 'chatNewMessageNotificationTitle'.tr,
              body: notificationBody,
              // Une demande mediatisee ouvre la conversation avec Adfoot
              // Support, pas avec otherUser : voir
              // GuidedConversationStartResult.conversationPartnerUid.
              recipientUid: result.conversationPartnerUid ?? otherUser.uid,
              contextType: 'message',
              contextData: result.conversationId,
              messageId: notificationMessageId,
            );
          } catch (notificationError, notificationStackTrace) {
            AppLogger.warning(
              'Notification message non bloquante: '
              '$notificationError\n$notificationStackTrace',
              source: 'ChatController.startGuidedConversation',
              error: notificationError,
              stackTrace: notificationStackTrace,
            );
          }
        }
      }

      return result;
    } on ContactIntakeCooldownException {
      throw ChatFlowException('chatGuidedContactCooldownMessage'.tr);
    } on ChatFlowException {
      rethrow;
    } on FirebaseException catch (error, st) {
      AppLogger.warning(
        "Erreur création contact guide firebase : $error",
        source: 'ChatController.startGuidedConversation',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        throw ChatFlowException('sessionClosedReconnectMessage'.tr);
      }
      throw ChatFlowException('chatStartGuidedContactFailedMessage'.tr);
    } catch (error, st) {
      AppLogger.warning(
        "Erreur création contact guide : $error",
        source: 'ChatController.startGuidedConversation',
        error: error,
        stackTrace: st,
      );
      throw ChatFlowException('chatStartGuidedContactFailedMessage'.tr);
    }
  }

  /// Messages loaded when a conversation opens.
  ///
  /// Re-exported from [ChatRepository] so the chat screen can size its window
  /// without importing a repository — screens talk to controllers, and
  /// test/architecture_guardrails_test.dart holds that line.
  static const int defaultMessageWindow = ChatRepository.defaultMessageWindow;

  /// Extra messages loaded each time the reader scrolls back through history.
  static const int messageWindowIncrement =
      ChatRepository.messageWindowIncrement;

  /// The most recent [limit] messages of a conversation, newest first.
  ///
  /// [limit] is the reader's current window, widened by the chat screen as it
  /// scrolls back. See [defaultMessageWindow].
  Stream<List<Message>> getMessages(
    String conversationId, {
    int limit = defaultMessageWindow,
  }) {
    if (conversationId.isEmpty) {
      AppLogger.debug("Erreur : conversationId vide");
      return const Stream<List<Message>>.empty();
    }

    return _chatRepository.watchMessages(conversationId, limit: limit);
  }

  Future<void> sendMessage({
    required String conversationId,
    required String senderId,
    required String recipientId,
    required String content,
    bool skipPermissionCheck = false,
  }) async {
    final normalizedConversationId = conversationId.trim();
    final normalizedSenderId = senderId.trim();
    final normalizedRecipientId = recipientId.trim();
    final normalizedContent = content.trim();

    if (normalizedConversationId.isEmpty ||
        normalizedSenderId.isEmpty ||
        normalizedRecipientId.isEmpty) {
      throw ChatFlowException('chatInvalidSessionMessage'.tr);
    }

    if (normalizedContent.isEmpty) {
      throw ChatFlowException('chatEmptyMessageError'.tr);
    }

    if (normalizedContent.length > 2000) {
      throw ChatFlowException('chatMessageTooLongError'.tr);
    }

    try {
      final blocked = await _chatRepository.isBlockedPair(
        uidA: normalizedSenderId,
        uidB: normalizedRecipientId,
      );
      if (blocked) {
        throw ChatFlowException('chatBlockedMessage'.tr);
      }

      if (!skipPermissionCheck) {
        final canSend = await canSendMessage(
          senderId: normalizedSenderId,
          recipientId: normalizedRecipientId,
        );
        if (!canSend) {
          throw ChatFlowException('chatSendingDisabledMessage'.tr);
        }
      }

      final message = Message(
        id: '',
        expediteurId: normalizedSenderId,
        destinataireId: normalizedRecipientId,
        contenu: normalizedContent,
        dateEnvoi: DateTime.now(),
        estLu: false,
      );

      final messageId = await _chatRepository.persistMessageAndConversation(
        conversationId: normalizedConversationId,
        message: message,
        senderId: normalizedSenderId,
        recipientId: normalizedRecipientId,
      );

      final idx = _conversations.value.indexWhere(
        (c) => c.id == normalizedConversationId,
      );
      if (idx != -1) {
        _conversations.value[idx].lastMessage = normalizedContent;
        _conversations.value[idx].lastMessageDate = DateTime.now();
        _conversations.value[idx].unreadCountByUser[normalizedSenderId] = 0;
        _conversations.value[idx].unreadMessagesCount =
            _conversations.value[idx].unreadCountByUser[_boundUid ??
                normalizedSenderId] ??
            0;
        _recalculateTotalUnread();
        _conversations.refresh();
        update();
      }

      try {
        await _notificationSender(
          // Composed in the sender's own locale, not the recipient's --
          // the push payload has no way to know the reader's app locale at
          // send time. Same limitation applies to every other push
          // notification title in this app (e.g. event_controller.dart).
          title: 'chatNewMessageNotificationTitle'.tr,
          body: normalizedContent,
          recipientUid: normalizedRecipientId,
          contextType: 'message',
          contextData: normalizedConversationId,
          messageId: messageId,
        );
      } catch (notificationError, notificationStackTrace) {
        AppLogger.warning(
          'Notification message non bloquante: '
          '$notificationError\n$notificationStackTrace',
          source: 'ChatController.sendMessage',
          error: notificationError,
          stackTrace: notificationStackTrace,
        );
      }
    } on ChatFlowException {
      rethrow;
    } on FirebaseException catch (error, st) {
      AppLogger.warning(
        "Erreur envoi message firebase : ${error.code} ${error.message}",
        source: 'ChatController.sendMessage',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        // chat_screen.dart checks the mediated policy before ever calling
        // sendMessage, so this only fires on a stale client cache (up to
        // five minutes old -- MessagingPolicyService.fetch's default maxAge)
        // racing a policy just turned on. Without this check the refusal
        // reached the generic session-closed handling below, which is wrong:
        // the account is not revoked, the conversation itself just stopped
        // being a channel Adfoot allows.
        final policy = MessagingPolicyService().cached;
        if (!policy.canOpenConversationWith(
          normalizedRecipientId,
          senderUid: normalizedSenderId,
        )) {
          throw ChatFlowException('messagingMediatedMessage'.tr);
        }
        unawaited(_handleProtectedAccessDenied());
        throw ChatFlowException('sessionClosedReconnectMessage'.tr);
      }
      throw ChatFlowException('chatSendFailedConnectionMessage'.tr);
    } catch (error, st) {
      AppLogger.warning(
        "Erreur envoi message : $error",
        source: 'ChatController.sendMessage',
        error: error,
        stackTrace: st,
      );
      throw ChatFlowException('chatSendFailedRetryMessage'.tr);
    }
  }

  Future<bool> canSendMessage({
    required String senderId,
    required String recipientId,
  }) async {
    try {
      return await _chatRepository.canSendMessage(
        senderId: senderId,
        recipientId: recipientId,
      );
    } on FirebaseException catch (error, st) {
      AppLogger.warning(
        "Erreur vérification messagerie firebase : $error",
        source: 'ChatController.canSendMessage',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<void> markMessageAsRead({
    required String conversationId,
    required String messageId,
  }) async {
    try {
      await _chatRepository.markMessageAsRead(
        conversationId: conversationId,
        messageId: messageId,
      );

      final userId = _authSessionService.currentUser?.uid;
      if (userId != null) {
        await _chatRepository.setConversationUnreadToZero(
          conversationId: conversationId,
          userId: userId,
        );
      }
    } catch (error, st) {
      AppLogger.warning(
        "Erreur mise à jour message lu : $error",
        source: 'ChatController.markMessageAsRead',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
      }
    }
  }

  Future<void> markMessagesAsRead(String conversationId, String userId) async {
    try {
      await _chatRepository.markMessagesAsRead(
        conversationId: conversationId,
        userId: userId,
      );

      final index = _conversations.value.indexWhere(
        (c) => c.id == conversationId,
      );
      if (index != -1) {
        _conversations.value[index].unreadCountByUser[userId] = 0;
        _conversations.value[index].unreadMessagesCount = 0;
        _recalculateTotalUnread();
        _conversations.refresh();
        update();
      }
    } catch (error, st) {
      AppLogger.warning(
        "Erreur mise à jour messages lus : $error",
        source: 'ChatController.markMessagesAsRead',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
      }
    }
  }

  void markAllAsReadLocal() {
    final uid = _authSessionService.currentUser?.uid;
    if (uid == null) {
      return;
    }

    for (final conv in _conversations.value) {
      conv.unreadCountByUser[uid] = 0;
      conv.unreadMessagesCount = 0;
    }
    _recalculateTotalUnread();
    _conversations.refresh();
    update();

    Future.microtask(markAllAsReadOnServer);
  }

  Future<void> markAllAsReadOnServer() async {
    final userId = _authSessionService.currentUser?.uid;
    if (userId == null) {
      return;
    }

    for (final conv in _conversations.value) {
      try {
        await _chatRepository.markMessagesAsRead(
          conversationId: conv.id,
          userId: userId,
        );
      } catch (error, st) {
        AppLogger.warning(
          "Erreur markAllAsReadOnServer conv ${conv.id} : $error",
          source: 'ChatController.markAllAsReadOnServer',
          error: error,
          stackTrace: st,
        );
        if (_isPermissionDenied(error)) {
          unawaited(_handleProtectedAccessDenied());
          return;
        }
      }
    }
  }

  Future<void> _syncUnreadFromConversation(
    String conversationId,
    String userId,
  ) async {
    final data = await _chatRepository.fetchConversationData(conversationId);
    if (data == null) {
      return;
    }

    final unread = _extractUnreadCount(data, userId);
    final index = _conversations.value.indexWhere(
      (c) => c.id == conversationId,
    );
    if (index != -1) {
      _conversations.value[index].unreadCountByUser[userId] = unread;
      _conversations.value[index].unreadMessagesCount = unread;
      _recalculateTotalUnread();
      _conversations.refresh();
      update();
    }
  }

  Future<void> deleteMessage(String conversationId, String messageId) async {
    try {
      await _chatRepository.deleteMessage(
        conversationId: conversationId,
        messageId: messageId,
      );

      final currentUid = _authSessionService.currentUser?.uid;
      if (currentUid != null) {
        await _syncUnreadFromConversation(conversationId, currentUid);
      }
    } on FirebaseException catch (error, st) {
      AppLogger.warning(
        "Erreur suppression message firebase : ${error.code} ${error.message}",
        source: 'ChatController.deleteMessage',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        throw ChatFlowException('sessionClosedReconnectMessage'.tr);
      }
      throw ChatFlowException('chatDeleteFailedConnectionMessage'.tr);
    } catch (error, st) {
      AppLogger.warning(
        "Erreur suppression message : $error",
        source: 'ChatController.deleteMessage',
        error: error,
        stackTrace: st,
      );
      throw ChatFlowException('chatDeleteFailedRetryMessage'.tr);
    }
  }

  Future<void> deleteConversation(String conversationId) async {
    try {
      await _chatRepository.deleteConversation(conversationId);
      _conversations.value.removeWhere((c) => c.id == conversationId);
      _recalculateTotalUnread();
      _conversations.refresh();
      update();
    } on FirebaseException catch (error, st) {
      AppLogger.warning(
        "Erreur suppression conversation firebase : "
        "${error.code} ${error.message}",
        source: 'ChatController.deleteConversation',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        throw ChatFlowException('sessionClosedReconnectMessage'.tr);
      }
      throw ChatFlowException('chatDeleteFailedConnectionMessage'.tr);
    } catch (error, st) {
      AppLogger.warning(
        "Erreur suppression conversation : $error",
        source: 'ChatController.deleteConversation',
        error: error,
        stackTrace: st,
      );
      throw ChatFlowException('chatDeleteFailedRetryMessage'.tr);
    }
  }
}
