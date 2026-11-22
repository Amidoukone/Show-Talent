import 'package:flutter/material.dart';

import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/theme/ad_tokens.dart';
import 'package:adfoot/utils/country_codes.dart';
import 'package:adfoot/utils/football_vocabulary_labels.dart';
import 'package:adfoot/widgets/ad_avatar.dart';

/// Compact scout-facing summary of a player, built only from public profile
/// fields and their explicit trust/availability state.
class AdTalentResultCard extends StatelessWidget {
  const AdTalentResultCard({
    super.key,
    required this.user,
    required this.l10n,
    required this.onTap,
    this.trailing,
    this.footer,
  });

  final AppUser user;
  final AppLocalizations l10n;
  final VoidCallback onTap;
  final Widget? trailing;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final football = user.football;
    final photoUrl = user.photoProfil.trim();
    final positions = football.positions
        .map((position) => position.label(l10n))
        .join(' · ');
    final nationalities = football.nationalities
        .take(2)
        .map(countryLabel)
        .join(' · ');
    final clubName = football.currentClubName?.trim();

    return Card(
      margin: const EdgeInsets.only(bottom: AdSpacing.sm),
      color: AdColors.surfaceCard,
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AdRadius.lg),
        side: BorderSide(color: Colors.white.withValues(alpha: 0.065)),
      ),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(AdSpacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    padding: const EdgeInsets.all(2),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: user.openToOpportunities == true
                            ? AdColors.brand.withValues(alpha: 0.55)
                            : AdColors.divider,
                        width: 1.4,
                      ),
                    ),
                    child: AdAvatar(
                      radius: 26,
                      backgroundColor: AdColors.surfaceCardAlt,
                      photoUrl: photoUrl.startsWith('http') ? photoUrl : '',
                      fallback: const Icon(
                        Icons.person_outline_rounded,
                        color: AdColors.onSurfaceMuted,
                      ),
                    ),
                  ),
                  const SizedBox(width: AdSpacing.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                user.nom,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.titleSmall
                                    ?.copyWith(fontWeight: FontWeight.w800),
                              ),
                            ),
                            if (user.isProfileTrusted) ...[
                              const SizedBox(width: AdSpacing.xs),
                              Tooltip(
                                message: user.profileTrustLabel,
                                child: const Icon(
                                  Icons.verified_rounded,
                                  color: AdColors.info,
                                  size: 18,
                                ),
                              ),
                            ],
                          ],
                        ),
                        if (positions.isNotEmpty) ...[
                          const SizedBox(height: 5),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 9,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: AdColors.brand.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(
                                AdRadius.pill,
                              ),
                              border: Border.all(
                                color: AdColors.brand.withValues(alpha: 0.28),
                              ),
                            ),
                            child: Text(
                              positions,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: AdColors.brand,
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(height: AdSpacing.sm),
                        Wrap(
                          spacing: AdSpacing.sm,
                          runSpacing: 6,
                          children: [
                            if (football.birthYear != null)
                              _TalentFact(
                                icon: Icons.calendar_today_outlined,
                                label: l10n.talentSearchBirthYear(
                                  football.birthYear!,
                                ),
                              ),
                            if (nationalities.isNotEmpty)
                              _TalentFact(
                                icon: Icons.flag_outlined,
                                label: nationalities,
                              ),
                            if (clubName != null && clubName.isNotEmpty)
                              _TalentFact(
                                icon: Icons.shield_outlined,
                                label: clubName,
                              ),
                            if (football.currentClubLevel != null)
                              _TalentFact(
                                icon: Icons.stadium_outlined,
                                label: football.currentClubLevel!.label(l10n),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (user.openToOpportunities == true || trailing != null) ...[
                    const SizedBox(width: AdSpacing.xs),
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        ?trailing,
                        if (trailing != null && user.openToOpportunities == true)
                          const SizedBox(height: AdSpacing.xxs),
                        if (user.openToOpportunities == true)
                          Tooltip(
                            message: l10n.talentSearchOpenOnlyLabel,
                            child: const Icon(
                              Icons.how_to_reg_outlined,
                              color: AdColors.success,
                              size: 20,
                            ),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
              if (footer != null) ...[
                const SizedBox(height: AdSpacing.sm),
                footer!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _TalentFact extends StatelessWidget {
  const _TalentFact({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: AdColors.onSurfaceMuted),
        const SizedBox(width: AdSpacing.xxs),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: AdColors.onSurfaceMuted,
            ),
          ),
        ),
      ],
    );
  }
}
