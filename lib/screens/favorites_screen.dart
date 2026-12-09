import 'dart:async';

import 'package:adfoot/controller/favorite_controller.dart';
import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/favorite_shortlist.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/profile_withhold_reason.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/screens/profile_screen.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/theme/ad_tokens.dart';
import 'package:adfoot/utils/football_vocabulary_labels.dart';
import 'package:adfoot/utils/video_search_matcher.dart';
import 'package:adfoot/widgets/ad_app_bar.dart';
import 'package:adfoot/widgets/ad_dialogs.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:adfoot/widgets/ad_state_panel.dart';
import 'package:adfoot/widgets/ad_talent_result_card.dart';
import 'package:adfoot/widgets/favorite_player_sheet.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';

/// Ecran de gestion des listes de favoris / shortlists de recrutement pour les
/// recruteurs, agents et clubs.
class FavoritesScreen extends StatefulWidget {
  const FavoritesScreen({super.key, this.controller, this.initialListId});

  /// Injectable pour les tests ; resolu via GetX sinon.
  final FavoriteController? controller;

  /// Identifiant de liste a selectionner a l'ouverture (null = « Tous »).
  final String? initialListId;

  @override
  State<FavoritesScreen> createState() => _FavoritesScreenState();
}

class _FavoritesScreenState extends State<FavoritesScreen> {
  FavoriteController? _controller;
  final TextEditingController _searchController = TextEditingController();

  String? _selectedListId;
  String _searchQuery = '';
  FootballPosition? _positionFilter;
  bool _openOnlyFilter = false;

  @override
  void initState() {
    super.initState();
    _selectedListId = widget.initialListId;
    _controller =
        widget.controller ??
        (Get.isRegistered<FavoriteController>()
            ? Get.find<FavoriteController>()
            : null);
    if (_controller != null) {
      unawaited(_controller!.hydratePlayers());
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _openCreateList() async {
    final controller = _controller;
    if (controller == null) return;
    final l10n = AppLocalizations.of(context)!;
    if (controller.lists.length >= FavoriteList.maxListsPerUser) {
      AdFeedback.warning(l10n.favoritesTitle, l10n.favoritesListLimitReached);
      return;
    }
    final created = await showFavoriteListEditorSheet(
      context,
      controller: controller,
    );
    if (!mounted || created == null) return;
    setState(() => _selectedListId = created.id);
  }

  Future<void> _editSelectedList(FavoriteList list) async {
    final controller = _controller;
    if (controller == null) return;
    await showFavoriteListEditorSheet(
      context,
      existing: list,
      controller: controller,
    );
  }

  Future<void> _confirmDeleteList(FavoriteList list) async {
    final controller = _controller;
    if (controller == null) return;
    final l10n = AppLocalizations.of(context)!;

    final confirmed = await AdDialogs.confirm(
      context: context,
      title: l10n.favoritesDeleteListConfirmTitle(list.name),
      message: l10n.favoritesDeleteListConfirmMessage,
      confirmLabel: l10n.favoritesDeleteListAction,
      cancelLabel: l10n.commonCancel,
      danger: true,
    );
    if (!confirmed || !mounted) return;

    final ok = await controller.deleteList(list.id);
    if (!mounted) return;
    if (ok) {
      if (_selectedListId == list.id) {
        setState(() => _selectedListId = null);
      }
      AdFeedback.info(
        l10n.favoritesListDeletedTitle,
        l10n.favoritesListDeletedMessage,
      );
    } else {
      AdFeedback.error(
        l10n.favoritesActionErrorTitle,
        l10n.favoritesActionErrorMessage,
      );
    }
  }

  Future<void> _removeStaleEntry(String playerUid) async {
    final controller = _controller;
    if (controller == null) return;
    final l10n = AppLocalizations.of(context)!;
    final ok = await controller.removeFavorite(playerUid);
    if (!mounted) return;
    if (ok) {
      AdFeedback.info(
        l10n.favoritesRemovedTitle,
        l10n.favoritesRemovedMessage,
      );
    } else {
      AdFeedback.error(
        l10n.favoritesActionErrorTitle,
        l10n.favoritesActionErrorMessage,
      );
    }
  }

  bool _matchesFilters({
    required FavoritePlayerEntry entry,
    required AppUser? player,
    required FootballPosition? activePositionFilter,
  }) {
    if (activePositionFilter != null) {
      if (player == null ||
          !player.football.positions.contains(activePositionFilter)) {
        return false;
      }
    }
    if (_openOnlyFilter) {
      if (player == null || player.openToOpportunities != true) {
        return false;
      }
    }
    final normalizedQuery = normalizeVideoSearchText(_searchQuery);
    if (normalizedQuery.isEmpty) {
      return true;
    }
    final haystack = normalizeVideoSearchText(
      <String>[
        player?.nom ?? '',
        player?.football.currentClubName ?? '',
        player?.clubActuel ?? '',
        player?.team ?? '',
        entry.note,
      ].join(' '),
    );
    return haystack.contains(normalizedQuery);
  }

  String _subtitleForCount(int count, AppLocalizations l10n) {
    if (count <= 0) return l10n.favoritesSubtitleEmpty;
    if (count == 1) return l10n.favoritesSubtitleOne;
    return l10n.favoritesSubtitleOther(count);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final controller = _controller;

    if (controller == null) {
      return Scaffold(
        backgroundColor: AdColors.surface,
        appBar: AdAppBar(title: l10n.favoritesTitle, showBottomDivider: true),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(AdSpacing.lg),
            child: AdStatePanel.empty(
              title: l10n.favoritesEmptyAllTitle,
              message: l10n.favoritesEmptyAllMessage,
            ),
          ),
        ),
      );
    }

    return Obx(() {
      if (!controller.canUseFavorites) {
        return Scaffold(
          backgroundColor: AdColors.surface,
          appBar: AdAppBar(title: l10n.favoritesTitle, showBottomDivider: true),
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(AdSpacing.lg),
              child: AdStatePanel.empty(
                title: l10n.favoritesEmptyAllTitle,
                message: l10n.favoritesEmptyAllMessage,
              ),
            ),
          ),
        );
      }

      // Subscribe synchronously inside Obx so tiles transition out of loading
      // even when hydration ends with an error without touching playerCache.
      final isHydratingPlayers = controller.isHydratingPlayers.value;
      final allLists = controller.lists.toList(growable: false);
      final selectedList = _selectedListId == null
          ? null
          : allLists.cast<FavoriteList?>().firstWhere(
              (item) => item?.id == _selectedListId,
              orElse: () => null,
            );
      // La liste selectionnee a disparu sans passer par _confirmDeleteList
      // (suppression depuis un autre appareil, par exemple) : l'ecran bascule
      // deja sur "Tous" via effectiveListId, mais sans ce nettoyage l'id
      // perime resterait en memoire et le chip "Tous" resterait coche sans
      // explication. setState est planifie apres cette frame, jamais pendant
      // le build declenche par Obx.
      if (_selectedListId != null && selectedList == null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          setState(() => _selectedListId = null);
          AdFeedback.info(
            l10n.favoritesSelectedListRemovedTitle,
            l10n.favoritesSelectedListRemovedMessage,
          );
        });
      }
      final effectiveListId = selectedList?.id;
      final totalCount = controller.totalFavoritesCount;
      final rawEntries = controller.entriesInList(effectiveListId);

      final availablePositions = <FootballPosition>{};
      for (final entry in rawEntries) {
        final player = controller.playerCache[entry.playerUid];
        if (player != null) {
          availablePositions.addAll(player.football.positions);
        }
      }
      final activePositionFilter =
          _positionFilter != null &&
              availablePositions.contains(_positionFilter)
          ? _positionFilter
          : null;

      final filteredEntries = rawEntries
          .where(
            (entry) => _matchesFilters(
              entry: entry,
              player: controller.playerCache[entry.playerUid],
              activePositionFilter: activePositionFilter,
            ),
          )
          .toList(growable: false);

      final hasActiveFilters =
          _searchQuery.trim().isNotEmpty ||
          activePositionFilter != null ||
          _openOnlyFilter;

      return Scaffold(
        backgroundColor: AdColors.surface,
        appBar: AdAppBar(
          title: l10n.favoritesTitle,
          subtitle: _subtitleForCount(totalCount, l10n),
          showBottomDivider: true,
          actions: [
            IconButton(
              icon: const Icon(Icons.playlist_add_rounded),
              tooltip: l10n.favoritesCreateListAction,
              onPressed: _openCreateList,
            ),
          ],
        ),
        body: SafeArea(
          child: RefreshIndicator(
            color: AdColors.brand,
            onRefresh: () => controller.hydratePlayers(force: true),
            child: CustomScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                SliverToBoxAdapter(
                  child: _buildListSelectorBar(
                    lists: allLists,
                    effectiveListId: effectiveListId,
                    totalCount: totalCount,
                    controller: controller,
                    l10n: l10n,
                  ),
                ),
                if (selectedList != null)
                  SliverToBoxAdapter(
                    child: _buildSelectedListHeader(
                      selectedList,
                      count: rawEntries.length,
                      l10n: l10n,
                    ),
                  ),
                if (rawEntries.isNotEmpty)
                  SliverToBoxAdapter(
                    child: _buildFilterControls(
                      availablePositions: availablePositions.toList()
                        ..sort((a, b) => a.index.compareTo(b.index)),
                      activePositionFilter: activePositionFilter,
                      l10n: l10n,
                    ),
                  ),
                if (controller.isLoading.value && rawEntries.isEmpty)
                  const SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(child: CircularProgressIndicator()),
                  )
                else if (controller.loadError.value != null &&
                    rawEntries.isEmpty)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(AdSpacing.lg),
                        child: AdStatePanel.error(
                          title: l10n.favoritesLoadErrorTitle,
                          message: l10n.favoritesLoadErrorMessage,
                          action: FilledButton.icon(
                            onPressed: controller.retryBinding,
                            icon: const Icon(Icons.refresh_rounded),
                            label: Text(l10n.commonRetry),
                          ),
                        ),
                      ),
                    ),
                  )
                else if (rawEntries.isEmpty)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(AdSpacing.lg),
                        child: AdStatePanel.empty(
                          title: selectedList == null
                              ? l10n.favoritesEmptyAllTitle
                              : l10n.favoritesEmptyListTitle,
                          message: selectedList == null
                              ? l10n.favoritesEmptyAllMessage
                              : l10n.favoritesEmptyListMessage(
                                  selectedList.name,
                                ),
                        ),
                      ),
                    ),
                  )
                else if (filteredEntries.isEmpty && hasActiveFilters)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(AdSpacing.lg),
                        child: AdStatePanel.empty(
                          title: l10n.favoritesEmptyFilterTitle,
                          message: l10n.favoritesEmptyFilterMessage,
                          action: TextButton(
                            onPressed: () {
                              _searchController.clear();
                              setState(() {
                                _searchQuery = '';
                                _positionFilter = null;
                                _openOnlyFilter = false;
                              });
                            },
                            child: Text(l10n.commonReset),
                          ),
                        ),
                      ),
                    ),
                  )
                else
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(
                      AdSpacing.md,
                      AdSpacing.xs,
                      AdSpacing.md,
                      AdSpacing.xl,
                    ),
                    sliver: SliverList.builder(
                      itemCount: filteredEntries.length,
                      itemBuilder: (context, index) {
                        final entry = filteredEntries[index];
                        final player = controller.playerCache[entry.playerUid];
                        return _buildFavoriteEntryTile(
                          entry: entry,
                          player: player,
                          controller: controller,
                          isHydratingPlayers: isHydratingPlayers,
                          showListBadges: effectiveListId == null,
                          l10n: l10n,
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    });
  }

  Widget _buildListSelectorBar({
    required List<FavoriteList> lists,
    required String? effectiveListId,
    required int totalCount,
    required FavoriteController controller,
    required AppLocalizations l10n,
  }) {
    return Container(
      decoration: const BoxDecoration(
        color: AdColors.surfaceAlt,
        border: Border(bottom: BorderSide(color: AdColors.divider)),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(
          horizontal: AdSpacing.md,
          vertical: AdSpacing.sm,
        ),
        child: Row(
          children: [
            ChoiceChip(
              selected: effectiveListId == null,
              label: Text(l10n.favoritesAllFilter(totalCount)),
              onSelected: (_) => setState(() => _selectedListId = null),
            ),
            for (final list in lists) ...[
              const SizedBox(width: AdSpacing.xs),
              ChoiceChip(
                selected: effectiveListId == list.id,
                label: Text('${list.name} (${controller.countInList(list.id)})'),
                onSelected: (_) => setState(() => _selectedListId = list.id),
              ),
            ],
            const SizedBox(width: AdSpacing.xs),
            ActionChip(
              avatar: const Icon(
                Icons.add_rounded,
                size: 16,
                color: AdColors.brand,
              ),
              label: Text(l10n.favoritesCreateListAction),
              onPressed: _openCreateList,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSelectedListHeader(
    FavoriteList list, {
    required int count,
    required AppLocalizations l10n,
  }) {
    return Container(
      margin: const EdgeInsets.fromLTRB(
        AdSpacing.md,
        AdSpacing.sm,
        AdSpacing.md,
        AdSpacing.xs,
      ),
      padding: const EdgeInsets.fromLTRB(
        AdSpacing.md,
        AdSpacing.sm,
        AdSpacing.xs,
        AdSpacing.sm,
      ),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[
            AdColors.brand.withValues(alpha: 0.08),
            AdColors.surfaceCard,
          ],
        ),
        borderRadius: BorderRadius.circular(AdRadius.lg),
        border: Border.all(color: AdColors.brand.withValues(alpha: 0.24)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 38,
            height: 38,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: AdColors.brand.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(AdRadius.sm),
              border: Border.all(color: AdColors.brand.withValues(alpha: 0.28)),
            ),
            child: const Icon(
              Icons.folder_special_outlined,
              color: AdColors.brand,
              size: 20,
            ),
          ),
          const SizedBox(width: AdSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  list.name,
                  style: const TextStyle(
                    fontWeight: FontWeight.w800,
                    fontSize: 15,
                  ),
                ),
                if (list.description.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    list.description,
                    style: const TextStyle(
                      color: AdColors.onSurfaceMuted,
                      fontSize: 13,
                    ),
                  ),
                ],
                const SizedBox(height: 2),
                Text(
                  _subtitleForCount(count, l10n),
                  style: const TextStyle(
                    color: AdColors.onSurfaceMuted,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
          PopupMenuButton<String>(
            icon: const Icon(
              Icons.more_vert_rounded,
              color: AdColors.onSurfaceMuted,
            ),
            color: AdColors.surfaceCard,
            onSelected: (value) {
              if (value == 'edit') {
                unawaited(_editSelectedList(list));
              } else if (value == 'delete') {
                unawaited(_confirmDeleteList(list));
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                value: 'edit',
                child: Row(
                  children: [
                    const Icon(Icons.edit_outlined, size: 18),
                    const SizedBox(width: 10),
                    Text(l10n.favoritesEditListAction),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'delete',
                child: Row(
                  children: [
                    const Icon(
                      Icons.delete_outline_rounded,
                      size: 18,
                      color: AdColors.error,
                    ),
                    const SizedBox(width: 10),
                    Text(
                      l10n.favoritesDeleteListAction,
                      style: const TextStyle(color: AdColors.error),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildFilterControls({
    required List<FootballPosition> availablePositions,
    required FootballPosition? activePositionFilter,
    required AppLocalizations l10n,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AdSpacing.md,
        AdSpacing.xs,
        AdSpacing.md,
        AdSpacing.xs,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _searchController,
            onChanged: (value) => setState(() => _searchQuery = value),
            decoration: InputDecoration(
              hintText: l10n.favoritesSearchHint,
              prefixIcon: const Icon(Icons.search_rounded, size: 20),
              suffixIcon: _searchQuery.isNotEmpty
                  ? IconButton(
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: () {
                        _searchController.clear();
                        setState(() => _searchQuery = '');
                      },
                    )
                  : null,
              isDense: true,
              filled: true,
              fillColor: AdColors.surfaceCard,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(AdRadius.md),
                borderSide: const BorderSide(color: AdColors.divider),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(AdRadius.md),
                borderSide: const BorderSide(color: AdColors.divider),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(AdRadius.md),
                borderSide: const BorderSide(
                  color: AdColors.brand,
                  width: 1.4,
                ),
              ),
            ),
          ),
          const SizedBox(height: AdSpacing.xs),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                FilterChip(
                  selected: _openOnlyFilter,
                  label: Text(l10n.favoritesOpenOnlyFilter),
                  onSelected: (selected) =>
                      setState(() => _openOnlyFilter = selected),
                ),
                for (final position in availablePositions) ...[
                  const SizedBox(width: AdSpacing.xs),
                  FilterChip(
                    selected: activePositionFilter == position,
                    label: Text(position.label(l10n)),
                    onSelected: (selected) => setState(
                      () => _positionFilter = selected ? position : null,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Explicit message for an unhydrated favorite, when the reason it was
  /// withheld is known -- see FavoriteController.withholdReasonFor. Falls
  /// back to the generic message for every other cause (deleted, denied,
  /// never existed), exactly as before this distinction existed.
  String _unavailablePlayerMessage(
    AppLocalizations l10n,
    ProfileWithholdReason? reason,
  ) {
    switch (reason) {
      case ProfileWithholdReason.pendingReview:
        return l10n.favoritesUnavailablePlayerPendingReviewMessage;
      case ProfileWithholdReason.rejected:
        return l10n.favoritesUnavailablePlayerRejectedMessage;
      case ProfileWithholdReason.notSubmitted:
        return l10n.favoritesUnavailablePlayerNotSubmittedMessage;
      case ProfileWithholdReason.accountDisabled:
        return l10n.favoritesUnavailablePlayerAccountDisabledMessage;
      case ProfileWithholdReason.unknown:
      case null:
        return l10n.favoritesUnavailablePlayerMessage;
    }
  }

  Widget _buildFavoriteEntryTile({
    required FavoritePlayerEntry entry,
    required AppUser? player,
    required FavoriteController controller,
    required bool isHydratingPlayers,
    required bool showListBadges,
    required AppLocalizations l10n,
  }) {
    if (player == null) {
      if (isHydratingPlayers) {
        return const Card(
          margin: EdgeInsets.only(bottom: AdSpacing.sm),
          color: AdColors.surfaceCard,
          child: Padding(
            padding: EdgeInsets.all(AdSpacing.md),
            child: LinearProgressIndicator(minHeight: 2),
          ),
        );
      }

      return Card(
        margin: const EdgeInsets.only(bottom: AdSpacing.sm),
        color: AdColors.surfaceCard,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AdRadius.lg),
          side: const BorderSide(color: AdColors.divider),
        ),
        child: Padding(
          padding: const EdgeInsets.all(AdSpacing.md),
          child: Row(
            children: [
              const Icon(
                Icons.person_off_outlined,
                color: AdColors.onSurfaceMuted,
              ),
              const SizedBox(width: AdSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.favoritesUnavailablePlayerTitle,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _unavailablePlayerMessage(
                        l10n,
                        controller.withholdReasonFor(entry.playerUid),
                      ),
                      style: const TextStyle(
                        color: AdColors.onSurfaceMuted,
                        fontSize: 12,
                      ),
                    ),
                    if (entry.hasNote) ...[
                      const SizedBox(height: 6),
                      Text(
                        entry.note,
                        style: const TextStyle(
                          color: AdColors.onSurfaceMuted,
                          fontSize: 12,
                          fontStyle: FontStyle.italic,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              TextButton(
                onPressed: () => unawaited(_removeStaleEntry(entry.playerUid)),
                child: Text(l10n.favoritesRemoveEntryAction),
              ),
            ],
          ),
        ),
      );
    }

    final assignedLists = showListBadges
        ? controller.listsForPlayer(entry.playerUid)
        : const <FavoriteList>[];

    return AdTalentResultCard(
      user: player,
      l10n: l10n,
      onTap: () => unawaited(Get.to(() => ProfileScreen(uid: player.uid))),
      trailing: IconButton(
        visualDensity: VisualDensity.compact,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
        icon: const Icon(
          Icons.bookmark_rounded,
          color: AdColors.brand,
          size: 22,
        ),
        tooltip: l10n.favoritesManageAction,
        onPressed: () => unawaited(
          showFavoritePlayerSheet(
            context,
            playerUid: player.uid,
            player: player,
            controller: controller,
          ),
        ),
      ),
          footer: (assignedLists.isNotEmpty || entry.hasNote)
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (assignedLists.isNotEmpty)
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: assignedLists.map((list) {
                          return Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: AdColors.brand.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(
                                AdRadius.pill,
                              ),
                              border: Border.all(
                                color: AdColors.brand.withValues(alpha: 0.3),
                              ),
                            ),
                            child: Text(
                              list.name,
                              style: const TextStyle(
                                color: AdColors.brand,
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          );
                        }).toList(growable: false),
                      ),
                    if (entry.hasNote) ...[
                      if (assignedLists.isNotEmpty) const SizedBox(height: 8),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: AdColors.surfaceAlt,
                          borderRadius: BorderRadius.circular(AdRadius.sm),
                          border: Border.all(
                            color: AdColors.brand.withValues(alpha: 0.24),
                          ),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Padding(
                              padding: EdgeInsets.only(top: 2),
                              child: Icon(
                                Icons.lock_outline_rounded,
                                size: 13,
                                color: AdColors.onSurfaceMuted,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                entry.note,
                                style: const TextStyle(
                                  color: AdColors.onSurface,
                                  fontSize: 12,
                                  height: 1.35,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                )
              : null,
    );
  }
}
