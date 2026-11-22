import 'package:flutter/material.dart';

import '../theme/ad_colors.dart';

/// Filet signature Adfoot inspiré d'une ligne de touche : discret, centré en
/// vert terrain et fondu sur les bords. Remplace les filets gris génériques
/// sur les en-têtes, la barre de navigation et les cartes clés.
class AdPitchTouchline extends StatelessWidget {
  const AdPitchTouchline({
    super.key,
    this.height = 1.2,
    this.intensity = 1.0,
  });

  final double height;
  final double intensity;

  @override
  Widget build(BuildContext context) {
    final factor = intensity.clamp(0.0, 1.0);
    return Container(
      height: height,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: <Color>[
            AdColors.onSurface.withValues(alpha: 0),
            AdColors.onSurface.withValues(alpha: 0.28 * factor),
            AdColors.brand.withValues(alpha: 0.52 * factor),
            AdColors.onSurface.withValues(alpha: 0.28 * factor),
            AdColors.onSurface.withValues(alpha: 0),
          ],
          stops: const <double>[0, 0.2, 0.5, 0.8, 1],
        ),
      ),
    );
  }
}
