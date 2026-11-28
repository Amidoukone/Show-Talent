import 'dart:async';

import 'package:adfoot/widgets/ad_avatar.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';

import 'package:adfoot/controller/auth_controller.dart';
import 'package:adfoot/controller/block_controller.dart';
import 'package:adfoot/controller/chat_controller.dart';
import 'package:adfoot/controller/user_controller.dart';
import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/contact_intake.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/auth/auth_session_service.dart';
import 'package:adfoot/services/messaging_policy_service.dart';
import 'package:adfoot/services/users/user_repository.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/theme/ad_tokens.dart';
import 'package:adfoot/widgets/ad_agency_badge.dart';
import 'package:adfoot/widgets/ad_app_bar.dart';
import 'package:adfoot/widgets/ad_button.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:adfoot/widgets/ad_surface_card.dart';
import 'package:adfoot/widgets/ad_state_panel.dart';
import 'package:adfoot/widgets/contact_intake_sheet.dart';

import 'chat_screen.dart';

class SelectUserScreen extends StatefulWidget {
  const SelectUserScreen({super.key});

  @override
  State<SelectUserScreen> createState() => _SelectUserScreenState();
}

class _SelectUserScreenState extends State<SelectUserScreen> {
  final UserController userController = Get.find<UserController>();
  final ChatController chatController = Get.find<ChatController>();
  final AuthController authController = Get.find<AuthController>();
  final BlockController blockController = Get.find<BlockController>();
  final AuthSessionService _authSessionService = AuthSessionService();

  final TextEditingController searchController = TextEditingController();
  final RxString searchTerm = ''.obs;
  List<AppUser> _directoryUsers = const <AppUser>[];
  PublicUserCursor? _directoryCursor;
  bool _directoryLoading = true;
  bool _directoryLoadingMore = false;
  bool _directoryHasMore = false;
  bool _directoryFailed = false;
  int _directoryRequestVersion = 0;
  Timer? _searchDebounce;
  String? _busyConversationUserId;

  void _messagingPolicyChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    MessagingPolicyService().policyNotifier.addListener(_messagingPolicyChanged);
    unawaited(MessagingPolicyService().fetch());
    _loadDirectory(reset: true);
  }

  Future<void> _loadDirectory({required bool reset}) async {
    if (!reset && _directoryLoadingMore) return;
    if (!reset && !_directoryHasMore) return;
    final version = ++_directoryRequestVersion;
    setState(() {
      _directoryFailed = false;
      if (reset) {
        _directoryLoading = true;
      } else {
        _directoryLoadingMore = true;
      }
    });
    try {
      final page = await userController.fetchPublicDirectoryPage(
        search: searchTerm.value,
        cursor: reset ? null : _directoryCursor,
      );
      if (!mounted || version != _directoryRequestVersion) return;
      final known = reset
          ? <String>{}
          : _directoryUsers.map((user) => user.uid).toSet();
      setState(() {
        _directoryUsers = <AppUser>[
          if (!reset) ..._directoryUsers,
          ...page.users.where((user) => known.add(user.uid)),
        ];
        _directoryCursor = page.cursor;
        _directoryHasMore = page.hasMore;
      });
    } catch (_) {
      if (mounted && version == _directoryRequestVersion) {
        setState(() => _directoryFailed = true);
      }
    } finally {
      if (mounted && version == _directoryRequestVersion) {
        setState(() {
          _directoryLoading = false;
          _directoryLoadingMore = false;
        });
      }
    }
  }

  AppUser? _resolvedCurrentUser() {
    return userController.user ?? authController.user;
  }

  @override
  void dispose() {
    MessagingPolicyService().policyNotifier.removeListener(_messagingPolicyChanged);
    _directoryRequestVersion++;
    _searchDebounce?.cancel();
    searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Scaffold(
      appBar: AdAppBar(
        title: l10n.selectUserTitle,
        subtitle: l10n.selectUserSubtitle,
        showBottomDivider: true,
      ),
      body: Obx(() {
        final currentUser = _resolvedCurrentUser();
        final currentUid =
            currentUser?.uid ?? _authSessionService.currentUser?.uid;

        if (currentUid == null) {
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

        final messagingPolicy = MessagingPolicyService().cached;
        final users = _directoryUsers.where((user) {
          return user.uid != currentUid &&
              messagingPolicy.canOpenConversationWith(user.uid, senderUid: currentUid) &&
              (user.canAppearInMessagingDirectory ||
                  messagingPolicy.isSupport(user.uid)) &&
              !blockController.isBlocked(user.uid);
        }).toList();

        final filteredUsers = users.toList();

        return Column(
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
              decoration: const BoxDecoration(
                color: AdColors.surfaceAlt,
                border: Border(bottom: BorderSide(color: AdColors.divider)),
              ),
              child: TextField(
                controller: searchController,
                onChanged: (value) {
                  searchTerm.value = value.trim().toLowerCase();
                  _searchDebounce?.cancel();
                  _searchDebounce = Timer(
                    const Duration(milliseconds: 350),
                    () => _loadDirectory(reset: true),
                  );
                },
                decoration: InputDecoration(
                  hintText: l10n.selectUserSearchHint,
                  isDense: true,
                  prefixIcon: Icon(
                    Icons.search_rounded,
                    color: cs.onSurface.withValues(alpha: 0.65),
                  ),
                  suffixIcon: searchTerm.value.isEmpty
                      ? null
                      : IconButton(
                          tooltip: l10n.commonClear,
                          icon: const Icon(Icons.close_rounded),
                          onPressed: () {
                            searchController.clear();
                            searchTerm.value = '';
                            _loadDirectory(reset: true);
                          },
                        ),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Expanded(
              child: Builder(
                builder: (context) {
                  if (_directoryLoading) {
                    return const Center(child: CircularProgressIndicator());
                  }

                  if (_directoryFailed) {
                    return AdStatePanel.error(
                      title: l10n.followListErrorTitle,
                      message: l10n.followListErrorMessage,
                      action: AdButton(
                        label: l10n.commonRetry,
                        onPressed: () => _loadDirectory(
                          reset: _directoryUsers.isEmpty,
                        ),
                      ),
                    );
                  }

                  if (users.isEmpty && searchTerm.value.isEmpty && !_directoryHasMore) {
                    return AdStatePanel.empty(
                      title: l10n.selectUserEmptyTitle,
                      message: l10n.selectUserEmptyMessage,
                    );
                  }

                  if (filteredUsers.isEmpty && !_directoryHasMore) {
                    return AdStatePanel.empty(
                      title: l10n.selectUserNoResultsTitle,
                      message: l10n.selectUserNoResultsMessage,
                    );
                  }

                  return ListView.separated(
                    padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
                    itemCount:
                        filteredUsers.length + (_directoryHasMore ? 1 : 0),
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, index) {
                      if (index == filteredUsers.length) {
                        return AdButton(
                          label: l10n.followListLoadMore,
                          loading: _directoryLoadingMore,
                          onPressed: _directoryLoadingMore
                              ? null
                              : () => _loadDirectory(reset: false),
                          kind: AdButtonKind.outline,
                        );
                      }
                      final AppUser user = filteredUsers[index];

                      return _UserCard(
                        user: user,
                        isLoading: _busyConversationUserId == user.uid,
                        onTap: () async {
                          if (_busyConversationUserId != null) {
                            return;
                          }

                          setState(() => _busyConversationUserId = user.uid);
                          try {
                            final resolvedCurrentUser = _resolvedCurrentUser();
                            if (resolvedCurrentUser == null) {
                              AdFeedback.error(
                                l10n.profileMessagingErrorTitle,
                                l10n.profileNotSignedInMessage,
                              );
                              return;
                            }

                            if (!resolvedCurrentUser.allowMessages ||
                                !user.allowMessages) {
                              AdFeedback.warning(
                                l10n.profileMessagingDisabledTitle,
                                !resolvedCurrentUser.allowMessages
                                    ? l10n.profileMessagingDisabledSenderMessage
                                    : l10n.profileMessagingDisabledRecipientMessage,
                              );
                              return;
                            }

                            final existingConversationId = await chatController
                                .findExistingConversationId(
                                  currentUserId: resolvedCurrentUser.uid,
                                  otherUserId: user.uid,
                                );

                            if (existingConversationId != null &&
                                existingConversationId.isNotEmpty) {
                              if (!mounted) {
                                return;
                              }
                              await Get.to(
                                () => ChatScreen(
                                  conversationId: existingConversationId,
                                  otherUser: user,
                                ),
                              );
                              return;
                            }

                            final policy = await MessagingPolicyService().fetch();
                            if (!policy.canOpenConversationWith(
                              user.uid,
                              senderUid: resolvedCurrentUser.uid,
                            )) {
                              AdFeedback.info(
                                l10n.messagingMediatedTitle,
                                l10n.messagingMediatedMessage,
                              );
                              return;
                            }

                            final draft =
                                await Get.bottomSheet<GuidedContactDraft>(
                                  ContactIntakeSheet(
                                    currentUser: resolvedCurrentUser,
                                    otherUser: user,
                                    context: ContactContext.discovery(
                                      title: l10n.selectUserContactContextTitle,
                                    ),
                                  ),
                                  isScrollControlled: true,
                                  backgroundColor: Colors.transparent,
                                );

                            if (draft == null) {
                              return;
                            }

                            final result = await chatController
                                .startGuidedConversation(
                                  currentUser: resolvedCurrentUser,
                                  otherUser: user,
                                  context: draft.context,
                                  contactReason: draft.reasonCode,
                                  introMessage: draft.introMessage,
                                );

                            if (result.createdIntake) {
                              AdFeedback.info(
                                l10n.profileContactRecordedTitle,
                                l10n.profileContactRecordedMessage,
                              );
                            }

                            if (user.isMinorProfile) return;

                            final conversationId = result.conversationId.trim();
                            if (conversationId.isEmpty) {
                              AdFeedback.error(
                                l10n.profileMessagingErrorTitle,
                                l10n.selectUserConversationUnavailableMessage,
                              );
                              return;
                            }

                            if (!mounted) {
                              return;
                            }
                            await Get.to(
                              () => ChatScreen(
                                conversationId: conversationId,
                                otherUser: user,
                              ),
                            );
                          } on ChatFlowException catch (error) {
                            AdFeedback.error(
                              l10n.profileMessagingErrorTitle,
                              error.message,
                            );
                          } catch (_) {
                            AdFeedback.error(
                              l10n.profileMessagingErrorTitle,
                              l10n.selectUserStartConversationFailedMessage,
                            );
                          } finally {
                            if (mounted) {
                              setState(() => _busyConversationUserId = null);
                            }
                          }
                        },
                      );
                    },
                  );
                },
              ),
            ),
          ],
        );
      }),
    );
  }
}

class _UserCard extends StatelessWidget {
  const _UserCard({
    required this.user,
    required this.onTap,
    this.isLoading = false,
  });

  final AppUser user;
  final VoidCallback? onTap;
  final bool isLoading;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final initial = user.nom.trim().isNotEmpty
        ? user.nom.trim()[0].toUpperCase()
        : '?';

    return AdSurfaceCard(
      padding: EdgeInsets.zero,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(AdRadius.lg),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(AdRadius.lg),
          child: Padding(
            padding: const EdgeInsets.all(AdSpacing.md),
            child: Row(
              children: [
                AdAvatar(
                  radius: 26,
                  backgroundColor: cs.surfaceContainerHighest,
                  photoUrl: user.photoProfil,
                  fallback: Text(
                    initial,
                    style: const TextStyle(
                      fontWeight: FontWeight.w900,
                      fontSize: 18,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              user.nom,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                          // Le badge suit le nom plutot que de le remplacer :
                          // Flexible sur le nom, badge a taille fixe, donc un
                          // nom long s'ellipse et le badge reste lisible.
                          if (showsAgencyBadge(user)) ...[
                            const SizedBox(width: 6),
                            const AdAgencyBadge(),
                          ],
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        user.role.isNotEmpty
                            ? user.role
                            : AppLocalizations.of(
                                context,
                              )!.selectUserNoRoleLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurface.withValues(alpha: 0.65),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  isLoading ? Icons.hourglass_top : Icons.chevron_right,
                  color: isLoading
                      ? cs.primary
                      : cs.onSurface.withValues(alpha: 0.5),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
