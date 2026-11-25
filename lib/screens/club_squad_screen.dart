import 'dart:async';

import 'package:flutter/material.dart';
import 'package:adfoot/widgets/club_load_failure.dart';

import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/club_link.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/screens/add_video.dart';
import 'package:adfoot/screens/club_player_declaration_screen.dart';
import 'package:adfoot/services/clubs/club_link_repository.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/theme/ad_tokens.dart';
import 'package:adfoot/widgets/ad_app_bar.dart';
import 'package:adfoot/widgets/ad_button.dart';
import 'package:adfoot/widgets/ad_state_panel.dart';

/// L'effectif qu'un club a déclaré, et le bouton pour en déclarer un de plus.
///
/// Un écran et non deux. Un formulaire de déclaration sans la liste déclare
/// dans le vide : le club ne voit pas ce qu'il a déjà saisi, ne sait pas qui
/// attend encore une confirmation, et finit par tenir sa propre liste à côté.
///
/// Tous les états sont affichés, départs compris. L'historique est ce qui
/// permet au club de répondre à « où est passé untel », et le masquer ne
/// gagnerait qu'une liste plus courte.
class ClubSquadScreen extends StatefulWidget {
  const ClubSquadScreen({required this.club, this.repository, super.key});

  final AppUser club;

  /// Injectable pour les tests ; l'écran construit le sien par défaut.
  final ClubLinkRepository? repository;

  @override
  State<ClubSquadScreen> createState() => _ClubSquadScreenState();
}

class _ClubSquadScreenState extends State<ClubSquadScreen> {
  late final ClubLinkRepository _repository;
  late Stream<List<ClubLink>> _squad;

  // Uniquement pour les rattachements confirmes : avant confirmation la
  // fiche n'est pas publiee, et fetchConfirmedPlayerName renverrait
  // simplement l'absence sans rien resoudre. Cache par uid pour ne lire
  // chaque profil public qu'une fois par ouverture de l'ecran.
  final Map<String, String?> _confirmedPlayerNames = {};
  final Set<String> _pendingNameLookups = {};

  @override
  void initState() {
    super.initState();
    _repository = widget.repository ?? ClubLinkRepository();
    _squad = _repository.watchClubSquad(widget.club.uid);
  }

  void _ensureConfirmedPlayerName(String playerUid) {
    if (_confirmedPlayerNames.containsKey(playerUid) ||
        _pendingNameLookups.contains(playerUid)) {
      return;
    }
    _pendingNameLookups.add(playerUid);
    unawaited(
      _repository.fetchConfirmedPlayerName(playerUid).then((name) {
        _pendingNameLookups.remove(playerUid);
        if (!mounted) return;
        setState(() => _confirmedPlayerNames[playerUid] = name);
      }),
    );
  }

  bool get _canDeclare => widget.club.clubEnrollment.activeAt(DateTime.now());

  Future<void> _declare() async {
    final declared = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => ClubPlayerDeclarationScreen(repository: _repository),
      ),
    );
    if (declared == true && mounted) setState(() {});
  }

  /// Ouvre le depot video sur un joueur confirme.
  ///
  /// Reserve aux rattachements confirmes, parce que le serveur les exige :
  /// deposer une video d'un joueur avant qu'il ait accepte d'etre dans ce club
  /// prendrait les choses a l'envers. Proposer le bouton quand meme ferait
  /// echouer l'appel apres le choix du fichier, soit au pire moment.
  Future<void> _addVideo(ClubLink link) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AddVideo(declaredPlayerUid: link.playerUid),
      ),
    );
  }

  String _statusLabel(ClubLinkStatus status, AppLocalizations l10n) {
    switch (status) {
      case ClubLinkStatus.declared:
        return l10n.clubSquadStatusDeclared;
      case ClubLinkStatus.confirmed:
        return l10n.clubSquadStatusConfirmed;
      case ClubLinkStatus.contested:
        return l10n.clubSquadStatusContested;
      case ClubLinkStatus.ended:
        return l10n.clubSquadStatusEnded;
      case ClubLinkStatus.unknown:
        return l10n.clubSquadStatusUnknown;
    }
  }

  Color _statusColor(ClubLinkStatus status) {
    switch (status) {
      case ClubLinkStatus.confirmed:
        return AdColors.brand;
      case ClubLinkStatus.declared:
        return AdColors.warning;
      case ClubLinkStatus.contested:
        return AdColors.error;
      case ClubLinkStatus.ended:
      case ClubLinkStatus.unknown:
        return AdColors.onSurfaceMuted;
    }
  }

  Widget _row(ClubLink link, AppLocalizations l10n) {
    final facts = link.status == ClubLinkStatus.confirmed
        ? link.confirmedFacts
        : link.declaredFacts;
    final positions = facts.positionCodes
        .map((position) => position.code)
        .join(' · ');

    // Le nom n'existe a cote de ce rattachement qu'une fois confirme : c'est
    // la confirmation qui publie la fiche (voir le commentaire plus bas).
    // Avant cela on ne montre que l'etat et les postes declares.
    String? confirmedName;
    if (link.status == ClubLinkStatus.confirmed) {
      _ensureConfirmedPlayerName(link.playerUid);
      confirmedName = _confirmedPlayerNames[link.playerUid];
    }
    final title =
        confirmedName ??
        (positions.isEmpty ? l10n.clubSquadNoPositions : positions);

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AdColors.surfaceCard,
        borderRadius: BorderRadius.circular(AdRadius.lg),
        border: Border.all(color: AdColors.cardHairline),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  // Avant confirmation ce document ne porte que
                  // l'identifiant, pas l'identite : la fiche du joueur n'est
                  // pas encore publiee, donc l'etat et les postes suffisent a
                  // reconnaitre une ligne qu'on vient de saisir. Une fois
                  // confirme, sa fiche est publique et confirmedName la
                  // relit.
                  title,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                if (confirmedName != null && positions.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    positions,
                    style: const TextStyle(
                      color: AdColors.onSurfaceMuted,
                      fontSize: 12,
                    ),
                  ),
                ],
                const SizedBox(height: 4),
                Text(
                  _statusLabel(link.status, l10n),
                  style: TextStyle(
                    color: _statusColor(link.status),
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (link.reviewRequired) ...[
                  const SizedBox(height: 4),
                  Text(
                    l10n.clubSquadReviewRequired,
                    style: const TextStyle(
                      color: AdColors.warning,
                      fontSize: 12,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (link.status == ClubLinkStatus.confirmed && _canDeclare)
            IconButton(
              icon: const Icon(Icons.videocam_outlined),
              color: AdColors.brand,
              tooltip: l10n.clubSquadAddVideoAction,
              onPressed: () => _addVideo(link),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return Scaffold(
      appBar: AdAppBar(title: l10n.clubSquadTitle, showBottomDivider: true),
      body: SafeArea(
        child: Column(
          children: [
            if (!_canDeclare)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.all(16),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: AdColors.surfaceCardAlt,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: AdColors.warning.withValues(alpha: 0.4),
                  ),
                ),
                child: Text(
                  widget.club.clubEnrollment.granted
                      ? l10n.clubSquadEnrollmentExpired
                      : l10n.clubSquadEnrollmentMissing,
                  style: const TextStyle(
                    color: AdColors.onSurfaceMuted,
                    fontSize: 13,
                  ),
                ),
              ),
            Expanded(
              child: StreamBuilder<List<ClubLink>>(
                stream: _squad,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return ClubLoadFailure(
                      onRetry: () => setState(() {
                        _squad = _repository.watchClubSquad(widget.club.uid);
                      }),
                    );
                  }
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return const Center(child: CircularProgressIndicator());
                  }

                  final squad = snapshot.data ?? const <ClubLink>[];
                  if (squad.isEmpty) {
                    return AdStatePanel.empty(
                      title: l10n.clubSquadEmptyTitle,
                      message: l10n.clubSquadEmptyMessage,
                    );
                  }

                  return ListView(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                    children: squad
                        .map((link) => _row(link, l10n))
                        .toList(growable: false),
                  );
                },
              ),
            ),
            if (_canDeclare)
              Padding(
                padding: const EdgeInsets.all(16),
                child: AdButton(
                  label: l10n.clubSquadDeclareAction,
                  leading: Icons.person_add_alt_1_outlined,
                  onPressed: _declare,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
