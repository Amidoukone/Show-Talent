import 'package:flutter/material.dart';

import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/club_link.dart';
import 'package:adfoot/screens/club_link_confirmation_screen.dart';
import 'package:adfoot/services/clubs/club_link_repository.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/widgets/club_load_failure.dart';

/// Signale au joueur qu'un club l'a déclaré, et ouvre l'écran de relecture.
///
/// Widget autonome, avec son propre flux, et qui ne rend rien quand il n'y a
/// rien : c'est ce qui permet de le poser en une ligne dans l'écran de profil
/// sans l'alourdir d'un abonnement supplémentaire à gérer.
///
/// Un flux et non une lecture au démarrage : la déclaration arrive pendant que
/// le joueur utilise l'application, sans qu'il ait rien fait, et une bannière
/// qui n'apparaît qu'au prochain lancement se remarque mal.
class ClubLinkPendingNotice extends StatefulWidget {
  const ClubLinkPendingNotice({
    required this.playerUid,
    this.repository,
    super.key,
  });

  final String playerUid;

  /// Injectable pour les tests ; le widget construit le sien par défaut.
  final ClubLinkRepository? repository;

  @override
  State<ClubLinkPendingNotice> createState() => _ClubLinkPendingNoticeState();
}

class _ClubLinkPendingNoticeState extends State<ClubLinkPendingNotice> {
  late final ClubLinkRepository _repository;
  late Stream<List<ClubLink>> _links;

  @override
  void initState() {
    super.initState();
    _repository = widget.repository ?? ClubLinkRepository();
    _links = _repository.watchPendingLinks(widget.playerUid);
  }

  @override
  void didUpdateWidget(covariant ClubLinkPendingNotice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playerUid != widget.playerUid) {
      _links = _repository.watchPendingLinks(widget.playerUid);
    }
  }

  Future<void> _open(ClubLink link) async {
    await Navigator.of(context).push(
      MaterialPageRoute<bool>(
        builder: (_) =>
            ClubLinkConfirmationScreen(link: link, repository: _repository),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return StreamBuilder<List<ClubLink>>(
      stream: _links,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return ClubLoadFailure(
            onRetry: () => setState(() {
              _links = _repository.watchPendingLinks(widget.playerUid);
            }),
          );
        }
        final links = snapshot.data ?? const <ClubLink>[];
        final pending = links
            .where((link) => link.status.awaitsPlayer)
            .toList(growable: false);

        // Rien à dire, rien à afficher. Pas de cadre vide ni de place
        // réservée : une bannière qui apparaît et disparaît fait bouger
        // l'écran, et c'est le genre de détail qui fait rater un bouton.
        if (pending.isEmpty) return const SizedBox.shrink();

        final link = pending.first;
        final clubName = link.clubName ?? l10n.clubLinkUnknownClub;

        return Container(
          margin: const EdgeInsets.only(bottom: 16),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: AdColors.surfaceCardAlt,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AdColors.accent.withValues(alpha: 0.4)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(
                    Icons.groups_rounded,
                    color: AdColors.accent,
                    size: 20,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      l10n.clubLinkPendingNoticeTitle(clubName),
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 15,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                l10n.clubLinkPendingNoticeBody,
                style: const TextStyle(
                  color: AdColors.onSurfaceMuted,
                  fontSize: 13,
                ),
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerLeft,
                child: FilledButton(
                  onPressed: () => _open(link),
                  child: Text(l10n.clubLinkPendingNoticeAction),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
