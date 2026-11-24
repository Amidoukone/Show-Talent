import 'package:flutter/material.dart';

/// Palette de l'app (Material-friendly)
class AdColors {
  // Brand (vert principal)
  static const brand = Color(0xFF2ED573);
  static const brandVariant = Color(0xFF26C165);
  static const brandOn = Color(0xFF07130D);

  // Surfaces (UI sombre immersive)
  static const surface = Color(0xFF0E1114);
  static const surfaceAlt = Color(0xFF12161C);
  static const surfaceCard = Color(0xFF1A1F26);
  static const surfaceCardAlt = Color(0xFF202632);
  // Gradient end-stop for surfaceCard, used by AdSurfaceCard, AdSectionCard
  // and the profile header card so the three agree on the same darkening
  // instead of each carrying its own copy of the same literal.
  static const surfaceCardDeep = Color(0xFF161B22);
  static const onSurface = Color(0xFFEDEDED);
  static const onSurfaceMuted = Color(0xFF9AA3AD);
  static const onSurfaceDisabled = Color(0xFF5F6A75);

  // Accents secondaires
  static const accent = Color(0xFFB6F04A);
  static const accentDark = Color(0xFF8BC23A);
  static const info = Color(0xFF4EA8FF);
  static const warning = Color(0xFFE6C75A);
  static const error = Color(0xFFE53935);
  // Deliberately not brandVariant's exact green: this is a status color
  // (a "succès" toast, a verified badge, the online dot), not a brand
  // accent, and the two used to be the same value -- a success state and
  // an active nav icon could render pixel-identical. Shifted cooler
  // (toward teal) rather than just darker/lighter, so the difference reads
  // even at icon/badge size, not only in a side-by-side swatch.
  static const success = Color(0xFF10B981);

  // States
  static const disabled = Color(0xFF5F6A75);
  static const divider = Color(0xFF202632);
  static const overlay = Color(0xC40E1114);
  static const borderMuted = Color(0xFFB5C7C7);
  // Subtle hairline for card surfaces that sit on the gradient
  // surfaceCard/surfaceCardDeep background instead of flat surfaceCard --
  // `divider` reads too solid against the gradient. Not `static const`:
  // `Color.withValues` is not a const constructor. Shared by AdSurfaceCard,
  // AdSectionCard, AdTalentResultCard and every screen harmonized alongside
  // them (club squad, conversation, event list, offer), which previously
  // each repeated the same `Colors.white.withValues(alpha: 0.065)` literal.
  static Color get cardHairline => Colors.white.withValues(alpha: 0.065);

  // Profile trust badge tiers (profile_screen.dart) — distinct from the
  // general semantic colors above, not duplicates of them.
  static const tierElite = Color(0xFF1E3A8A);
  static const tierVerified = Color(0xFF0F766E);
  static const tierDefaultBg = Color(0xFFE2E8F0);
  static const tierDefaultFg = Color(0xFF334155);
  static const tierDefaultBorder = Color(0xFFCBD5E1);

  // Video player scrims — deliberately darker than the general surface
  // tokens above so on-screen controls/text stay legible over bright video.
  static const videoScrimTop = Color(0xFF11161C);
  static const videoScrimBottom = Color(0xFF050608);
  static const videoOverlayBackground = Color(0xFF101214);

  // Shades
  static const white = Colors.white;
  static const black = Colors.black;
}
