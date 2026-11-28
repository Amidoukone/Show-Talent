import 'package:flutter/material.dart';

import '../l10n/generated/app_localizations.dart';
import '../models/event.dart';
import '../models/offre.dart';
import '../theme/ad_colors.dart';
import '../theme/ad_tokens.dart';

class AdOpportunityStatusBadge extends StatelessWidget {
  const AdOpportunityStatusBadge.event({super.key, required this.status})
    : _isEvent = true;

  const AdOpportunityStatusBadge.offer({super.key, required this.status})
    : _isEvent = false;

  final String status;
  final bool _isEvent;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final scheme = Theme.of(context).colorScheme;
    final normalized = _isEvent
        ? Event.normalizeStatus(status)
        : Offre.normalizeStatus(status);
    final (label, color, opacity) = _isEvent
        ? switch (normalized) {
            'ouvert' => (l10n.eventStatusOpenLabel, scheme.primary, 0.15),
            'ferme' => (l10n.eventStatusClosedLabel, AdColors.error, 0.15),
            'archive' => (
              l10n.eventStatusArchivedLabel,
              AdColors.onSurfaceMuted,
              0.15,
            ),
            'brouillon' => (l10n.eventStatusDraftLabel, AdColors.warning, 0.18),
            _ => (normalized, scheme.secondary, 0.15),
          }
        : switch (normalized) {
            'ouverte' => (l10n.offreStatusOpenLabel, scheme.primary, 0.14),
            'fermee' => (l10n.offreStatusClosedLabel, AdColors.error, 0.14),
            'archivee' => (
              l10n.offreStatusArchivedLabel,
              AdColors.onSurfaceMuted,
              0.14,
            ),
            'brouillon' => (l10n.offreStatusDraftLabel, AdColors.warning, 0.18),
            _ => (normalized, scheme.secondary, 0.14),
          };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: opacity),
        borderRadius: BorderRadius.circular(AdRadius.pill),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 6),
          Text(
            label,
            style: TextStyle(
              fontWeight: FontWeight.w800,
              fontSize: 12,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}
