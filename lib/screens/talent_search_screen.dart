import 'dart:async';

import 'package:flutter/material.dart';
import 'package:get/get.dart';

import 'package:adfoot/controller/block_controller.dart';
import 'package:adfoot/controller/favorite_controller.dart';
import 'package:adfoot/controller/user_controller.dart';
import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/screens/profile_screen.dart';
import 'package:adfoot/services/users/talent_search_repository.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/theme/ad_tokens.dart';
import 'package:adfoot/utils/country_codes.dart';
import 'package:adfoot/utils/football_vocabulary_labels.dart';
import 'package:adfoot/widgets/ad_button.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:adfoot/widgets/ad_state_panel.dart';
import 'package:adfoot/widgets/ad_surface_card.dart';
import 'package:adfoot/widgets/country_picker_sheet.dart';
import 'package:adfoot/widgets/ad_talent_result_card.dart';
import 'package:adfoot/widgets/favorite_player_sheet.dart';

/// La recherche de talents, telle qu'un recruteur la pose.
///
/// C'est le point d'arrivée de la refonte : le vocabulaire fermé, les champs
/// plats et le `isSearchable` posé par le serveur existent pour que cette
/// question soit posée à Firestore et non au téléphone. Jusqu'ici la recherche
/// hydratait trois cents joueurs sur l'appareil pour filtrer en mémoire — ce
/// qui marchait à onze joueurs et devenait absurde à deux mille.
///
/// Quatre critères, ceux qu'un club pose avant de regarder une vidéo. Chaque
/// critère supplémentaire serait un index composite de plus à déclarer, à
/// déployer et à tenir.
class TalentSearchScreen extends StatefulWidget {
  const TalentSearchScreen({super.key, this.repository});

  /// Injectable pour les tests ; résolu à l'usage sinon.
  final TalentSearchRepository? repository;

  @override
  State<TalentSearchScreen> createState() => _TalentSearchScreenState();
}

class _TalentSearchScreenState extends State<TalentSearchScreen> {
  late final TalentSearchRepository _repository;

  final List<FootballPosition> _positions = <FootballPosition>[];
  String? _nationality;
  int? _bornFrom;
  int? _bornUntil;
  bool _openOnly = false;

  List<AppUser>? _results;
  bool _loading = false;
  bool _loadingMore = false;
  bool _hasMore = false;
  TalentSearchCursor? _cursor;
  TalentSearchQuery? _activeQuery;
  bool _includeMinorProfiles = false;
  Set<String> _excludedUids = const <String>{};
  int _searchGeneration = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    _repository = widget.repository ?? const TalentSearchRepository();
  }

  Future<void> _run() async {
    final generation = ++_searchGeneration;
    final query = TalentSearchQuery(
      positions: List<FootballPosition>.of(_positions),
      nationality: _nationality,
      bornFrom: _bornFrom,
      bornUntil: _bornUntil,
      openToOpportunitiesOnly: _openOnly,
    );
    setState(() {
      _loading = true;
      _error = null;
      _results = null;
      _cursor = null;
      _hasMore = false;
    });

    try {
      final excludedUids = Get.isRegistered<BlockController>()
          ? Get.find<BlockController>().blockedPairUids.toSet()
          : const <String>{};
      final currentUser = Get.isRegistered<UserController>()
          ? Get.find<UserController>().user
          : null;
      final includeMinorProfiles = currentUser?.isVerifiedRecruiter == true;
      final page = await _repository.searchPage(
        query,
        excludedUids: excludedUids,
        includeMinorProfiles: includeMinorProfiles,
      );
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _results = page.results;
        _cursor = page.cursor;
        _hasMore = page.hasMore;
        _activeQuery = query;
        _includeMinorProfiles = includeMinorProfiles;
        _excludedUids = excludedUids;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || generation != _searchGeneration) return;
      final l10n = AppLocalizations.of(context)!;
      setState(() {
        _loading = false;
        // Un index absent renvoie `failed-precondition`, et Firestore repond
        // alors une liste vide plutot qu'une erreur si on ne la dit pas. « Zero
        // resultat » et « la recherche n'a pas pu tourner » ne sont pas la meme
        // information pour un recruteur.
        _error = l10n.talentSearchFailureMessage;
      });
    }
  }

  Future<void> _loadMore() async {
    if (_loading || _loadingMore || !_hasMore || _activeQuery == null) return;
    final generation = _searchGeneration;
    setState(() => _loadingMore = true);
    try {
      final page = await _repository.searchPage(
        _activeQuery!,
        excludedUids: _excludedUids,
        cursor: _cursor,
        includeMinorProfiles: _includeMinorProfiles,
      );
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _results = <AppUser>[...?_results, ...page.results];
        _cursor = page.cursor;
        _hasMore = page.hasMore;
        _loadingMore = false;
      });
    } catch (error) {
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _loadingMore = false;
        _error = AppLocalizations.of(context)!.talentSearchFailureMessage;
      });
    }
  }

  void _reset() {
    _searchGeneration++;
    setState(() {
      _positions.clear();
      _nationality = null;
      _bornFrom = null;
      _bornUntil = null;
      _openOnly = false;
      _results = null;
      _error = null;
      _loading = false;
      _loadingMore = false;
      _hasMore = false;
      _cursor = null;
      _activeQuery = null;
      _includeMinorProfiles = false;
    });
  }

  Future<void> _pickNationality() async {
    final picked = await showCountryPicker(context);
    if (!mounted || picked == null) return;
    setState(() => _nationality = picked);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
      children: [
        AdSurfaceCard(
          padding: const EdgeInsets.all(AdSpacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: AdColors.brand.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(AdRadius.sm),
                      border: Border.all(
                        color: AdColors.brand.withValues(alpha: 0.25),
                      ),
                    ),
                    child: const Icon(
                      Icons.person_search_rounded,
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
                          l10n.talentSearchTitle,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          l10n.talentSearchSubtitle,
                          style: const TextStyle(
                            fontSize: 12,
                            color: AdColors.onSurfaceMuted,
                            height: 1.35,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AdSpacing.md),
              _FilterLabel(l10n.profilePositionsLabel),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: FootballPosition.values.map((position) {
                  final isSelected = _positions.contains(position);
                  return FilterChip(
                    selected: isSelected,
                    label: Text(position.label(l10n)),
                    onSelected: (_) => setState(() {
                      if (isSelected) {
                        _positions.remove(position);
                      } else {
                        _positions.add(position);
                      }
                    }),
                  );
                }).toList(),
              ),
              const SizedBox(height: AdSpacing.md),
              _FilterLabel(l10n.talentSearchNationalityLabel),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: AdSpacing.sm,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: AdColors.surface,
                  borderRadius: BorderRadius.circular(AdRadius.md),
                  border: Border.all(color: AdColors.divider),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.flag_outlined,
                      size: 18,
                      color: AdColors.onSurfaceMuted,
                    ),
                    const SizedBox(width: AdSpacing.xs),
                    Expanded(
                      child: Text(
                        _nationality == null
                            ? l10n.talentSearchAllNationalities
                            : countryLabel(_nationality),
                        style: TextStyle(
                          color: _nationality == null
                              ? AdColors.onSurfaceMuted
                              : AdColors.onSurface,
                          fontWeight: _nationality == null
                              ? FontWeight.w500
                              : FontWeight.w700,
                        ),
                      ),
                    ),
                    if (_nationality != null)
                      TextButton(
                        onPressed: () => setState(() => _nationality = null),
                        child: Text(l10n.commonClear),
                      ),
                    TextButton(
                      onPressed: _pickNationality,
                      child: Text(l10n.talentSearchChoose),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: AdSpacing.md),
              _FilterLabel(l10n.talentSearchBornBetweenLabel),
              const SizedBox(height: 3),
              Text(
                l10n.talentSearchBornHint,
                style: const TextStyle(
                  fontSize: 12,
                  color: AdColors.onSurfaceMuted,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: _YearField(
                      label: l10n.talentSearchYearFromLabel,
                      value: _bornFrom,
                      onChanged: (value) => setState(() => _bornFrom = value),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _YearField(
                      label: l10n.talentSearchYearToLabel,
                      value: _bornUntil,
                      onChanged: (value) => setState(() => _bornUntil = value),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                tileColor: Colors.transparent,
                value: _openOnly,
                title: Text(
                  l10n.talentSearchOpenOnlyLabel,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                onChanged: (value) => setState(() => _openOnly = value),
              ),
              const SizedBox(height: AdSpacing.sm),
              Row(
                children: [
                  Expanded(
                    child: AdButton(
                      label: _loading
                          ? l10n.talentSearchSearchingButton
                          : l10n.talentSearchSearchButton,
                      leading: Icons.search_rounded,
                      loading: _loading,
                      onPressed: _loading || _loadingMore ? null : _run,
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: _loading || _loadingMore ? null : _reset,
                    child: Text(l10n.commonReset),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),

        if (_error != null)
          AdStatePanel.error(
            title: l10n.talentSearchUnavailableTitle,
            message: _error!,
          )
        else if (_loading)
          const Center(
            child: Padding(
              padding: EdgeInsets.all(24),
              child: CircularProgressIndicator(),
            ),
          )
        else if (_results != null)
          ..._buildResults(_results!, l10n),
      ],
    );
  }

  List<Widget> _buildResults(List<AppUser> results, AppLocalizations l10n) {
    if (results.isEmpty && !_hasMore) {
      return <Widget>[
        AdStatePanel.empty(
          title: l10n.talentSearchNoResultsTitle,
          message: l10n.talentSearchNoResultsMessage,
        ),
      ];
    }

    return <Widget>[
      if (results.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(bottom: AdSpacing.sm),
          child: Row(
            children: [
              Container(
                width: 4,
                height: 16,
                decoration: BoxDecoration(
                  color: AdColors.brand,
                  borderRadius: BorderRadius.circular(AdRadius.pill),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                results.length == 1
                    ? l10n.talentSearchResultsCountOne
                    : l10n.talentSearchResultsCountOther(results.length),
                style: const TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 14,
                ),
              ),
            ],
          ),
        ),
      ...results.map((user) {
        final favoriteController = Get.isRegistered<FavoriteController>()
            ? Get.find<FavoriteController>()
            : null;
        return AdTalentResultCard(
          user: user,
          l10n: l10n,
          onTap: () => Get.to(() => ProfileScreen(uid: user.uid)),
          trailing:
              favoriteController != null &&
                  favoriteController.canFavoriteTarget(user)
              ? Obx(() {
                  final saved = favoriteController.isFavorite(user.uid);
                  return IconButton(
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 36,
                      minHeight: 36,
                    ),
                    icon: Icon(
                      saved
                          ? Icons.bookmark_rounded
                          : Icons.bookmark_border_rounded,
                      color: saved ? AdColors.brand : AdColors.onSurfaceMuted,
                      size: 22,
                    ),
                    tooltip: saved
                        ? l10n.favoritesManageAction
                        : l10n.favoritesAddAction,
                    onPressed: () => unawaited(
                      _handleFavoriteTap(
                        favoriteController: favoriteController,
                        player: user,
                        l10n: l10n,
                      ),
                    ),
                  );
                })
              : null,
        );
      }),
      if (_hasMore)
        Center(
          child: OutlinedButton(
            onPressed: _loadingMore ? null : _loadMore,
            child: Text(
              _loadingMore
                  ? l10n.talentSearchLoadingMore
                  : l10n.talentSearchLoadMore,
            ),
          ),
        ),
    ];
  }

  Future<void> _handleFavoriteTap({
    required FavoriteController favoriteController,
    required AppUser player,
    required AppLocalizations l10n,
  }) async {
    final alreadySaved = favoriteController.isFavorite(player.uid);
    if (!alreadySaved && favoriteController.lists.isEmpty) {
      final ok = await favoriteController.quickAddFavorite(
        player.uid,
        playerSnapshot: player,
      );
      if (!mounted) return;
      if (ok) {
        AdFeedback.success(
          l10n.favoritesAddedTitle,
          l10n.favoritesAddedMessage(player.nom),
        );
      } else {
        AdFeedback.error(
          l10n.favoritesActionErrorTitle,
          l10n.favoritesActionErrorMessage,
        );
      }
      return;
    }

    await showFavoritePlayerSheet(
      context,
      playerUid: player.uid,
      player: player,
      controller: favoriteController,
    );
  }
}

class _FilterLabel extends StatelessWidget {
  const _FilterLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.centerLeft,
    child: Text(text, style: const TextStyle(fontWeight: FontWeight.w700)),
  );
}

class _YearField extends StatefulWidget {
  const _YearField({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final int? value;
  final ValueChanged<int?> onChanged;

  @override
  State<_YearField> createState() => _YearFieldState();
}

class _YearFieldState extends State<_YearField> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.value?.toString() ?? '');
  }

  @override
  void didUpdateWidget(covariant _YearField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value) {
      final expected = widget.value?.toString() ?? '';
      if (_controller.text != expected &&
          (widget.value == null ||
              int.tryParse(_controller.text.trim()) != widget.value)) {
        _controller.text = expected;
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: _controller,
      keyboardType: TextInputType.number,
      decoration: InputDecoration(labelText: widget.label, hintText: '2006'),
      onChanged: (raw) {
        final parsed = int.tryParse(raw.trim());
        // Une annee hors de ces bornes ne decrit aucun joueur : la transmettre
        // ne renverrait rien, ce qui se lirait comme « aucun joueur » plutot
        // que comme une saisie incomplete.
        if (parsed == null || parsed < 1930 || parsed > 2100) {
          widget.onChanged(null);
          return;
        }
        widget.onChanged(parsed);
      },
    );
  }
}
