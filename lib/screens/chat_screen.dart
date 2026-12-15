import 'dart:async';
import 'dart:math' as math;

import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/widgets/ad_avatar.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';

import 'package:adfoot/controller/auth_controller.dart';
import 'package:adfoot/controller/block_controller.dart';
import 'package:adfoot/controller/user_controller.dart';
import 'package:adfoot/models/contact_intake.dart';
import 'package:adfoot/models/message_converstion.dart';
import 'package:adfoot/services/auth/auth_session_service.dart';
import 'package:adfoot/services/contact_intake_feedback_service.dart';
import 'package:adfoot/services/messaging_policy_service.dart';
import '../controller/chat_controller.dart';
import '../models/user.dart';
import '../theme/ad_colors.dart';
import '../widgets/ad_app_bar.dart';
import '../widgets/ad_button.dart';
import '../widgets/ad_dialogs.dart';
import '../widgets/ad_feedback.dart';
import '../widgets/ad_pitch_touchline.dart';
import '../widgets/ad_state_panel.dart';
import 'package:adfoot/services/app_logger.dart';

part 'chat_screen_widgets.dart';

/// ------------------------------
/// Mini design system Chat (simple, moderne, safe)
/// - Zéro impact logique : uniquement UI
/// - Adapté aux réseaux lents (pas de widgets lourds)
/// ------------------------------
class ChatUi {
  // Spacing
  static const double pagePad = 14;
  static const double bubblePadH = 12;
  static const double bubblePadV = 10;
  static const double bubbleRadius = 18;
  static const double bubbleMaxWidthFactor = 0.78;
  static const double avatarRadius = 18;

  // Text sizes
  static const double msgFont = 15.5;
  static const double metaFont = 11.5;

  // Colors (cohérent avec ton thème brand teal)
  // Astuce: on s'appuie sur ColorScheme quand possible (dark mode friendly),
  // mais on garde des fallback stables.
  static Color sentBubble(ColorScheme cs) =>
      cs.primaryContainer; // accent brand / teal-ish
  static Color receivedBubble(ColorScheme cs) =>
      cs.surfaceContainerHigh; // gris clair moderne

  static Color sentText(ColorScheme cs) => cs.onPrimaryContainer;
  static Color receivedText(ColorScheme cs) => cs.onSurface;

  static Color meta(ColorScheme cs) => cs.onSurface.withValues(alpha: 0.62);

  static const Color onlineDot = AdColors.success;
}

class ChatScreen extends StatefulWidget {
  final String conversationId;
  final AppUser otherUser;
  final String initialDraft;

  static bool _openingSupport = false;

  static Future<void> openSupport(
    AppUser sender,
    AppLocalizations l10n, {
    ContactContext? source,
    bool protectedProfile = false,
  }) async {
    if (_openingSupport) return;
    if (sender.isMinorProfile || sender.isManagedProfile ||
        (protectedProfile && !sender.isVerifiedRecruiter)) {
      AdFeedback.info(l10n.messagingMediatedTitle, l10n.messagingMediatedMessage);
      return;
    }
    if (!sender.allowMessages) {
      AdFeedback.warning(
        l10n.profileMessagingDisabledTitle,
        l10n.profileMessagingDisabledSenderMessage,
      );
      return;
    }
    _openingSupport = true;
    final route = Get.currentRoute;
    try {
      final policy = await MessagingPolicyService().fetch();
      final uid = policy.supportFor(sender.uid);
      if (uid == null) {
        throw ChatFlowException(l10n.selectUserConversationUnavailableMessage);
      }
      final users = Get.find<UserController>();
      await users.ensurePublicUsers([uid]);
      final support = users.usersCache[uid];
      if (support == null || support.uid != uid || !support.allowMessages) {
        throw ChatFlowException(l10n.selectUserConversationUnavailableMessage);
      }
      if (route != Get.currentRoute) return;
      final id = await Get.find<ChatController>().createOrGetConversation(
        currentUserId: sender.uid,
        otherUserId: uid,
        currentUserName: sender.nom,
        otherUserName: support.nom,
      );
      if (route != Get.currentRoute) return;
      final title = protectedProfile ? null : source?.normalizedTitle;
      await Get.to(() => ChatScreen(
        conversationId: id,
        otherUser: support,
        initialDraft: title == null ? '' : '${source!.displayLabel} — $title\n',
      ));
    } on ChatFlowException catch (error) {
      AdFeedback.error(l10n.profileMessagingErrorTitle, error.message);
    } catch (error, stackTrace) {
      AppLogger.warning('Support unavailable', source: 'ChatScreen.openSupport',
          error: error, stackTrace: stackTrace);
      AdFeedback.error(l10n.profileMessagingErrorTitle,
          l10n.selectUserConversationUnavailableMessage);
    } finally {
      _openingSupport = false;
    }
  }

  const ChatScreen({
    super.key,
    required this.conversationId,
    required this.otherUser,
    this.initialDraft = '',
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> with WidgetsBindingObserver {
  final ChatController chatController = Get.find<ChatController>();
  final UserController _userController = Get.find<UserController>();
  final BlockController _blockController = Get.find<BlockController>();
  final AuthSessionService _authSessionService = AuthSessionService();
  final ContactIntakeFeedbackService _feedbackService =
      ContactIntakeFeedbackService();
  final TextEditingController messageController = TextEditingController();
  final FocusNode _inputFocus = FocusNode();
  final ScrollController _listScroll = ScrollController();

  late Stream<List<Message>> _messagesStream;
  late final Stream<Conversation?> _conversationStream;

  /// How far back this screen is currently reading.
  ///
  /// The message listener is bounded (see
  /// [ChatController.defaultMessageWindow]); this grows it when the reader
  /// reaches the oldest message on screen, which in a `reverse: true` list is
  /// the *maximum* scroll extent.
  int _messageWindow = ChatController.defaultMessageWindow;
  int _loadedMessageCount = 0;
  bool _isGrowingMessageWindow = false;
  late AppUser _otherUser;
  StreamSubscription<AppUser?>? _otherUserSub;

  Timer? _heartbeatTimer;
  DateTime? _lastTouchAt;
  static const Duration _heartbeatPeriod = Duration(seconds: 12);
  static const Duration _touchThrottle = Duration(seconds: 3);
  DateTime? _lastReadSyncAt;
  bool _readSyncInFlight = false;
  static const Duration _readSyncThrottle = Duration(seconds: 2);
  bool _isSendingMessage = false;
  bool _isSubmittingFeedback = false;
  final Set<String> _pendingMessageDeletes = <String>{};

  void _policyChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    messageController.text = widget.initialDraft;
    MessagingPolicyService().policyNotifier.addListener(_policyChanged);
    WidgetsBinding.instance.addObserver(this);

    _messagesStream = chatController.getMessages(
      widget.conversationId,
      limit: _messageWindow,
    );
    _conversationStream = chatController.watchConversationById(
      widget.conversationId,
    );
    _otherUser = widget.otherUser;
    _startOtherUserListener();
    _listScroll.addListener(_maybeGrowMessageWindow);

    _inputFocus.addListener(() {
      if (_inputFocus.hasFocus) {
        _scrollToBottom(delay: const Duration(milliseconds: 120));
        _throttledTouchActiveAt();
      }
    });

    messageController.addListener(_throttledTouchActiveAt);

    _enterActiveConversation();
    _startHeartbeat();
  }

  @override
  void dispose() {
    MessagingPolicyService().policyNotifier.removeListener(_policyChanged);
    WidgetsBinding.instance.removeObserver(this);
    _stopHeartbeat();
    _leaveActiveConversation();
    _otherUserSub?.cancel();
    _inputFocus.dispose();
    _listScroll.removeListener(_maybeGrowMessageWindow);
    _listScroll.dispose();
    messageController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      _leaveActiveConversation();
      _stopHeartbeat();
    } else if (state == AppLifecycleState.resumed) {
      _enterActiveConversation();
      _startHeartbeat();
      _throttledTouchActiveAt();
    }
  }

  Future<void> _handleBackNavigation({Object? result}) async {
    await _leaveActiveConversation();
    if (mounted) Get.back(result: result);
  }

  Future<void> _handleToggleBlock(AppUser user) async {
    final l10n = AppLocalizations.of(context)!;
    final isBlockedByMe = _blockController.isBlockedByMe(user.uid);

    final confirmed = await AdDialogs.confirm(
      context: context,
      title: isBlockedByMe
          ? l10n.profileUnblockUserConfirmTitle
          : l10n.profileBlockUserConfirmTitle,
      message: isBlockedByMe
          ? l10n.profileUnblockUserConfirmMessage
          : l10n.profileBlockUserConfirmMessage,
      confirmLabel: isBlockedByMe
          ? l10n.profileUnblockUserAction
          : l10n.profileBlockUserAction,
      cancelLabel: l10n.commonCancel,
      danger: !isBlockedByMe,
    );
    if (!confirmed) {
      return;
    }

    final success = isBlockedByMe
        ? await _blockController.unblockUser(user.uid)
        : await _blockController.blockUser(user.uid);

    if (!mounted) {
      return;
    }

    if (success) {
      AdFeedback.success(
        l10n.commonActionConfirmedTitle,
        isBlockedByMe
            ? l10n.profileUnblockUserSuccessMessage
            : l10n.profileBlockUserSuccessMessage,
      );
    } else {
      AdFeedback.error(
        l10n.profileActionErrorTitle,
        l10n.profileActionImpossibleNowMessage,
      );
    }
    setState(() {});
  }

  Widget _buildBlockMenu(AppUser user) {
    final isBlockedByMe = _blockController.isBlockedByMe(user.uid);
    return PopupMenuButton<String>(
      icon: const Icon(Icons.more_vert_rounded, color: AdColors.onSurfaceMuted),
      color: AdColors.surfaceCard,
      onSelected: (_) => unawaited(_handleToggleBlock(user)),
      itemBuilder: (context) {
        final l10n = AppLocalizations.of(context)!;
        return [
          PopupMenuItem(
            value: 'toggle_block',
            child: Row(
              children: [
                Icon(
                  isBlockedByMe ? Icons.lock_open_outlined : Icons.block,
                  size: 18,
                  color: isBlockedByMe ? null : AdColors.error,
                ),
                const SizedBox(width: 10),
                Text(
                  isBlockedByMe
                      ? l10n.profileUnblockUserAction
                      : l10n.profileBlockUserAction,
                  style: isBlockedByMe
                      ? null
                      : const TextStyle(color: AdColors.error),
                ),
              ],
            ),
          ),
        ];
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final currentUser = _resolvedCurrentUser;
    if (currentUser == null && _authSessionService.currentUser != null) {
      return Scaffold(
        appBar: AdAppBar(
          title: l10n.chatLoadingTitle,
          showBottomDivider: true,
        ),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    if (currentUser == null) {
      return Scaffold(
        appBar: AdAppBar(
          title: l10n.profileActionErrorTitle,
          showBottomDivider: true,
        ),
        body: Center(
          child: AdStatePanel.error(
            title: l10n.profileInvalidSessionTitle,
            message: l10n.profileNotSignedInMessage,
          ),
        ),
      );
    }

    final otherUser = _otherUser;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Obx(() {
      final isBlockedPair = _blockController.isBlocked(otherUser.uid);
      final allowedPair = MessagingPolicyService().cached.isSupportConversation(
        currentUser.uid,
        otherUser.uid,
      );
      final canMessage =
          allowedPair && currentUser.allowMessages && otherUser.allowMessages && !isBlockedPair;
      final disabledHint = !allowedPair ? l10n.messagingMediatedMessage : isBlockedPair
          ? l10n.chatComposerBlockedHint
          : (!currentUser.allowMessages && !otherUser.allowMessages)
          ? l10n.profileMessagingDisabledBothMessage
          : currentUser.allowMessages
          ? l10n.profileMessagingDisabledRecipientMessage
          : l10n.profileMessagingDisabledSenderMessage;

      return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        await _handleBackNavigation(result: result);
      },
      child: Scaffold(
        resizeToAvoidBottomInset: true,
        appBar: AppBar(
          backgroundColor: cs.surface,
          foregroundColor: cs.onSurface,
          elevation: 0,
          scrolledUnderElevation: 0,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_ios_new_rounded),
            onPressed: () => _handleBackNavigation(),
          ),
          titleSpacing: 0,
          bottom: const PreferredSize(
            preferredSize: Size.fromHeight(1.2),
            child: AdPitchTouchline(height: 1.2, intensity: 0.78),
          ),
          title: Row(
            children: [
              const SizedBox(width: 8),
              _ChatHeaderAvatar(user: otherUser),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      otherUser.nom,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w900,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: ChatUi.onlineDot.withValues(alpha: 0.9),
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          l10n.chatSubtitle,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurface.withValues(alpha: 0.75),
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          actions: [_buildBlockMenu(otherUser)],
        ),
        body: DecoratedBox(
          // ✅ fond subtil (moderne) sans assets
          decoration: BoxDecoration(color: cs.surface),
          child: SafeArea(
            // `bottom: false` — un seul widget possède l'inset du bas, et
            // c'est le composeur, qui a son propre SafeArea et son propre
            // `minimum`. Deux SafeArea réclamaient le bas : celui-ci
            // consommait l'inset et posait sa marge *sous* la barre de
            // saisie, après quoi celui du composeur n'en voyait plus rien et
            // n'appliquait que son minimum de 8. Au total 8 dp de vide en
            // trop, clavier fermé.
            //
            // Rangement, pas correction du bug de frappe : clavier ouvert,
            // `padding.bottom` vaut déjà 0 (le framework le calcule comme
            // `viewPadding - viewInsets`), donc il n'y avait pas de double
            // comptage de la hauteur du clavier. La vraie cause est la
            // hauteur fixe de la bannière ci-dessous.
            bottom: false,
            child: Column(
              children: [
                StreamBuilder<Conversation?>(
                  stream: _conversationStream,
                  builder: (context, snapshot) {
                    return _buildGuidedContextBanner(snapshot.data);
                  },
                ),
                Expanded(
                  child: StreamBuilder<List<Message>>(
                    stream: _messagesStream,
                    builder: (context, snapshot) {
                      if (snapshot.connectionState == ConnectionState.waiting) {
                        return Padding(
                          padding: const EdgeInsets.all(16),
                          child: AdStatePanel.loading(
                            title: l10n.chatMessagesLoadingTitle,
                            message: l10n.chatMessagesLoadingMessage,
                          ),
                        );
                      }

                      // A failed stream also arrives here with no data, and
                      // without this branch it fell through to the "aucun
                      // message" state — telling the user their conversation
                      // was empty when in fact it could not be read (offline,
                      // or a rules rejection). Losing a history is not the
                      // same thing as never having had one.
                      if (snapshot.hasError) {
                        AppLogger.debug(
                          'ChatScreen messages stream error: '
                          '${snapshot.error}',
                        );
                        return Padding(
                          padding: const EdgeInsets.all(16),
                          child: AdStatePanel.error(
                            title: l10n.chatMessagesUnavailableTitle,
                            message: l10n.chatMessagesUnavailableMessage,
                          ),
                        );
                      }

                      final messages = snapshot.data ?? const <Message>[];

                      if (messages.isEmpty) {
                        return _emptyChatState(
                          otherUserName: otherUser.nom,
                          canMessage: canMessage,
                        );
                      }

                      // ✅ Marque comme lu (logique existante conservée)
                      _markMessagesAsRead(messages, currentUser.uid);
                      _loadedMessageCount = messages.length;

                      // Scroll to the newest message only when the reader is
                      // already there. This used to run on every snapshot,
                      // which meant a message arriving while someone was
                      // reading further up yanked them back down — and it
                      // would now do the same each time a page of history
                      // loaded, undoing the scroll that asked for it.
                      if (_shouldStickToNewestMessage()) {
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          _scrollToBottom();
                        });
                      }

                      return ListView.builder(
                        controller: _listScroll,
                        reverse: true,
                        physics: const BouncingScrollPhysics(),
                        padding: const EdgeInsets.fromLTRB(
                          ChatUi.pagePad,
                          10,
                          ChatUi.pagePad,
                          10,
                        ),
                        itemCount: messages.length,
                        itemBuilder: (context, index) {
                          final message = messages[index];
                          final isSentByUser =
                              message.expediteurId == currentUser.uid;

                          final showDateHeader = _shouldShowDateHeader(
                            messages,
                            index,
                          );

                          return Column(
                            children: [
                              if (showDateHeader)
                                _datePill(
                                  label: _formatDayLabel(message.dateEnvoi),
                                ),
                              _MessageBubble(
                                cs: cs,
                                isMe: isSentByUser,
                                message: message,
                                onLongPress: () {
                                  if (isSentByUser) {
                                    _confirmDeleteMessage(message);
                                  }
                                },
                              ),
                            ],
                          );
                        },
                      );
                    },
                  ),
                ),

                if (!canMessage)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: ChatUi.pagePad,
                      vertical: 6,
                    ),
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHighest.withValues(
                          alpha: 0.8,
                        ),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: cs.outline.withValues(alpha: 0.3),
                        ),
                      ),
                      child: Text(
                        disabledHint,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: cs.onSurface.withValues(alpha: 0.75),
                          fontWeight: FontWeight.w600,
                        ),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ),

                // ✅ Input bar modernisée + cohérente avec ConversationsScreen
                MessageInputBar(
                  controller: messageController,
                  focusNode: _inputFocus,
                  onSend: () => _sendMessage(currentUser.uid, otherUser.uid),
                  onUserActivity: _throttledTouchActiveAt,
                  enabled: canMessage,
                  isSending: _isSendingMessage,
                  disabledHint: disabledHint,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    });
  }

  void _startOtherUserListener() {
    _otherUserSub?.cancel();
    if (widget.otherUser.uid.isEmpty) return;
    _otherUserSub = chatController
        .watchUserById(widget.otherUser.uid)
        .listen(
          (user) {
            if (user == null || !mounted) return;
            setState(() => _otherUser = user);
          },
          onError: (error, stackTrace) {
            AppLogger.debug(
              '❌ chat otherUser listener error: $error\n$stackTrace',
            );
          },
        );
  }

  AppUser? get _resolvedCurrentUser =>
      _userController.user ?? AuthController.instance.user;

  String? get _resolvedCurrentUid =>
      _resolvedCurrentUser?.uid ?? _authSessionService.currentUser?.uid;

  // ------------------------------
  // Message window
  // ------------------------------

  /// True while the newest message should stay pinned in view.
  ///
  /// The list is `reverse: true`, so offset 0 is the bottom — the newest
  /// message. Before the first frame there is no scroll position yet, and the
  /// right answer is yes: a conversation opens on its latest message.
  bool _shouldStickToNewestMessage() {
    if (!_listScroll.hasClients) return true;
    return _listScroll.position.pixels <= 240;
  }

  /// Loads another page of history when the reader reaches the top.
  ///
  /// The list is `reverse: true`, so the oldest message on screen sits at the
  /// *maximum* scroll extent, not at zero.
  ///
  /// Only grows while the last batch came back full: a short batch means the
  /// whole conversation is already on screen, and widening the window further
  /// would re-read it for nothing.
  void _maybeGrowMessageWindow() {
    if (_isGrowingMessageWindow || !_listScroll.hasClients) return;
    if (_loadedMessageCount < _messageWindow) return;

    final position = _listScroll.position;
    if (position.pixels < position.maxScrollExtent - 240) return;

    _isGrowingMessageWindow = true;
    final nextWindow = _messageWindow + ChatController.messageWindowIncrement;
    setState(() {
      _messageWindow = nextWindow;
      _messagesStream = chatController.getMessages(
        widget.conversationId,
        limit: nextWindow,
      );
    });

    // Released a frame later so a single fling cannot queue several pages.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _isGrowingMessageWindow = false;
    });
  }

  // ------------------------------
  // Delete message
  // ------------------------------
  Future<void> _confirmDeleteMessage(Message message) async {
    if (_pendingMessageDeletes.contains(message.id)) {
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    final confirmed = await AdDialogs.confirm(
      context: context,
      title: l10n.chatDeleteMessageTitle,
      message: l10n.chatDeleteMessageConfirmMessage,
      confirmLabel: l10n.settingsDeleteAction,
      cancelLabel: l10n.commonCancel,
      danger: true,
    );
    if (!confirmed) return;

    setState(() => _pendingMessageDeletes.add(message.id));
    try {
      await chatController.deleteMessage(widget.conversationId, message.id);
      AdFeedback.success(
        l10n.chatMessageDeletedTitle,
        l10n.chatMessageDeletedMessage,
      );
    } on ChatFlowException catch (error) {
      AdFeedback.error(l10n.chatDeleteMessageFailedTitle, error.message);
    } catch (_) {
      AdFeedback.error(
        l10n.chatDeleteMessageFailedTitle,
        l10n.chatDeleteMessageFailedGenericMessage,
      );
    } finally {
      if (mounted) {
        setState(() => _pendingMessageDeletes.remove(message.id));
      }
    }
  }

  // ------------------------------
  // Active conversation (notif throttle) - logique existante conservée
  // ------------------------------
  Future<void> _enterActiveConversation() async {
    final uid = _resolvedCurrentUid;
    if (uid == null) return;
    try {
      await chatController.setActiveConversation(
        uid: uid,
        conversationId: widget.conversationId,
      );
      _lastTouchAt = DateTime.now();
    } catch (_) {}
  }

  Future<void> _leaveActiveConversation() async {
    final uid = _resolvedCurrentUid;
    if (uid == null) return;
    try {
      await chatController.setActiveConversation(
        uid: uid,
        conversationId: null,
      );
    } catch (_) {}
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(_heartbeatPeriod, (_) => _touchActiveAt());
  }

  void _stopHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
  }

  void _throttledTouchActiveAt() {
    final now = DateTime.now();
    if (_lastTouchAt == null ||
        now.difference(_lastTouchAt!) >= _touchThrottle) {
      _lastTouchAt = now;
      _touchActiveAt();
    }
  }

  Future<void> _touchActiveAt() async {
    final uid = _resolvedCurrentUid;
    if (uid == null) return;
    try {
      await chatController.touchActiveConversation(uid);
    } catch (_) {}
  }

  // ------------------------------
  // Send + scroll - logique existante conservée
  // ------------------------------
  Future<void> _sendMessage(String senderId, String recipientId) async {
    final l10n = AppLocalizations.of(context)!;
    final content = messageController.text.trim();
    if (content.isEmpty || _isSendingMessage) return;

    setState(() => _isSendingMessage = true);

    try {
      if (_blockController.isBlocked(recipientId)) {
        AdFeedback.warning(
          l10n.profileMessagingDisabledTitle,
          l10n.chatComposerBlockedHint,
        );
        return;
      }

      // Un echange deja ouvert avant l'activation du mode mediatise n'a pas
      // de droit acquis a continuer (firestore.rules, 2026-11-25) : le
      // serveur refuse desormais aussi l'envoi, pas seulement l'ouverture.
      // Sans ce controle, le refus arrivait comme un `permission-denied`
      // generique, traite par ailleurs comme une session perimee -- un
      // message qui n'a rien a voir avec la vraie raison et qui pousse
      // l'utilisateur a se reconnecter pour rien.
      final policy = await MessagingPolicyService().fetch();
      if (!policy.isSupportConversation(senderId, recipientId)) {
        AdFeedback.info(l10n.messagingMediatedTitle, l10n.messagingMediatedMessage);
        return;
      }

      final canSend = await chatController.canSendMessage(
        senderId: senderId,
        recipientId: recipientId,
      );
      if (!canSend) {
        AdFeedback.warning(
          l10n.profileMessagingDisabledTitle,
          l10n.chatSendDisabledMessage,
        );
        return;
      }

      await chatController.sendMessage(
        conversationId: widget.conversationId,
        senderId: senderId,
        recipientId: recipientId,
        content: content,
        skipPermissionCheck: true,
      );

      // The user can navigate away (e.g. the back button, see
      // _handleBackNavigation) while sendMessage is still in flight. The
      // message is already delivered at this point, so bail out quietly
      // instead of touching a possibly-disposed messageController/scroll
      // controller -- doing so used to fall into the generic catch below
      // and show a misleading "Envoi impossible" toast for a message that
      // actually sent.
      if (!mounted) {
        return;
      }

      messageController.clear();
      _scrollToBottom(delay: const Duration(milliseconds: 110));
      _throttledTouchActiveAt();
    } on ChatFlowException catch (error) {
      AdFeedback.error(l10n.chatSendFailedTitle, error.message);
    } catch (_) {
      AdFeedback.error(
        l10n.chatSendFailedTitle,
        l10n.chatSendFailedGenericMessage,
      );
    } finally {
      if (mounted) {
        setState(() => _isSendingMessage = false);
      }
    }
  }

  void _scrollToBottom({Duration delay = Duration.zero}) {
    Future.delayed(delay, () {
      if (!_listScroll.hasClients) return;
      _listScroll.animateTo(
        0.0,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    });
  }

  void _markMessagesAsRead(List<Message> messages, String currentUserId) {
    if (_readSyncInFlight) return;

    final hasUnreadForCurrentUser = messages.any(
      (m) => !m.estLu && m.destinataireId == currentUserId,
    );
    if (!hasUnreadForCurrentUser) return;

    final now = DateTime.now();
    if (_lastReadSyncAt != null &&
        now.difference(_lastReadSyncAt!) < _readSyncThrottle) {
      return;
    }

    _lastReadSyncAt = now;
    _readSyncInFlight = true;
    chatController
        .markMessagesAsRead(widget.conversationId, currentUserId)
        .whenComplete(() => _readSyncInFlight = false);
  }

  // ------------------------------
  // Formatting helpers (UI only)
  // ------------------------------
  String _dayKey(DateTime dt) => "${dt.year}-${dt.month}-${dt.day}";

  bool _shouldShowDateHeader(List<Message> messages, int index) {
    if (index < 0 || index >= messages.length) {
      return false;
    }

    final currentDay = _dayKey(messages[index].dateEnvoi);
    final nextOlderIndex = index + 1;
    if (nextOlderIndex >= messages.length) {
      return true;
    }

    return _dayKey(messages[nextOlderIndex].dateEnvoi) != currentDay;
  }

  String _formatDayLabel(DateTime dateTime) {
    final now = DateTime.now();
    final todayKey = _dayKey(now);
    final dKey = _dayKey(dateTime);

    final l10n = AppLocalizations.of(context)!;
    if (dKey == todayKey) return l10n.chatTodayLabel;

    final yesterday = now.subtract(const Duration(days: 1));
    if (_dayKey(yesterday) == dKey) return l10n.chatYesterdayLabel;

    final d = dateTime.day.toString().padLeft(2, '0');
    final m = dateTime.month.toString().padLeft(2, '0');
    final y = dateTime.year.toString();
    return "$d/$m/$y";
  }

  // ------------------------------
  // UI components
  // ------------------------------

  /// Le contexte du premier contact, replié pendant la frappe.
  ///
  /// Cette bannière vit au-dessus de l'`Expanded` qui porte la liste des
  /// messages : sa hauteur est fixe et ne se réduit jamais. Dépliée elle
  /// occupe facilement 200 dp — titre, contexte, motif, suivi d'agence,
  /// retour participant et bouton « Donner un retour » — et **toutes** les
  /// conversations de cette application en ont une, puisqu'elles passent
  /// toutes par le premier contact guidé.
  ///
  /// Clavier ouvert, il ne reste qu'environ 280 dp au corps sur un téléphone
  /// courant : la bannière et le composeur en prenaient l'essentiel,
  /// l'`Expanded` tombait à presque rien, et sur un écran plus court ou avec
  /// un clavier à bandeau de suggestions la colonne débordait — le composeur
  /// se retrouvait poussé hors du cadre et l'on ne voyait plus ce qu'on
  /// écrivait.
  ///
  /// Repliée, elle garde la même information de tête sur une ligne et rend
  /// ~150 dp à la conversation. Elle se redéploie dès que le clavier se
  /// referme : rien n'est perdu, seulement différé.
  /// La version repliee : une seule ligne, meme information de tete.
  ///
  /// Volontairement non interactive -- replier n'est pas masquer une action,
  /// et un bouton qui change de place quand le clavier s'ouvre est pire que
  /// pas de bouton. Le bouton de retour revient avec la bannière depliee.
  Widget _buildCollapsedGuidedContextBanner(Conversation conversation) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final contextLabel = ContactContext.labelForType(conversation.contextType);
    final contextTitle = conversation.contextTitle?.trim();
    final detail = contextTitle != null && contextTitle.isNotEmpty
        ? '$contextLabel - $contextTitle'
        : contextLabel;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: cs.secondaryContainer.withValues(alpha: 0.68),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: cs.secondary.withValues(alpha: 0.14)),
        ),
        child: Row(
          children: [
            Icon(
              Icons.assignment_outlined,
              size: 16,
              color: cs.onSecondaryContainer.withValues(alpha: 0.9),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '${l10n.chatGuidedContextTitle} - $detail',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSecondaryContainer.withValues(alpha: 0.9),
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGuidedContextBanner(Conversation? conversation) {
    if (conversation == null || !conversation.hasGuidedContext) {
      return const SizedBox.shrink();
    }

    if (MediaQuery.of(context).viewInsets.bottom > 0) {
      return _buildCollapsedGuidedContextBanner(conversation);
    }

    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final contextLabel = ContactContext.labelForType(conversation.contextType);
    final reasonLabel = ContactIntake.reasonLabel(
      conversation.contactReason ?? '',
    );
    final followUpStatus = ContactIntake.normalizeAgencyFollowUpStatus(
      conversation.agencyFollowUpStatus,
    );
    final followUpLabel = ContactIntake.agencyFollowUpLabel(
      conversation.agencyFollowUpStatus ?? '',
    );
    final contextTitle = conversation.contextTitle?.trim();
    final feedbackLabel = conversation.hasParticipantFeedback
        ? ContactIntakeFeedbackStatus.label(
            conversation.latestParticipantFeedbackStatus,
          )
        : null;
    final feedbackNote = conversation.latestParticipantFeedbackNote?.trim();

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: cs.secondaryContainer.withValues(alpha: 0.68),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: cs.secondary.withValues(alpha: 0.14)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.chatGuidedContextTitle,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w900,
                color: cs.onSecondaryContainer,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              contextTitle != null && contextTitle.isNotEmpty
                  ? '$contextLabel - $contextTitle'
                  : contextLabel,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: cs.onSecondaryContainer.withValues(alpha: 0.9),
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              l10n.chatGuidedContextReasonMessage(reasonLabel),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: cs.onSecondaryContainer.withValues(alpha: 0.82),
                height: 1.3,
              ),
            ),
            if (followUpStatus != AgencyFollowUpStatus.newLead) ...[
              const SizedBox(height: 4),
              Text(
                l10n.chatGuidedContextFollowUpLabel(followUpLabel),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: cs.onSecondaryContainer.withValues(alpha: 0.82),
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
            if (feedbackLabel != null) ...[
              const SizedBox(height: 8),
              _FeedbackSignalPill(
                label: l10n.chatFeedbackSignalLabel(feedbackLabel),
                note: feedbackNote,
              ),
            ],
            if (_resolveContactIntakeId(conversation) != null) ...[
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.centerLeft,
                child: AdButton(
                  onPressed: _isSubmittingFeedback
                      ? null
                      : () => _showContactFeedbackSheet(conversation),
                  kind: AdButtonKind.outline,
                  size: AdButtonSize.compact,
                  expanded: false,
                  leading: Icons.assignment_turned_in_outlined,
                  label: l10n.chatGiveFeedbackButton,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  String? _resolveContactIntakeId(Conversation conversation) {
    final linkedIntakeId = conversation.contactIntakeId?.trim();
    if (linkedIntakeId != null && linkedIntakeId.isNotEmpty) {
      return linkedIntakeId;
    }

    final conversationId = conversation.id.trim().isNotEmpty
        ? conversation.id.trim()
        : widget.conversationId.trim();
    return conversationId.isEmpty ? null : conversationId;
  }

  Future<void> _showContactFeedbackSheet(Conversation conversation) async {
    final contactIntakeId = _resolveContactIntakeId(conversation);
    if (contactIntakeId == null || contactIntakeId.isEmpty) {
      return;
    }

    final draft = await showModalBottomSheet<_ContactFeedbackDraft>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _ContactFeedbackSheet(
        initialStatus: conversation.latestParticipantFeedbackStatus,
        initialNote: conversation.latestParticipantFeedbackNote,
      ),
    );
    if (draft == null) {
      return;
    }
    if (!mounted) {
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    setState(() => _isSubmittingFeedback = true);
    try {
      final result = await _feedbackService.submitFeedback(
        contactIntakeId: contactIntakeId,
        conversationId: widget.conversationId,
        status: draft.status,
        note: draft.note,
      );

      if (result.success) {
        AdFeedback.success(
          l10n.chatFeedbackRecordedTitle,
          l10n.chatFeedbackRecordedMessage,
        );
      } else {
        AdFeedback.error(l10n.chatFeedbackFailedTitle, result.message);
      }
    } catch (_) {
      AdFeedback.error(
        l10n.chatFeedbackFailedTitle,
        l10n.chatFeedbackFailedGenericMessage,
      );
    } finally {
      if (mounted) {
        setState(() => _isSubmittingFeedback = false);
      }
    }
  }

  Widget _datePill({required String label}) {
    final cs = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.only(top: 10, bottom: 8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: cs.outline.withValues(alpha: 0.4)),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: cs.onSurface.withValues(alpha: 0.7),
          ),
        ),
      ),
    );
  }

  Widget _emptyChatState({
    required String otherUserName,
    required bool canMessage,
  }) {
    final l10n = AppLocalizations.of(context)!;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: AdStatePanel(
          icon: Icons.chat_bubble_outline,
          title: l10n.conversationsNoMessage,
          message: canMessage
              ? l10n.chatEmptyStateMessage(otherUserName)
              : l10n.chatEmptyStateDisabledMessage,
        ),
      ),
    );
  }
}
