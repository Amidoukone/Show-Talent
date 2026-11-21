import 'package:flutter/material.dart';
import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/club_link.dart';
import 'package:adfoot/services/clubs/club_link_repository.dart';
import 'package:adfoot/widgets/ad_dialogs.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:adfoot/widgets/club_load_failure.dart';

class ClubActiveLinkNotice extends StatefulWidget {
  const ClubActiveLinkNotice({
    required this.playerUid,
    this.repository,
    super.key,
  });
  final String playerUid;
  final ClubLinkRepository? repository;

  @override
  State<ClubActiveLinkNotice> createState() => _ClubActiveLinkNoticeState();
}

class _ClubActiveLinkNoticeState extends State<ClubActiveLinkNotice> {
  late final ClubLinkRepository _repository;
  late Stream<ClubLink?> _active;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _repository = widget.repository ?? ClubLinkRepository();
    _active = _repository.watchActiveLink(widget.playerUid);
  }

  @override
  void didUpdateWidget(covariant ClubActiveLinkNotice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playerUid != widget.playerUid) {
      _active = _repository.watchActiveLink(widget.playerUid);
    }
  }

  Future<void> _leave(ClubLink link) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await AdDialogs.confirm(
      context: context,
      title: l10n.clubLeaveConfirmTitle,
      message: l10n.clubLeaveConfirmBody,
      confirmLabel: l10n.clubLeaveAction,
      cancelLabel: l10n.commonCancel,
      danger: true,
    );
    if (!confirmed || !mounted) return;
    setState(() => _busy = true);
    try {
      final response = await _repository.end(linkId: link.id);
      if (!mounted) return;
      if (response.success) {
        AdFeedback.success(l10n.clubActiveAffiliation, l10n.clubLeaveDone);
      } else {
        AdFeedback.error(l10n.clubLinkActionFailedTitle, response.message);
      }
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

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return StreamBuilder<ClubLink?>(
      stream: _active,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return ClubLoadFailure(
            onRetry: () => setState(() {
              _active = _repository.watchActiveLink(widget.playerUid);
            }),
          );
        }
        final link = snapshot.data;
        if (link == null) return const SizedBox.shrink();
        return Card(
          child: ListTile(
            title: Text(link.clubName ?? l10n.clubLinkUnknownClub),
            subtitle: Text(l10n.clubActiveAffiliation),
            trailing: TextButton(
              onPressed: _busy ? null : () => _leave(link),
              child: Text(l10n.clubLeaveAction),
            ),
          ),
        );
      },
    );
  }
}
