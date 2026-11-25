import 'package:flutter/material.dart';

import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/app_logger.dart';
import 'package:adfoot/services/users/user_repository.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/widgets/ad_feedback.dart';

/// Le geste de soumission, isolé du dépôt qui le porte.
///
/// Une couture plus étroite qu'un dépôt injecté comme chez
/// [ClubLinkPendingNotice] : cette bannière n'a besoin que d'un appel, et
/// construire un `UserRepository` dans un test exige un Firebase initialisé
/// pour un objet dont on n'utiliserait qu'une méthode.
typedef ProfileSubmissionSubmit = Future<void> Function({required String uid});

/// Le geste qui publie la fiche de son titulaire, là où son absence se voit.
///
/// Sans lui, le lot L2 est une porte sans poignée. La projection publique
/// refuse de projeter un profil majeur sans `profileSubmittedAt`, donc la
/// fiche n'est ni listée dans l'annuaire, ni consultable par son identifiant,
/// ni joignable par messagerie, puisque `canReceiveMessages()` exige
/// justement l'existence de cette projection. Or le seul chemin qui écrivait
/// cette date était la confirmation d'une déclaration de club : un joueur que
/// personne n'a déclaré, un club, un recruteur ou un agent restaient donc
/// invisibles sans aucun moyen de l'être moins.
///
/// Ne rend rien quand il n'y a rien à demander, comme [ClubLinkPendingNotice]
/// à côté : dossier déjà soumis, profil vérifié, ou fiche de mineur, dont la
/// publication relève d'une décision d'administration et pas d'une soumission.
class ProfileSubmissionNotice extends StatefulWidget {
  const ProfileSubmissionNotice({
    required this.user,
    this.submit,
    this.onSubmitted,
    super.key,
  });

  final AppUser user;

  /// Injectable pour les tests ; le widget appelle le dépôt par défaut.
  final ProfileSubmissionSubmit? submit;

  /// Appelé après une soumission acceptée, pour que l'écran se rafraîchisse.
  final Future<void> Function()? onSubmitted;

  /// Si cette fiche attend encore la décision de publication de son titulaire.
  ///
  /// Un profil vérifié est traité comme soumis par la projection, parce que
  /// l'administration a tranché, ce qui vaut mieux qu'une soumission ; lui
  /// réclamer le geste serait lui demander de prouver ce qui est déjà prouvé.
  ///
  /// Pour joueur/club/recruteur/agent, exige en plus [AppUser.hasAdvancedProfile] :
  /// sans ce garde-fou, le bouton publiait une fiche ne portant que ce que
  /// l'inscription pose elle-même (le nom, la date de naissance) — rien qu'un
  /// recruteur puisse lire — et affichait quand même « Profil avancé » dès
  /// qu'un seul fait professionnel suivait, sans qu'aucune information reelle
  /// n'ait jamais ete requise avant publication. `shouldShowAdvancedSection`
  /// borne l'exigence aux roles ou la notion existe : un compte « fan », qui
  /// n'en a pas, garde le comportement d'avant.
  static bool isPendingSubmission(AppUser user) {
    if (user.isMinorProfile) return false;
    if (user.profileSubmittedAt != null) return false;
    if (user.profileVerified) return false;
    if (user.shouldShowAdvancedSection && !user.hasAdvancedProfile) {
      return false;
    }
    final status = user.profileVerificationStatus.trim().toLowerCase();
    return status != 'verified' && status != 'pending';
  }

  @override
  State<ProfileSubmissionNotice> createState() =>
      _ProfileSubmissionNoticeState();
}

class _ProfileSubmissionNoticeState extends State<ProfileSubmissionNotice> {
  bool _submitting = false;
  bool _submitted = false;

  /// Construit tard, et seulement si le geste est fait : le dépôt touche
  /// Firestore et Functions des sa construction, et cette bannière ne
  /// s'affiche souvent pour rien.
  ProfileSubmissionSubmit get _submitAction =>
      widget.submit ?? UserRepository().submitProfileForReview;

  Future<void> _submit(AppLocalizations l10n) async {
    setState(() => _submitting = true);
    try {
      await _submitAction(uid: widget.user.uid);
      if (!mounted) return;
      setState(() => _submitted = true);
      AdFeedback.success(
        l10n.profileSubmissionDoneTitle,
        l10n.profileSubmissionDoneMessage,
      );
      try {
        await widget.onSubmitted?.call();
      } catch (refreshError, refreshStack) {
        AppLogger.warning(
          'post-submit profile refresh failed: $refreshError',
          source: 'ProfileSubmissionNotice._submit',
          error: refreshError,
          stackTrace: refreshStack,
        );
      }
    } catch (error, stackTrace) {
      AppLogger.warning(
        'submitProfileForReview failed: $error',
        source: 'ProfileSubmissionNotice._submit',
        error: error,
        stackTrace: stackTrace,
      );
      if (!mounted) return;
      AdFeedback.error(
        l10n.profileSubmissionFailedTitle,
        l10n.profileSubmissionFailedMessage,
      );
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    if (_submitted ||
        !ProfileSubmissionNotice.isPendingSubmission(widget.user)) {
      return const SizedBox.shrink();
    }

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
              const Icon(Icons.send_rounded, color: AdColors.accent, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l10n.profileSubmissionNoticeTitle,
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
            l10n.profileSubmissionNoticeBody,
            style: const TextStyle(
              color: AdColors.onSurfaceMuted,
              fontSize: 13,
            ),
          ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton(
              onPressed: _submitting ? null : () => _submit(l10n),
              child: Text(
                _submitting
                    ? l10n.profileSubmissionSendingAction
                    : l10n.profileSubmissionNoticeAction,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
