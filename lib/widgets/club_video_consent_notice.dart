import 'package:flutter/material.dart';

import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/services/clubs/club_link_repository.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/widgets/ad_dialogs.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:adfoot/widgets/club_load_failure.dart';
import 'package:adfoot/screens/club_video_preview_screen.dart';
import 'package:adfoot/models/video.dart';

/// Demande au joueur s'il accepte la publication d'une vidéo de son club.
///
/// Une vidéo déposée par un club ne vaut pas consentement du joueur, et c'est
/// écrit au point 7 du document stratégique. Sans cette demande, l'intéressé
/// découvrirait sur sa propre fiche une séquence qu'il n'a jamais vue.
///
/// Accepter ne publie pas : cela débloque la modération, qui reste la décision
/// d'Adfoot. Deux portes, et aucune ne remplace l'autre, ce que le texte dit
/// plutôt que de laisser croire que la vidéo part en ligne au premier appui.
///
/// Refuser ne supprime pas la vidéo. Son refus suffit à ce que rien ne soit
/// publié, et supprimer lui donnerait le moyen d'effacer une pièce d'un litige
/// en cours.
class ClubVideoConsentNotice extends StatefulWidget {
  const ClubVideoConsentNotice({
    required this.playerUid,
    this.repository,
    super.key,
  });

  final String playerUid;

  /// Injectable pour les tests ; le widget construit le sien par défaut.
  final ClubLinkRepository? repository;

  @override
  State<ClubVideoConsentNotice> createState() => _ClubVideoConsentNoticeState();
}

class _ClubVideoConsentNoticeState extends State<ClubVideoConsentNotice> {
  late final ClubLinkRepository _repository;
  late Stream<List<Map<String, dynamic>>> _pending;
  final Set<String> _previewed = <String>{};
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _repository = widget.repository ?? ClubLinkRepository();
    _pending = _repository.watchVideosAwaitingConsent(widget.playerUid);
  }

  @override
  void didUpdateWidget(covariant ClubVideoConsentNotice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playerUid != widget.playerUid) {
      _previewed.clear();
      _pending = _repository.watchVideosAwaitingConsent(widget.playerUid);
    }
  }

  Future<void> _respond(
    String videoId,
    bool accepted,
    AppLocalizations l10n,
  ) async {
    if (!accepted) {
      final confirmed = await AdDialogs.confirm(
        context: context,
        title: l10n.clubVideoRefuseConfirmTitle,
        message: l10n.clubVideoRefuseConfirmMessage,
        confirmLabel: l10n.clubVideoRefuseAction,
        cancelLabel: l10n.commonCancel,
        danger: true,
      );
      if (!confirmed || !mounted) return;
    }

    setState(() => _busy = true);
    try {
      final response = await _repository.respondToClubVideo(
        videoId: videoId,
        accepted: accepted,
      );
      if (!mounted) return;
      if (response.success) {
        if (accepted) {
          AdFeedback.success(l10n.clubVideoAcceptedTitle, response.message);
        } else {
          AdFeedback.info(l10n.clubVideoRefusedTitle, response.message);
        }
        return;
      }
      AdFeedback.error(l10n.clubVideoActionFailedTitle, response.message);
    } catch (_) {
      if (mounted) {
        AdFeedback.error(
          l10n.clubVideoActionFailedTitle,
          l10n.clubActionUnavailable,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return StreamBuilder<List<Map<String, dynamic>>>(
      stream: _pending,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return ClubLoadFailure(
            onRetry: () => setState(() {
              _pending = _repository.watchVideosAwaitingConsent(
                widget.playerUid,
              );
            }),
          );
        }
        final pending = snapshot.data ?? const <Map<String, dynamic>>[];
        // Rien à demander, rien à afficher : pas de cadre vide qui ferait
        // bouger l'écran.
        if (pending.isEmpty) return const SizedBox.shrink();

        final video = pending.first;
        final videoId = video['id']?.toString() ?? '';
        final canPreview =
            video['optimized'] == true && video['finalizedAt'] != null;
        if (videoId.isEmpty) return const SizedBox.shrink();

        return Container(
          margin: const EdgeInsets.only(bottom: 16),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: AdColors.surfaceCardAlt,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AdColors.info.withValues(alpha: 0.4)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(
                    Icons.videocam_outlined,
                    color: AdColors.info,
                    size: 20,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      pending.length == 1
                          ? l10n.clubVideoConsentTitle
                          : l10n.clubVideoConsentTitleMany(pending.length),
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
                l10n.clubVideoConsentBody,
                style: const TextStyle(
                  color: AdColors.onSurfaceMuted,
                  fontSize: 13,
                ),
              ),
              if (!canPreview) ...[
                const SizedBox(height: 8),
                Text(l10n.clubVideoPreviewUnavailable),
              ],
              const SizedBox(height: 12),
              OutlinedButton.icon(
                icon: const Icon(Icons.play_circle_outline),
                label: Text(l10n.clubVideoPreviewAction),
                onPressed: _busy || !canPreview
                    ? null
                    : () async {
                        final watched = await Navigator.of(context).push<bool>(
                          MaterialPageRoute<bool>(
                            builder: (_) => ClubVideoPreviewScreen(
                              video: Video.fromMap(video),
                            ),
                          ),
                        );
                        if (watched == true && mounted) {
                          setState(() => _previewed.add(videoId));
                        }
                      },
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  FilledButton(
                    onPressed:
                        _busy || !canPreview || !_previewed.contains(videoId)
                        ? null
                        : () => _respond(videoId, true, l10n),
                    child: Text(l10n.clubVideoAcceptAction),
                  ),
                  const SizedBox(width: 12),
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => _respond(videoId, false, l10n),
                    child: Text(l10n.clubVideoRefuseAction),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
