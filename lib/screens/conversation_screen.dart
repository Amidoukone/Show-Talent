import 'package:adfoot/widgets/ad_avatar.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:intl/intl.dart';

import '../controller/auth_controller.dart';
import '../controller/chat_controller.dart';
import '../controller/user_controller.dart';
import '../l10n/generated/app_localizations.dart';
import '../models/user.dart';
import '../services/auth/auth_session_service.dart';
import '../services/messaging_policy_service.dart';
import '../theme/ad_colors.dart';
import '../theme/ad_tokens.dart';
import '../widgets/ad_app_bar.dart';
import '../widgets/ad_button.dart';
import '../widgets/ad_dialogs.dart';
import '../widgets/ad_feedback.dart';
import '../widgets/ad_state_panel.dart';
import 'chat_screen.dart';
import 'select_user_screen.dart';

class ConversationsScreen extends StatefulWidget {
  const ConversationsScreen({super.key});

  @override
  State<ConversationsScreen> createState() => _ConversationsScreenState();
}

class _ConversationsScreenState extends State<ConversationsScreen> {
  // ✅ Réutilise le ChatController existant, sinon l’instancie (comme ta structure)
  final ChatController chatController = Get.find<ChatController>();

  // ✅ Réutilise AuthController existant
  final AuthController authController = Get.find<AuthController>();

  // ✅ On s’appuie sur UserController.userList pour éviter FutureBuilder par item
  final UserController userController = Get.find<UserController>();
  final AuthSessionService _authSessionService = AuthSessionService();
  bool _isOpeningConversation = false;
  final Set<String> _deletingConversationIds = <String>{};
  final Set<String> _requestedUserIds = <String>{};
  final Set<String> _resolvedUserIds = <String>{};

  void _policyChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    MessagingPolicyService().policyNotifier.addListener(_policyChanged);
    // ✅ Synchronisation douce au montage (anti timing issues)
    WidgetsBinding.instance.addPostFrameCallback((_) {
      chatController.refreshConversations();
    });
  }

  Future<void> _newConversation(AppUser user) async {
    if (user.isMinorProfile || _isOpeningConversation) return;
    setState(() => _isOpeningConversation = true);
    final l10n = AppLocalizations.of(context)!;
    try {
      // The cached policy is good enough here: it's kept fresh on app start
      // and the FAB label above already renders off it with no fetch at all.
      // Forcing a fresh server read on every tap added a full round trip to
      // a path users described as slow to open.
      final policy = await MessagingPolicyService().fetch();
      if (!mounted) return;
      if (!policy.mediatedOnly || policy.isSupport(user.uid)) {
        await Get.to(() => const SelectUserScreen());
        return;
      }
      final uid = policy.supportUid;
      // Support's identity rarely changes, so the directory cache (already
      // warm after any earlier visit to this screen, see usersById below)
      // answers most taps with no network call at all.
      if (uid != null) {
        await userController.ensurePublicUsers([uid]);
      }
      final support = uid == null ? null : userController.usersCache[uid];
      if (!mounted) return;
      if (support == null) {
        AdFeedback.warning(l10n.profileMessagingErrorTitle, l10n.selectUserConversationUnavailableMessage);
        return;
      }
      final id = await chatController.createOrGetConversation(
        currentUserId: user.uid,
        otherUserId: support.uid,
        currentUserName: user.nom,
        otherUserName: support.nom,
      );
      if (mounted) await Get.to(() => ChatScreen(conversationId: id, otherUser: support));
    } catch (_) {
      if (mounted) AdFeedback.error(l10n.profileMessagingErrorTitle, l10n.selectUserConversationUnavailableMessage);
    } finally {
      if (mounted) setState(() => _isOpeningConversation = false);
    }
  }

  @override
  void dispose() {
    MessagingPolicyService().policyNotifier.removeListener(_policyChanged);
    super.dispose();
  }

  Future<void> _handleRefresh() async {
    setState(() {
      _requestedUserIds.clear();
      _resolvedUserIds.clear();
    });
    chatController.refreshConversations();
    await Future<void>.delayed(const Duration(milliseconds: 180));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Scaffold(
      appBar: AdAppBar(
        title: l10n.conversationsTitle,
        subtitle: l10n.conversationsSubtitle,
        centerTitle: false,
        showBottomDivider: true,
        actions: [
          // ✅ Refresh manuel (optionnel, non destructif)
          IconButton(
            tooltip: l10n.conversationsRefreshTooltip,
            onPressed: _handleRefresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      floatingActionButton: Obx(() {
        final currentUser = userController.user ?? authController.user;
        if (currentUser == null || currentUser.isMinorProfile) {
          return const SizedBox.shrink();
        }
        return FloatingActionButton.extended(
          onPressed: () => _newConversation(currentUser),
          backgroundColor: cs.primary,
          foregroundColor: cs.onPrimary,
          icon: const Icon(Icons.chat_bubble_outline),
          label: Text(
            MessagingPolicyService().cached.mediatedOnly &&
                !MessagingPolicyService().cached.isSupport(currentUser.uid)
                ? 'Adfoot Support' : l10n.conversationsNewButton,
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          elevation: 0,
        );
      }),
      body: DecoratedBox(
        decoration: BoxDecoration(color: cs.surface),
        child: SafeArea(
          child: Obx(() {
            final currentUser = userController.user ?? authController.user;
            final currentUserId =
                currentUser?.uid ?? _authSessionService.currentUser?.uid;
            if (currentUserId == null) {
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: AdStatePanel.error(
                    title: l10n.profileInvalidSessionTitle,
                    message: l10n.profileNotSignedInMessage,
                  ),
                ),
              );
            }

            if (currentUser == null) {
              return const Center(child: CircularProgressIndicator());
            }

            final conversations = chatController.conversations;

            if (conversations.isEmpty) {
              return Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 760),
                  child: RefreshIndicator.adaptive(
                    onRefresh: _handleRefresh,
                    color: cs.primary,
                    child: ListView(
                      physics: const AlwaysScrollableScrollPhysics(
                        parent: BouncingScrollPhysics(),
                      ),
                      padding: const EdgeInsets.fromLTRB(16, 22, 16, 80),
                      children: [
                        _EmptyState(
                          onNewChat: currentUser.isMinorProfile ? null : () => _newConversation(currentUser),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }

            // ✅ Tri local
            final sorted = List.of(conversations)
              ..sort(
                (a, b) => (b.lastMessageDate ?? DateTime(0)).compareTo(
                  a.lastMessageDate ?? DateTime(0),
                ),
              );

            // ✅ Map uid -> AppUser pour accès O(1)
            final Map<String, AppUser> usersById = {
              for (final u in userController.userList) u.uid: u,
              for (final u in userController.usersCache.values) u.uid: u,
            };
            final missingUserIds = conversations
                .expand((conversation) => conversation.utilisateurIds)
                .where(
                  (uid) => uid != currentUserId && !usersById.containsKey(uid),
                )
                .where(_requestedUserIds.add)
                .toSet();
            if (missingUserIds.isNotEmpty) {
              WidgetsBinding.instance.addPostFrameCallback((_) async {
                final ok = await userController.ensurePublicUsers(
                  missingUserIds,
                );
                if (!mounted) return;
                setState(() {
                  if (ok) {
                    _resolvedUserIds.addAll(missingUserIds);
                  } else {
                    _requestedUserIds.removeAll(missingUserIds);
                  }
                });
              });
            }

            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 760),
                child: RefreshIndicator.adaptive(
                  onRefresh: _handleRefresh,
                  color: cs.primary,
                  edgeOffset: 6,
                  child: ListView.separated(
                    physics: const BouncingScrollPhysics(),
                    padding: const EdgeInsets.fromLTRB(14, 14, 14, 86),
                    itemCount:
                        sorted.length +
                        (chatController.hasMoreConversations ? 1 : 0),
                    separatorBuilder: (_, _) => const SizedBox(height: 12),
                    itemBuilder: (context, index) {
                      if (index == sorted.length) {
                        return Padding(
                          padding: const EdgeInsets.all(12),
                          child: AdButton(
                            label: l10n.conversationsLoadMore,
                            kind: AdButtonKind.outline,
                            onPressed: chatController.loadMoreConversations,
                          ),
                        );
                      }
                      final conversation = sorted[index];

                      final otherUserId = conversation.utilisateurIds
                          .firstWhere(
                            (id) => id != currentUserId,
                            orElse: () => '',
                          );

                      if (otherUserId.isEmpty) {
                        return _InfoCard(
                          title: l10n.conversationsUnknownUserTitle,
                          subtitle: l10n.conversationsUnknownUserMessage,
                          icon: Icons.help_outline,
                        );
                      }

                      final otherUser = usersById[otherUserId] ??
                          (MessagingPolicyService().cached.isSupport(currentUserId) &&
                              _resolvedUserIds.contains(otherUserId)
                            ? AppUser.fromMap({
                                'uid': otherUserId,
                                // The sender's public_profiles projection does
                                // not exist until they submit a profile for
                                // review, which most people writing to
                                // support for the first time have not done.
                                // The conversation document carries its own
                                // name snapshot precisely for this case; only
                                // fall back to a generic label if that is
                                // also missing (a conversation created before
                                // this snapshot existed).
                                'nom': conversation.participantNames[otherUserId] ??
                                    l10n.conversationsDefaultUserName,
                              })
                            : null);

                      // ✅ Placeholder stable tant que l'hydratation est en cours ;
                      // une fois résolu sans profil public (compte supprimé ou
                      // restreint), afficher la carte inactive avec suppression.
                      if (otherUser == null) {
                        if (!_resolvedUserIds.contains(otherUserId)) {
                          return const _SkeletonConversationTile();
                        }
                        return GestureDetector(
                          onLongPress: () => _confirmDelete(conversation.id),
                          child: _InfoCard(
                            title: l10n.conversationsInactiveUserTitle,
                            subtitle: l10n.conversationsInactiveUserMessage,
                            icon: Icons.lock_outline,
                          ),
                        );
                      }

                      // ✅ On conserve la logique de filtrage, tout en laissant
                      // accessibles les comptes support nommés dans config/messaging.
                      if (!otherUser.canAppearInMessagingDirectory &&
                          !MessagingPolicyService().cached.isSupport(
                            otherUser.uid,
                          )) {
                        return GestureDetector(
                          onLongPress: () => _confirmDelete(conversation.id),
                          child: _InfoCard(
                            title: l10n.conversationsInactiveUserTitle,
                            subtitle: l10n.conversationsInactiveUserMessage,
                            icon: Icons.lock_outline,
                          ),
                        );
                      }

                      final unreadCount = conversation.unreadMessagesCount;
                      final isUnread = unreadCount > 0;

                      return _ConversationCard(
                        colorScheme: cs,
                        user: otherUser,
                        lastMessage:
                            (conversation.lastMessage != null &&
                                conversation.lastMessage!.trim().isNotEmpty)
                            ? conversation.lastMessage!
                            : l10n.conversationsNoMessage,
                        dateLabel: _formatDateOrTime(
                          conversation.lastMessageDate,
                        ),
                        isUnread: isUnread,
                        unreadCount: unreadCount,
                        onTap: () async {
                          if (_isOpeningConversation) {
                            return;
                          }

                          setState(() => _isOpeningConversation = true);
                          try {
                            if (unreadCount > 0) {
                              await chatController.markMessagesAsRead(
                                conversation.id,
                                currentUserId,
                              );
                            }

                            await Get.to(
                              () => ChatScreen(
                                conversationId: conversation.id,
                                otherUser: otherUser,
                              ),
                            );
                          } finally {
                            if (mounted) {
                              setState(() => _isOpeningConversation = false);
                            }
                          }
                        },
                        onLongPress: () => _confirmDelete(conversation.id),
                        // ✅ Swipe to delete (moderne) sans supprimer le long-press
                        onSwipeDelete: () => _confirmDelete(conversation.id),
                      );
                    },
                  ),
                ),
              ),
            );
          }),
        ),
      ),
    );
  }

  Future<void> _confirmDelete(String conversationId) async {
    if (_deletingConversationIds.contains(conversationId)) {
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    final confirmed = await AdDialogs.confirm(
      context: context,
      title: l10n.conversationsDeleteTitle,
      message: l10n.conversationsDeleteConfirmMessage,
      confirmLabel: l10n.settingsDeleteAction,
      cancelLabel: l10n.commonCancel,
      danger: true,
    );
    if (!confirmed || !mounted) return;

    setState(() => _deletingConversationIds.add(conversationId));
    try {
      await chatController.deleteConversation(conversationId);
      AdFeedback.success(
        l10n.conversationsDeletedTitle,
        l10n.conversationsDeletedMessage,
      );
    } catch (e) {
      AdFeedback.error(
        l10n.profileActionErrorTitle,
        l10n.conversationsDeleteFailedMessage(e.toString()),
      );
    } finally {
      if (mounted) {
        setState(() => _deletingConversationIds.remove(conversationId));
      }
    }
  }

  String _formatDateOrTime(DateTime? dateTime) {
    if (dateTime == null) {
      // No message has been sent yet -- the conversation document exists
      // but genuinely has no date to report. "Inconnue" read as broken, not
      // as "not sent yet"; showing nothing here reads as "not sent yet",
      // and the moment it is, this becomes a real time (lastMessageDate is
      // set in the same write as the first message).
      return '';
    }

    final now = DateTime.now();
    final isToday =
        now.day == dateTime.day &&
        now.month == dateTime.month &&
        now.year == dateTime.year;

    return isToday
        ? DateFormat('HH:mm').format(dateTime)
        : DateFormat('dd/MM/yyyy').format(dateTime);
  }
}

/// ------------------------------
/// Widgets UI (modernes & safe)
/// ------------------------------

class _ConversationCard extends StatelessWidget {
  final ColorScheme colorScheme;
  final AppUser user;
  final String lastMessage;
  final String dateLabel;
  final bool isUnread;
  final int unreadCount;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback onSwipeDelete;

  const _ConversationCard({
    required this.colorScheme,
    required this.user,
    required this.lastMessage,
    required this.dateLabel,
    required this.isUnread,
    required this.unreadCount,
    required this.onTap,
    required this.onLongPress,
    required this.onSwipeDelete,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    final titleStyle = theme.textTheme.titleMedium?.copyWith(
      fontWeight: isUnread ? FontWeight.w900 : FontWeight.w700,
      letterSpacing: 0,
    );

    final subtitleStyle = theme.textTheme.bodyMedium?.copyWith(
      color: theme.colorScheme.onSurface.withValues(
        alpha: isUnread ? 0.92 : 0.68,
      ),
      fontWeight: isUnread ? FontWeight.w700 : FontWeight.w500,
      letterSpacing: 0,
    );

    final dateStyle = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
      fontWeight: FontWeight.w700,
    );

    final avatarBg = theme.colorScheme.surfaceContainerHighest.withValues(
      alpha: 0.9,
    );

    final card = AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeInOut,
      decoration: BoxDecoration(
        color: AdColors.surfaceCard,
        borderRadius: BorderRadius.circular(AdRadius.lg),
        border: Border.all(
          color: isUnread
              ? theme.colorScheme.primary.withValues(alpha: 0.55)
              : AdColors.cardHairline,
          width: isUnread ? 1.2 : 1.0,
        ),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(AdRadius.lg),
        child: InkWell(
          borderRadius: BorderRadius.circular(AdRadius.lg),
          onTap: onTap,
          onLongPress: onLongPress,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                _Avatar(
                  name: user.nom,
                  photoUrl: user.photoProfil,
                  background: avatarBg,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Ligne 1 : Nom + Date
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              user.nom.isNotEmpty
                                  ? user.nom
                                  : AppLocalizations.of(
                                      context,
                                    )!.conversationsDefaultUserName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: titleStyle,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(dateLabel, style: dateStyle),
                        ],
                      ),
                      const SizedBox(height: 6),
                      // Ligne 2 : Dernier message + badge
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              lastMessage,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: subtitleStyle,
                            ),
                          ),
                          const SizedBox(width: 10),
                          if (unreadCount > 0) _UnreadBadge(count: unreadCount),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    // ✅ Swipe-to-delete moderne (sans supprimer long-press)
    return Dismissible(
      key: ValueKey("conv_${user.uid}"),
      direction: DismissDirection.endToStart,
      confirmDismiss: (_) async {
        onSwipeDelete();
        return false; // on garde confirmation via dialog
      },
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 18),
        decoration: BoxDecoration(
          color: theme.colorScheme.error.withValues(alpha: 0.85),
          borderRadius: BorderRadius.circular(AdRadius.lg),
        ),
        child: const Icon(Icons.delete_outline, color: Colors.white),
      ),
      child: card,
    );
  }
}

class _Avatar extends StatelessWidget {
  final String name;
  final String photoUrl;
  final Color background;

  const _Avatar({
    required this.name,
    required this.photoUrl,
    required this.background,
  });

  @override
  Widget build(BuildContext context) {
    final initial = (name.trim().isNotEmpty)
        ? name.trim().substring(0, 1).toUpperCase()
        : "?";

    return Stack(
      children: [
        AdAvatar(
          radius: 26,
          backgroundColor: background,
          photoUrl: photoUrl,
          fallback: Text(
            initial,
            style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 18),
          ),
        ),
        Positioned(
          bottom: 2,
          right: 2,
          child: Container(
            width: 11,
            height: 11,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Theme.of(context).colorScheme.primary,
              border: Border.all(
                color: Theme.of(context).colorScheme.surface,
                width: 1.5,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _UnreadBadge extends StatelessWidget {
  final int count;

  const _UnreadBadge({required this.count});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shown = count > 99 ? "99+" : "$count";

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: theme.colorScheme.primary,
        borderRadius: BorderRadius.circular(AdRadius.pill),
      ),
      child: Text(
        shown,
        style: const TextStyle(
          color: AdColors.brandOn,
          fontSize: 11,
          fontWeight: FontWeight.w900,
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  final VoidCallback? onNewChat;

  const _EmptyState({required this.onNewChat});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: AdStatePanel.empty(
          title: l10n.conversationsEmptyTitle,
          message: l10n.conversationsEmptyMessage,
          action: FilledButton.icon(
            onPressed: onNewChat,
            icon: const Icon(Icons.chat_bubble_outline),
            label: Text(l10n.conversationsNewChatButton),
          ),
        ),
      ),
    );
  }
}

class _InfoCard extends StatelessWidget {
  final String title;
  final String subtitle;
  final IconData icon;

  const _InfoCard({
    required this.title,
    required this.subtitle,
    required this.icon,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Material(
      color: AdColors.surfaceCard,
      borderRadius: BorderRadius.circular(AdRadius.lg),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AdRadius.lg),
          border: Border.all(color: AdColors.cardHairline),
        ),
        child: Row(
          children: [
            CircleAvatar(
              radius: 22,
              backgroundColor: theme.colorScheme.surfaceContainerHighest,
              child: Icon(
                icon,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SkeletonConversationTile extends StatelessWidget {
  const _SkeletonConversationTile();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    Widget bar(double w, double h) => Container(
      width: w,
      height: h,
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(10),
      ),
    );

    return Material(
      color: AdColors.surfaceCard,
      borderRadius: BorderRadius.circular(AdRadius.lg),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AdRadius.lg),
          border: Border.all(color: AdColors.cardHairline),
        ),
        child: Row(
          children: [
            CircleAvatar(
              radius: 26,
              backgroundColor: theme.colorScheme.surfaceContainerHighest,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  bar(140, 14),
                  const SizedBox(height: 8),
                  bar(double.infinity, 12),
                ],
              ),
            ),
            const SizedBox(width: 10),
            bar(36, 18),
          ],
        ),
      ),
    );
  }
}
