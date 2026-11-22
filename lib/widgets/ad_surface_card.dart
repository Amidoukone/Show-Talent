import 'package:flutter/material.dart';

import '../theme/ad_colors.dart';
import '../theme/ad_tokens.dart';
import 'ad_pitch_touchline.dart';

class AdSurfaceCard extends StatelessWidget {
  const AdSurfaceCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(AdSpacing.lg),
    this.margin = EdgeInsets.zero,
    this.borderRadius = AdRadius.lg,
    this.showBorder = true,
    this.showTouchlineAccent = false,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry margin;
  final double borderRadius;
  final bool showBorder;
  final bool showTouchlineAccent;

  @override
  Widget build(BuildContext context) {
    final borderRadiusValue = BorderRadius.circular(borderRadius);
    final decoration = BoxDecoration(
      gradient: const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[AdColors.surfaceCard, Color(0xFF161B22)],
      ),
      borderRadius: borderRadiusValue,
      border: showBorder
          ? Border.all(
              color: Colors.white.withValues(alpha: 0.065),
            )
          : null,
      boxShadow: AdShadows.card(Colors.black),
    );

    final content = Material(
      type: MaterialType.transparency,
      borderRadius: borderRadiusValue,
      clipBehavior: Clip.antiAlias,
      child: showTouchlineAccent
          ? Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const AdPitchTouchline(height: 1.5, intensity: 0.9),
                Padding(padding: padding, child: child),
              ],
            )
          : Padding(padding: padding, child: child),
    );

    return Container(
      margin: margin,
      decoration: decoration,
      child: content,
    );
  }
}
