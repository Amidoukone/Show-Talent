import 'package:flutter/material.dart';

import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/club_link.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/services/clubs/club_link_repository.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/utils/country_codes.dart';
import 'package:adfoot/utils/football_vocabulary_labels.dart';
import 'package:adfoot/widgets/ad_app_bar.dart';
import 'package:adfoot/widgets/ad_button.dart';
import 'package:adfoot/widgets/ad_dialogs.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:adfoot/widgets/ad_profile_cards.dart';
import 'package:adfoot/widgets/country_picker_sheet.dart';

/// Le joueur relit ce que son club a déclaré, et l'accepte ou le conteste.
///
/// C'est l'écran qui supprime le double travail. Le club a saisi ce qu'il
/// connaît par cœur, et le joueur ne ressaisit rien : il confirme, ou il
/// corrige ce qui est faux. Lui demander de tout retaper reviendrait à
/// facturer deux fois la même saisie, au club puis à lui.
///
/// Confirmer vaut soumission du dossier côté serveur, donc ce geste publie la
/// fiche. Il n'y a pas de second bouton à trouver ensuite, et l'écran le dit.
///
/// Contester ne dépublie rien et ne supprime rien : l'état public est gelé et
/// Adfoot examine. Dépublier donnerait à un tiers le moyen de faire
/// disparaître une fiche en la contestant.
class ClubLinkConfirmationScreen extends StatefulWidget {
  const ClubLinkConfirmationScreen({
    required this.link,
    this.repository,
    super.key,
  });

  final ClubLink link;

  /// Injectable pour les tests ; l'écran construit le sien par défaut.
  final ClubLinkRepository? repository;

  @override
  State<ClubLinkConfirmationScreen> createState() =>
      _ClubLinkConfirmationScreenState();
}

class _ClubLinkConfirmationScreenState
    extends State<ClubLinkConfirmationScreen> {
  late final ClubLinkRepository _repository;
  late List<FootballPosition> _positions;
  late List<String> _nationalities;
  bool _busy = false;

  ClubLink get _link => widget.link;
  ClubLinkFacts get _declared => _link.declaredFacts;

  @override
  void initState() {
    super.initState();
    _repository = widget.repository ?? ClubLinkRepository();
    // Pré-remplir avec la déclaration du club, et non vide : l'écran demande
    // de relire, pas de ressaisir. Un formulaire vide ferait exactement le
    // travail que ce lot existe pour éviter.
    _positions = List<FootballPosition>.of(_declared.positionCodes);
    _nationalities = List<String>.of(_declared.nationalities);
  }

  /// Ce que le joueur a changé, et rien d'autre.
  ///
  /// Le serveur fusionne les corrections sur la déclaration, donc n'envoyer
  /// que les champs modifiés laisse le reste intact. Envoyer tout à l'identique
  /// marcherait aussi, mais le journal d'appels dirait une correction là où il
  /// n'y en a pas eu.
  Map<String, dynamic> _corrections() {
    final corrections = <String, dynamic>{};

    final positionsChanged =
        _positions.length != _declared.positionCodes.length ||
        !_positions.asMap().entries.every(
          (entry) =>
              _declared.positionCodes.elementAtOrNull(entry.key) == entry.value,
        );
    if (positionsChanged) {
      corrections['positionCodes'] = _positions
          .map((position) => position.code)
          .toList(growable: false);
    }

    final nationalitiesChanged =
        _nationalities.length != _declared.nationalities.length ||
        !_nationalities.asMap().entries.every(
          (entry) =>
              _declared.nationalities.elementAtOrNull(entry.key) == entry.value,
        );
    if (nationalitiesChanged) {
      corrections['nationalities'] = _nationalities;
    }

    return corrections;
  }

  void _togglePosition(FootballPosition position) {
    setState(() {
      if (_positions.contains(position)) {
        _positions.remove(position);
      } else if (_positions.length < FootballPosition.maxPerPlayer) {
        _positions.add(position);
      }
    });
  }

  Future<void> _addNationality() async {
    if (_nationalities.length >= 3) return;
    final code = await showCountryPicker(context, excluded: _nationalities);
    if (code == null || !mounted) return;
    setState(() => _nationalities.add(code));
  }

  Future<void> _confirm(AppLocalizations l10n) async {
    setState(() => _busy = true);
    try {
      final response = await _repository.confirm(
        linkId: _link.id,
        corrections: _corrections(),
      );
      if (!mounted) return;
      if (response.success) {
        AdFeedback.success(l10n.clubLinkConfirmedTitle, response.message);
        Navigator.of(context).pop(true);
        return;
      }
      AdFeedback.error(l10n.clubLinkActionFailedTitle, response.message);
    } catch (_) {
      if (mounted) {
        AdFeedback.error(
          l10n.clubLinkActionFailedTitle,
          l10n.clubActionUnavailable,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _contest(AppLocalizations l10n) async {
    final reason = await _askContestReason(l10n);
    if (reason == null || !mounted) return;

    setState(() => _busy = true);
    try {
      final response = await _repository.contest(
        linkId: _link.id,
        reason: reason,
      );
      if (!mounted) return;
      if (response.success) {
        AdFeedback.info(l10n.clubLinkContestedTitle, response.message);
        Navigator.of(context).pop(true);
        return;
      }
      AdFeedback.error(l10n.clubLinkActionFailedTitle, response.message);
    } catch (_) {
      if (mounted) {
        AdFeedback.error(
          l10n.clubLinkActionFailedTitle,
          l10n.clubActionUnavailable,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Demande le motif, par le helper du systeme de design.
  ///
  /// `showDialog` est interdit hors de ad_dialogs.dart par un garde-fou, et
  /// c'est ce qui tient la coherence visuelle du produit : le helper
  /// manquait, il a ete ajoute la plutot que contourne ici.
  Future<String?> _askContestReason(AppLocalizations l10n) {
    return AdDialogs.promptForReason(
      context: context,
      title: l10n.clubLinkContestDialogTitle,
      message: l10n.clubLinkContestDialogBody,
      fieldLabel: l10n.clubLinkContestReasonLabel,
      confirmLabel: l10n.clubLinkContestAction,
      cancelLabel: l10n.commonCancel,
    );
  }

  Widget _declaredRow(String label, String? value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 120,
            child: Text(
              label,
              style: const TextStyle(
                color: AdColors.onSurfaceMuted,
                fontSize: 13,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value == null || value.isEmpty
                  ? AppLocalizations.of(context)!.clubLinkFieldNotDeclared
                  : value,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final clubName = _link.clubName ?? l10n.clubLinkUnknownClub;

    return Scaffold(
      appBar: AdAppBar(
        title: l10n.clubLinkConfirmationTitle,
        showBottomDivider: true,
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            AdSectionCard(
              title: l10n.clubLinkDeclaredByTitle(clubName),
              subtitle: l10n.clubLinkDeclaredBySubtitle,
              icon: Icons.groups_rounded,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _declaredRow(
                    l10n.profilePositionsLabel,
                    _declared.positionCodes
                        .map((position) => position.label(l10n))
                        .join(' · '),
                  ),
                  _declaredRow(
                    l10n.profileNationalitiesLabel,
                    _declared.nationalities.map(countryLabel).join(' · '),
                  ),
                  _declaredRow(
                    l10n.profileStrongFootLabel,
                    _declared.strongFoot?.label(l10n),
                  ),
                  _declaredRow(
                    l10n.profileHeightLabel,
                    _declared.heightCm == null
                        ? null
                        : '${_declared.heightCm} cm',
                  ),
                  _declaredRow(
                    l10n.profileWeightLabel,
                    _declared.weightKg == null
                        ? null
                        : '${_declared.weightKg} kg',
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            AdSectionCard(
              title: l10n.clubLinkCorrectTitle,
              subtitle: l10n.clubLinkCorrectSubtitle,
              icon: Icons.edit_outlined,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.profilePositionsLabel,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: FootballPosition.values.map((position) {
                      final selected = _positions.contains(position);
                      return FilterChip(
                        label: Text(position.label(l10n)),
                        selected: selected,
                        onSelected: _busy
                            ? null
                            : (_) => _togglePosition(position),
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    l10n.profileNationalitiesLabel,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ..._nationalities.map(
                        (code) => InputChip(
                          label: Text(countryLabel(code)),
                          onDeleted: _busy
                              ? null
                              : () =>
                                    setState(() => _nationalities.remove(code)),
                        ),
                      ),
                      if (_nationalities.length < 3)
                        ActionChip(
                          avatar: const Icon(Icons.add, size: 18),
                          label: Text(l10n.clubLinkAddNationality),
                          onPressed: _busy ? null : _addNationality,
                        ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Text(
                    l10n.clubLinkOtherFieldsNotice,
                    style: const TextStyle(
                      color: AdColors.onSurfaceMuted,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 24),
            AdButton(
              label: l10n.clubLinkConfirmAction,
              onPressed: _busy ? null : () => _confirm(l10n),
              loading: _busy,
            ),
            const SizedBox(height: 8),
            Text(
              l10n.clubLinkConfirmNotice,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: AdColors.onSurfaceMuted,
                fontSize: 13,
              ),
            ),
            const SizedBox(height: 20),
            TextButton(
              onPressed: _busy ? null : () => _contest(l10n),
              child: Text(l10n.clubLinkContestAction),
            ),
          ],
        ),
      ),
    );
  }
}
