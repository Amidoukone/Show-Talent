import 'package:flutter/material.dart';

import '../theme/ad_colors.dart';
import '../theme/ad_tokens.dart';

/// Shared titled-card shell used across the profile view and edit screens.
/// Consolidates three previously-divergent local implementations (different
/// radii, and edit screens reading unset Theme.colorScheme fields that fell
/// back to Flutter's generic Material defaults instead of the app palette).
class AdSectionCard extends StatelessWidget {
  final String title;
  final String? subtitle;
  final IconData icon;
  final Widget child;
  final Widget? trailing;

  const AdSectionCard({
    super.key,
    required this.title,
    this.subtitle,
    required this.icon,
    required this.child,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final borderRadius = BorderRadius.circular(AdRadius.lg);
    return Container(
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[AdColors.surfaceCard, Color(0xFF161B22)],
        ),
        borderRadius: borderRadius,
        border: Border.all(color: Colors.white.withValues(alpha: 0.065)),
      ),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: borderRadius,
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.all(AdSpacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: AdColors.brand.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(AdRadius.sm),
                      border: Border.all(
                        color: AdColors.brand.withValues(alpha: 0.22),
                      ),
                    ),
                    child: Icon(icon, color: AdColors.brand, size: 18),
                  ),
                  const SizedBox(width: AdSpacing.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall
                              ?.copyWith(fontWeight: FontWeight.w800),
                        ),
                        if (subtitle != null) ...[
                          const SizedBox(height: 3),
                          Text(
                            subtitle!,
                            style: const TextStyle(
                              color: AdColors.onSurfaceMuted,
                              fontSize: 12,
                              height: 1.35,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (trailing != null) ...[
                    const SizedBox(width: AdSpacing.xs),
                    trailing!,
                  ],
                ],
              ),
              const SizedBox(height: AdSpacing.sm),
              child,
            ],
          ),
        ),
      ),
    );
  }
}

/// Header block for profile edit screens (mirrors the neutral dark-card
/// language of the profile view's own header instead of a jarring solid
/// brand-color block).
class AdFormHeaderCard extends StatelessWidget {
  final String title;
  final String subtitle;
  final IconData icon;

  const AdFormHeaderCard({
    super.key,
    required this.title,
    required this.subtitle,
    required this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AdSpacing.md),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[
            AdColors.brand.withValues(alpha: 0.08),
            AdColors.surfaceCard,
          ],
        ),
        borderRadius: BorderRadius.circular(AdRadius.lg),
        border: Border.all(color: AdColors.brand.withValues(alpha: 0.22)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 44,
            height: 44,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: AdColors.brand.withValues(alpha: 0.14),
              border: Border.all(color: AdColors.brand.withValues(alpha: 0.3)),
            ),
            child: Icon(icon, color: AdColors.brand, size: 22),
          ),
          const SizedBox(width: AdSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  subtitle,
                  style: const TextStyle(
                    color: AdColors.onSurfaceMuted,
                    height: 1.38,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
