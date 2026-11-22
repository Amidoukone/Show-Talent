import 'package:flutter/material.dart';

import '../theme/ad_colors.dart';
import '../theme/ad_tokens.dart';
import 'ad_surface_card.dart';

class AdStatePanel extends StatelessWidget {
  const AdStatePanel({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
    this.action,
  });

  // The literal defaults below are unreachable in production: every one of
  // the ~17 call sites across the app explicitly overrides both `title` and
  // `message` with a localized (`l10n.xxx`) string -- verified by grep, not
  // assumed. Left as plain literals rather than localized, same call as the
  // dead `VideoUiStrings` members: nothing renders them, so there is nothing
  // to translate. If a future caller ever omits title/message, revisit this.
  const AdStatePanel.loading({
    super.key,
    this.title = 'Chargement en cours',
    this.message = 'Veuillez patienter quelques secondes.',
  }) : icon = Icons.hourglass_top_rounded,
       action = null;

  const AdStatePanel.empty({
    super.key,
    this.title = 'Aucun élément disponible',
    this.message = 'Aucun contenu n’est disponible pour le moment.',
    this.action,
  }) : icon = Icons.inbox_outlined;

  const AdStatePanel.error({
    super.key,
    this.title = 'Impossible de charger les données',
    this.message = 'Réessayez dans quelques instants.',
    this.action,
  }) : icon = Icons.error_outline_rounded;

  final IconData icon;
  final String title;
  final String message;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;

    return AdSurfaceCard(
      padding: const EdgeInsets.all(AdSpacing.xl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 54,
            height: 54,
            decoration: BoxDecoration(
              color: AdColors.brand.withValues(alpha: 0.12),
              shape: BoxShape.circle,
              border: Border.all(
                color: AdColors.brand.withValues(alpha: 0.28),
              ),
            ),
            child: Icon(icon, color: AdColors.brand, size: 25),
          ),
          const SizedBox(height: AdSpacing.md),
          Text(
            title,
            textAlign: TextAlign.center,
            style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: AdSpacing.xs),
          Text(
            message,
            textAlign: TextAlign.center,
            style: textTheme.bodyMedium?.copyWith(
              color: AdColors.onSurfaceMuted,
              fontWeight: FontWeight.w500,
              height: 1.4,
            ),
          ),
          if (action != null) ...[
            const SizedBox(height: AdSpacing.lg),
            action!,
          ],
        ],
      ),
    );
  }
}
