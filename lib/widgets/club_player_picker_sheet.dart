import 'dart:async';

import 'package:flutter/material.dart';

import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/users/user_repository.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/widgets/ad_avatar.dart';
import 'package:adfoot/widgets/club_load_failure.dart';

/// Choisir un joueur qui a déjà un compte Adfoot, par son nom.
///
/// Par le nom et jamais par l'adresse e-mail : chercher une adresse dirait à
/// qui la saisit si elle correspond à un compte, et un club habilité n'a pas
/// à pouvoir énumérer les inscrits. L'annuaire, lui, est ce qu'un recruteur
/// consulte déjà.
///
/// Ne montre que des fiches publiées et majeures, puisque c'est tout ce que
/// l'annuaire contient. Un joueur qui n'a pas soumis son dossier n'y est donc
/// pas : c'est voulu, et c'est le cas que la déclaration par e-mail couvre.
///
/// Renvoie le joueur choisi, ou null si la feuille est refermée.
Future<AppUser?> showClubPlayerPicker(
  BuildContext context, {
  UserRepository? repository,
  Set<String>? eventExcludedUids,
}) {
  return showModalBottomSheet<AppUser>(
    context: context,
    isScrollControlled: true,
    builder: (context) => _ClubPlayerPickerSheet(
      eventExcludedUids: eventExcludedUids,
      repository: repository ?? UserRepository(),
    ),
  );
}

class _ClubPlayerPickerSheet extends StatefulWidget {
  const _ClubPlayerPickerSheet({
    required this.repository,
    this.eventExcludedUids,
  });

  final Set<String>? eventExcludedUids;

  final UserRepository repository;

  @override
  State<_ClubPlayerPickerSheet> createState() => _ClubPlayerPickerSheetState();
}

class _ClubPlayerPickerSheetState extends State<_ClubPlayerPickerSheet> {
  final _searchController = TextEditingController();
  final _results = <String, AppUser>{};
  PublicUserCursor? _cursor;
  Timer? _debounce;
  String _term = '';
  bool _hasMore = false;
  bool _loading = true;
  bool _failed = false;
  int _searchGeneration = 0;

  @override
  void initState() {
    super.initState();
    _search('');
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _search(String value, {bool debounce = false}) {
    final term = value.trim();
    if (debounce && term == _term) return;
    _debounce?.cancel();
    _searchGeneration++;
    setState(() {
      _term = term;
      _results.clear();
      _cursor = null;
      _loading = true;
      _hasMore = false;
      _failed = false;
    });
    if (debounce && term.isNotEmpty) {
      _debounce = Timer(const Duration(milliseconds: 350), _fetchPage);
    } else {
      unawaited(_fetchPage());
    }
  }

  void _continueSearch() {
    if (_loading) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    unawaited(_fetchPage());
  }

  Future<void> _fetchPage() async {
    final generation = _searchGeneration;
    try {
      final page = await widget.repository.fetchPublicDirectoryPage(
        search: _term,
        cursor: _cursor,
      );
      if (!mounted || generation != _searchGeneration) return;
      final excluded = widget.eventExcludedUids;
      final players = page.users
          .where((user) => user.isPlayer)
          .where((user) => !user.isMinorProfile)
          .where(
            (user) =>
                excluded == null ||
                (!user.isManagedProfile && !excluded.contains(user.uid)),
          );
      setState(() {
        for (final player in players) {
          _results[player.uid] = player;
        }
        // Le curseur dépend de la page brute, même si aucun joueur ne passe les filtres.
        _cursor = page.cursor;
        _hasMore = page.hasMore && _cursor != null;
        _loading = false;
      });
    } catch (_) {
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final players = _results.values.toList(growable: false);

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.72,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.clubDeclarePickPlayerTitle,
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 16,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    widget.eventExcludedUids == null
                        ? l10n.clubDeclarePickPlayerSubtitle
                        : l10n.eventSelectionHint,
                    style: const TextStyle(
                      color: AdColors.onSurfaceMuted,
                      fontSize: 13,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _searchController,
                    autofocus: true,
                    textInputAction: TextInputAction.search,
                    decoration: InputDecoration(
                      labelText: l10n.clubDeclarePickPlayerSearchLabel,
                      prefixIcon: const Icon(Icons.search_rounded),
                      border: const OutlineInputBorder(),
                    ),
                    onSubmitted: _search,
                    onChanged: (value) => _search(value, debounce: true),
                  ),
                ],
              ),
            ),
            if (_loading && players.isEmpty)
              const Expanded(child: Center(child: CircularProgressIndicator()))
            else if (_failed && players.isEmpty)
              Expanded(
                child: Center(child: ClubLoadFailure(onRetry: _continueSearch)),
              )
            else if (players.isEmpty && !_hasMore)
              Expanded(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      widget.eventExcludedUids == null
                          ? l10n.clubDeclarePickPlayerEmpty
                          : l10n.eventSelectionEmpty,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: AdColors.onSurfaceMuted),
                    ),
                  ),
                ),
              )
            else
              Expanded(
                child: ListView.separated(
                  key: ValueKey(_searchGeneration),
                  itemCount: players.length + (_hasMore ? 1 : 0),
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, index) {
                    if (index == players.length) {
                      if (_failed) {
                        return ClubLoadFailure(onRetry: _continueSearch);
                      }
                      return Center(
                        child: _loading
                            ? const CircularProgressIndicator()
                            : TextButton(
                                onPressed: _continueSearch,
                                child: Text(l10n.talentSearchLoadMore),
                              ),
                      );
                    }
                    final player = players[index];
                    return ListTile(
                      leading: AdAvatar(
                        radius: 22,
                        backgroundColor: Theme.of(context)
                            .colorScheme
                            .surfaceContainerHighest,
                        photoUrl: player.photoProfil,
                        fallback: Text(
                          player.nom.isEmpty
                              ? '?'
                              : player.nom.characters.first.toUpperCase(),
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ),
                      title: Text(player.nom),
                      subtitle: Text(
                        player.football.currentClubName ??
                            player.clubActuel ??
                            l10n.clubLinkUnknownClub,
                      ),
                      onTap: () => Navigator.of(context).pop(player),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}
