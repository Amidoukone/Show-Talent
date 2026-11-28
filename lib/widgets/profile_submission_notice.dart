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

/// État du dossier et action de soumission pour son titulaire.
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

  static bool isPendingSubmission(AppUser user) {
    if (!user.needsProfileSubmission) return false;
    return !user.shouldShowAdvancedSection ||
        (user.hasAdvancedProfile && user.isMvpProfileComplete);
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
    final user = widget.user;
    if (user.isMinorProfile ||
        user.profileVerified ||
        user.profileVerificationStatus == 'verified') {
      return const SizedBox.shrink();
    }
    final rejected = user.profileVerificationStatus == 'rejected';
    if (_submitted || user.isAwaitingProfileReview) {
      return ListTile(
        leading: const Icon(Icons.hourglass_top),
        title: Text(l10n.profileSubmissionDoneTitle),
        subtitle: Text(l10n.profileSubmissionDoneMessage),
      );
    }
    if (!user.needsProfileSubmission) {
      return const SizedBox.shrink();
    }
    final ready = ProfileSubmissionNotice.isPendingSubmission(user);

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
                  rejected
                      ? l10n.profileSubmissionRejectedTitle
                      : l10n.profileSubmissionNoticeTitle,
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
            rejected
                ? l10n.profileSubmissionRejectedBody
                : l10n.profileSubmissionNoticeBody,
            style: const TextStyle(
              color: AdColors.onSurfaceMuted,
              fontSize: 13,
            ),
          ),
          if (!ready) ...[
            const SizedBox(height: 8),
            Text(l10n.profileSubmissionIncomplete),
          ],
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton(
              onPressed: !ready || _submitting ? null : () => _submit(l10n),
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
