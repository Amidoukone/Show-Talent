import 'package:adfoot/widgets/ad_avatar.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:adfoot/controller/follow_controller.dart';
import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/controller/user_controller.dart';
import 'package:adfoot/screens/profile_screen.dart';
import 'package:adfoot/services/auth/auth_session_service.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/theme/ad_tokens.dart';
import 'package:adfoot/widgets/ad_app_bar.dart';
import 'package:adfoot/widgets/ad_button.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:adfoot/widgets/ad_surface_card.dart';
import 'package:adfoot/widgets/ad_state_panel.dart';

class FollowListScreen extends StatefulWidget {
  final String uid;
  final String listType; // 'followers' ou 'followings'

  const FollowListScreen({
    super.key,
    required this.uid,
    required this.listType,
  });

  @override
  State<FollowListScreen> createState() => _FollowListScreenState();
}

class _FollowListScreenState extends State<FollowListScreen> {
  final FollowController _followController = Get.find<FollowController>();

  List<FollowUserItem> _items = const <FollowUserItem>[];
  bool _isLoading = true;
  bool _isLoadingMore = false;
  bool _hasLoadError = false;
  bool _hasMore = false;
  String? _nextCursor;

  @override
  void initState() {
    super.initState();
    _reloadFollowList();
  }

  Future<void> _reloadFollowList() async {
    if (mounted) {
      setState(() {
        _isLoading = true;
        _hasLoadError = false;
      });
    }

    try {
      final page = await _followController.fetchFollowList(
        widget.uid,
        widget.listType,
      );
      final items = page.items.map(FollowUserItem.fromMap).toList();

      if (!mounted) {
        return;
      }

      setState(() {
        _items = items;
        _nextCursor = page.nextCursor;
        _hasMore = page.hasMore;
        _isLoading = false;
        _hasLoadError = false;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }

      setState(() {
        _items = const <FollowUserItem>[];
        _isLoading = false;
        _hasLoadError = true;
      });
    }
  }

  Future<void> _loadMore() async {
    if (_isLoadingMore || !_hasMore || _nextCursor == null) return;
    setState(() => _isLoadingMore = true);
    try {
      final page = await _followController.fetchFollowList(
        widget.uid,
        widget.listType,
        cursor: _nextCursor,
      );
      if (!mounted) return;
      final knownIds = _items.map((item) => item.uid).toSet();
      setState(() {
        _items = <FollowUserItem>[
          ..._items,
          ...page.items
              .map(FollowUserItem.fromMap)
              .where((item) => knownIds.add(item.uid)),
        ];
        _nextCursor = page.nextCursor;
        _hasMore = page.hasMore;
      });
    } catch (_) {
      if (mounted) {
        AdFeedback.error(
          AppLocalizations.of(context)!.profileActionErrorTitle,
          AppLocalizations.of(context)!.followListErrorMessage,
        );
      }
    } finally {
      if (mounted) setState(() => _isLoadingMore = false);
    }
  }

  void _updateItemFollowState(String uid, bool isFollowing) {
    final index = _items.indexWhere((item) => item.uid == uid);
    if (index < 0 || !mounted) {
      return;
    }

    setState(() {
      _items[index].isFollowing = isFollowing;
    });
  }

  void _removeItem(String uid) {
    if (!mounted) {
      return;
    }

    setState(() {
      _items = _items.where((item) => item.uid != uid).toList(growable: false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AdAppBar(
        title: widget.listType == 'followers'
            ? l10n.profileFollowersLabel
            : l10n.profileFollowingLabel,
        subtitle: l10n.followListSubtitle,
        showBottomDivider: true,
      ),
      body: RefreshIndicator(
        onRefresh: _reloadFollowList,
        child: Builder(
          builder: (context) {
            if (_isLoading) {
              return ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.all(AdSpacing.md),
                children: [
                  const SizedBox(height: 120),
                  AdStatePanel.loading(
                    title: l10n.followListLoadingTitle,
                    message: l10n.followListLoadingMessage,
                  ),
                ],
              );
            }

            if (_hasLoadError) {
              return ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                children: [
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: AdStatePanel.error(
                      title: l10n.followListErrorTitle,
                      message: l10n.followListErrorMessage,
                      action: AdButton(
                        expanded: false,
                        label: l10n.commonRetry,
                        leading: Icons.refresh_rounded,
                        onPressed: _reloadFollowList,
                      ),
                    ),
                  ),
                ],
              );
            }

            if (_items.isEmpty) {
              return ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                children: [
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: AdStatePanel.empty(
                      title: widget.listType == 'followers'
                          ? l10n.followListEmptyFollowersTitle
                          : l10n.followListEmptyFollowingTitle,
                      message: widget.listType == 'followers'
                          ? l10n.followListEmptyFollowersMessage
                          : l10n.followListEmptyFollowingMessage,
                    ),
                  ),
                ],
              );
            }

            return ListView.builder(
              physics: const AlwaysScrollableScrollPhysics(
                parent: BouncingScrollPhysics(),
              ),
              itemCount: _items.length + (_hasMore ? 1 : 0),
              itemBuilder: (context, index) {
                if (index == _items.length) {
                  return Padding(
                    padding: const EdgeInsets.all(AdSpacing.md),
                    child: AdButton(
                      label: l10n.followListLoadMore,
                      loading: _isLoadingMore,
                      onPressed: _isLoadingMore ? null : _loadMore,
                      kind: AdButtonKind.outline,
                    ),
                  );
                }
                final u = _items[index];
                return Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: AdSpacing.xs,
                    horizontal: AdSpacing.md,
                  ),
                  child: AdSurfaceCard(
                    padding: EdgeInsets.zero,
                    child: ListTile(
                      tileColor: Colors.transparent,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: AdSpacing.md,
                        vertical: AdSpacing.xs,
                      ),
                      leading: AdAvatar(
                        photoUrl: u.photoProfil,
                        fallbackImage: const AssetImage(
                          'assets/default_avatar.jpg',
                        ),
                        backgroundColor: AdColors.surfaceCardAlt,
                      ),
                      title: Text(
                        u.nom,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: AdColors.onSurface,
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      subtitle: Text(
                        u.role,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: AdColors.onSurfaceMuted,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      trailing: _FollowListButton(
                        u: u,
                        listOwnerUid: widget.uid,
                        listType: widget.listType,
                        onFollowStateChanged: (value) =>
                            _updateItemFollowState(u.uid, value),
                        onRemove: () => _removeItem(u.uid),
                      ),
                      onTap: () {
                        Get.to(
                          () => ProfileScreen(uid: u.uid, isReadOnly: true),
                        );
                      },
                    ),
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }
}

/// Bouton “S’abonner / Se désabonner” optimisé dans la liste
class _FollowListButton extends StatefulWidget {
  final FollowUserItem u;
  final String listOwnerUid;
  final String listType;
  final ValueChanged<bool> onFollowStateChanged;
  final VoidCallback onRemove;

  const _FollowListButton({
    required this.u,
    required this.listOwnerUid,
    required this.listType,
    required this.onFollowStateChanged,
    required this.onRemove,
  });

  @override
  State<_FollowListButton> createState() => _FollowListButtonState();
}

class _FollowListButtonState extends State<_FollowListButton> {
  bool _isLoading = false;
  final AuthSessionService _authSessionService = AuthSessionService();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final currentUserId =
        Get.find<UserController>().user?.uid ??
        _authSessionService.currentUser?.uid;
    final followCtrl = Get.find<FollowController>();

    // Si c’est son propre compte → ne pas afficher le bouton
    if (currentUserId == null || widget.u.uid == currentUserId) {
      return const SizedBox.shrink();
    }

    final bool isFollowing = widget.u.isFollowing;

    return AdButton(
      onPressed: () async {
        if (_isLoading) return;

        final bool nextFollowState = !isFollowing;
        setState(() {
          _isLoading = true;
          widget.u.isFollowing = nextFollowState;
        });
        widget.onFollowStateChanged(nextFollowState);

        try {
          final bool success = isFollowing
              ? await followCtrl.unfollowUser(currentUserId, widget.u.uid)
              : await followCtrl.followUser(currentUserId, widget.u.uid);

          if (!success) {
            widget.u.isFollowing = isFollowing;
            widget.onFollowStateChanged(isFollowing);
            AdFeedback.error(
              l10n.profileActionErrorTitle,
              l10n.followListActionFailedMessage,
            );
          } else if (isFollowing &&
              widget.listType == 'followings' &&
              currentUserId == widget.listOwnerUid) {
            widget.onRemove();
          }
        } catch (_) {
          widget.u.isFollowing = isFollowing;
          widget.onFollowStateChanged(isFollowing);
          AdFeedback.error(
            l10n.profileActionErrorTitle,
            l10n.followListActionFailedMessage,
          );
        } finally {
          if (mounted) {
            setState(() {
              _isLoading = false;
            });
          }
        }
      },
      expanded: false,
      loading: _isLoading,
      size: AdButtonSize.compact,
      kind: widget.u.isFollowing ? AdButtonKind.outline : AdButtonKind.tonal,
      leading: widget.u.isFollowing
          ? Icons.person_remove_outlined
          : Icons.person_add_alt_1_outlined,
      label: widget.u.isFollowing
          ? l10n.profileUnfollowButton
          : l10n.profileFollowButton,
    );
  }
}

/// Modèle local pour la ligne utilisateur dans la liste Follow
class FollowUserItem {
  final String uid;
  final String nom;
  final String photoProfil;
  final String role;
  bool isFollowing;

  FollowUserItem({
    required this.uid,
    required this.nom,
    required this.photoProfil,
    required this.role,
    required this.isFollowing,
  });

  factory FollowUserItem.fromMap(Map<String, dynamic> m) {
    return FollowUserItem(
      uid: m['uid'] as String,
      nom: (m['nom'] as String?) ?? '',
      photoProfil: (m['photoProfil'] as String?) ?? '',
      role: (m['role'] as String?) ?? '',
      isFollowing: (m['isFollowing'] as bool?) ?? false,
    );
  }
}
