import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../controller/profile_controller.dart';
import '../../l10n/generated/app_localizations.dart';
import '../../models/contract_status_proof.dart';
import '../../models/football_vocabulary.dart';
import '../../models/user.dart';
import '../../theme/ad_colors.dart';
import '../../utils/football_vocabulary_labels.dart';
import '../ad_button.dart';

/// Ce que le joueur doit savoir sur son statut contractuel, là où il le
/// choisit.
///
/// Le statut saisi ici n'est pas publié tant qu'une pièce ne l'a pas justifié,
/// et un formulaire qui enregistre sans le dire laisse le joueur croire que sa
/// fiche annonce « libre » à tous les clubs. Ce panneau dit la règle, l'état de
/// la pièce, et ouvre le dépôt.
///
/// Il n'apparaît que sur son propre profil : c'est une information d'auteur,
/// pas une information de fiche. Un recruteur, lui, ne voit le statut que
/// lorsqu'il est vérifié, et ne voit rien d'autre sinon.
class ContractStatusProofPanel extends StatefulWidget {
  const ContractStatusProofPanel({
    super.key,
    required this.user,
    required this.profileController,
    required this.selectedStatus,
    required this.selectedEndDate,
  });

  final AppUser user;
  final ProfileController profileController;

  /// Le statut choisi dans le formulaire, pas celui enregistré.
  ///
  /// C'est celui-là qui compte pour l'affichage : un joueur qui vient de
  /// passer de « sous contrat » à « libre » doit lire tout de suite que sa
  /// pièce précédente ne couvre pas ce nouveau choix.
  final ContractStatus? selectedStatus;
  final DateTime? selectedEndDate;

  @override
  State<ContractStatusProofPanel> createState() =>
      _ContractStatusProofPanelState();
}

class _ContractStatusProofPanelState extends State<ContractStatusProofPanel> {
  bool _sending = false;

  Future<void> _pickAndSubmit() async {
    final picked = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const ['pdf', 'jpg', 'jpeg', 'png'],
    );
    final path = picked?.path;
    if (!mounted || path == null || path.isEmpty) return;

    setState(() => _sending = true);
    try {
      await widget.profileController.submitContractStatusProof(
        widget.user.uid,
        path,
      );
    } on ProfileAccessRevokedException {
      return;
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  // Meme normalisation UTC que ContractStatusProof._sameUtcCalendarDate :
  // sans elle, cette date affichee peut diverger de celle que le serveur et
  // le reste de l'ecran comparent pour decider ce qui est publie.
  String _formatDate(DateTime date) {
    final utc = date.toUtc();
    return '${utc.day.toString().padLeft(2, '0')}/'
        '${utc.month.toString().padLeft(2, '0')}/'
        '${utc.year}';
  }

  @override
  Widget build(BuildContext context) {
    return GetBuilder<ProfileController>(
      init: widget.profileController,
      global: false,
      builder: (controller) => _buildContent(context, controller),
    );
  }

  Widget _buildContent(
    BuildContext context,
    ProfileController profileController,
  ) {
    final l10n = AppLocalizations.of(context)!;
    final liveUser = profileController.user;
    final proof = (liveUser != null && liveUser.uid == widget.user.uid)
        ? liveUser.contractStatusProof
        : widget.user.contractStatusProof;
    final covers = proof.covers(widget.selectedStatus, widget.selectedEndDate);

    final String stateLabel;
    final lines = <String>[];
    IconData icon;
    Color tone;

    if (covers) {
      stateLabel = l10n.contractProofApprovedLabel;
      icon = Icons.verified_outlined;
      tone = AdColors.success;
      final reviewedAt = proof.reviewedAt;
      if (reviewedAt != null) {
        lines.add(l10n.contractProofReviewedOnMessage(_formatDate(reviewedAt)));
      }
    } else if (proof.approved) {
      // La pièce est bien approuvée, mais pour un autre statut que celui qui
      // est choisi maintenant. Sans cette distinction, le joueur lirait
      // « vérifié » et sa fiche n'afficherait rien.
      stateLabel = l10n.contractProofStaleLabel;
      icon = Icons.change_circle_outlined;
      tone = AdColors.warning;
      final approved = proof.approvedContractStatus;
      if (approved != null) {
        lines.add(l10n.contractProofStaleMessage(approved.label(l10n)));
      }
    } else if (proof.awaitingReview) {
      stateLabel = l10n.contractProofPendingLabel;
      icon = Icons.hourglass_empty_rounded;
      tone = AdColors.brand;
      final submittedAt = proof.submittedAt;
      if (submittedAt != null) {
        lines.add(
          l10n.contractProofSubmittedOnMessage(_formatDate(submittedAt)),
        );
      }
    } else if (proof.status == ContractProofStatus.rejected) {
      stateLabel = l10n.contractProofRejectedLabel;
      icon = Icons.report_outlined;
      tone = AdColors.error;
      final reviewedAt = proof.reviewedAt;
      if (reviewedAt != null) {
        lines.add(l10n.contractProofReviewedOnMessage(_formatDate(reviewedAt)));
      }
      final note = proof.reviewNote;
      if (note != null) lines.add(note);
    } else {
      stateLabel = l10n.contractProofNoneLabel;
      icon = Icons.description_outlined;
      tone = AdColors.onSurfaceMuted;
    }

    final action = covers
        ? null
        : (proof.submitted
              ? l10n.contractProofReplaceAction
              : l10n.contractProofSubmitAction);

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AdColors.surfaceCardAlt,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AdColors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 20, color: tone),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l10n.contractProofTitle,
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 14,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            stateLabel,
            style: TextStyle(
              color: tone,
              fontWeight: FontWeight.w600,
              fontSize: 13,
            ),
          ),
          for (final line in lines) ...[
            const SizedBox(height: 4),
            Text(
              line,
              style: const TextStyle(
                color: AdColors.onSurfaceMuted,
                fontSize: 13,
              ),
            ),
          ],
          const SizedBox(height: 10),
          Text(
            l10n.contractProofRule,
            style: const TextStyle(
              color: AdColors.onSurfaceMuted,
              fontSize: 13,
              height: 1.35,
            ),
          ),
          if (action != null) ...[
            const SizedBox(height: 6),
            Text(
              l10n.contractProofAcceptedFormats,
              style: const TextStyle(
                color: AdColors.onSurfaceMuted,
                fontSize: 12,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              l10n.contractProofPrivacyNote,
              style: const TextStyle(
                color: AdColors.onSurfaceMuted,
                fontSize: 12,
              ),
            ),
            const SizedBox(height: 12),
            AdButton(
              leading: Icons.upload_file_outlined,
              loading: _sending,
              label: _sending ? l10n.contractProofSendingAction : action,
              onPressed: _sending ? null : _pickAndSubmit,
            ),
          ],
        ],
      ),
    );
  }
}
