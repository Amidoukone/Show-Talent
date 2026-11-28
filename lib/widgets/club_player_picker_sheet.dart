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
}) {
  return showModalBottomSheet<AppUser>(
    context: context,
    isScrollControlled: true,
    builder: (context) =>
        _ClubPlayerPickerSheet(repository: repository ?? UserRepository()),
  );
}

class _ClubPlayerPickerSheet extends StatefulWidget {
  const _ClubPlayerPickerSheet({required this.repository});

  final UserRepository repository;

  @override
  State<_ClubPlayerPickerSheet> createState() => _ClubPlayerPickerSheetState();
}

class _ClubPlayerPickerSheetState extends State<_ClubPlayerPickerSheet> {
  final _searchController = TextEditingController();
  List<AppUser> _results = const <AppUser>[];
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
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _search(String term) async {
    final generation = ++_searchGeneration;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final page = await widget.repository.fetchPublicDirectoryPage(
        search: term,
      );
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        // Un club déclare des joueurs : les autres rôles de l'annuaire
        // n'ont rien à faire dans cette liste.
        _results = page.users
            .where((user) => user.isPlayer)
            .toList(growable: false);
        _loading = false;
      });
    } catch (_) {
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _failed = true;
        _results = const <AppUser>[];
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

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
                    l10n.clubDeclarePickPlayerSubtitle,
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
                    onChanged: (value) {
                      if (value.trim().isEmpty) _search('');
                    },
                  ),
                ],
              ),
            ),
            if (_loading)
              const Expanded(child: Center(child: CircularProgressIndicator()))
            else if (_failed)
              Expanded(
                child: Center(
                  child: ClubLoadFailure(
                    onRetry: () => _search(_searchController.text),
                  ),
                ),
              )
            else if (_results.isEmpty)
              Expanded(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      l10n.clubDeclarePickPlayerEmpty,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: AdColors.onSurfaceMuted),
                    ),
                  ),
                ),
              )
            else
              Expanded(
                child: ListView.separated(
                  itemCount: _results.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, index) {
                    final player = _results[index];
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
                              : player.nom.substring(0, 1).toUpperCase(),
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
