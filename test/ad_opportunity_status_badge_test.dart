import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/widgets/ad_opportunity_status_badge.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final scheme = ColorScheme.fromSeed(seedColor: Colors.teal);

  testWidgets('event and offer badges retain their labels and colors', (
    tester,
  ) async {
    Future<void> check(
      Widget badge,
      String label,
      Color color,
      double opacity,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(colorScheme: scheme),
          locale: const Locale('fr'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(body: badge),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(find.text(label)).style!.color, color);
      final pill = tester
          .widgetList<Container>(
            find.descendant(
              of: find.byType(AdOpportunityStatusBadge),
              matching: find.byType(Container),
            ),
          )
          .first;
      expect(
        (pill.decoration! as BoxDecoration).color,
        color.withValues(alpha: opacity),
      );
    }

    for (final (status, label, color, opacity) in [
      ('OPEN', 'Ouvert', scheme.primary, 0.15),
      (' fermé ', 'Fermé', AdColors.error, 0.15),
      ('archived', 'Archivé', AdColors.onSurfaceMuted, 0.15),
      ('draft', 'Brouillon', AdColors.warning, 0.18),
      (' Inconnu ', 'inconnu', scheme.secondary, 0.15),
    ]) {
      await check(
        AdOpportunityStatusBadge.event(status: status),
        label,
        color,
        opacity,
      );
    }
    for (final (status, label, color, opacity) in [
      (' OUVERTE ', 'Ouverte', scheme.primary, 0.14),
      ('open', 'Ouverte', scheme.primary, 0.14),
      ('fermée', 'Fermée', AdColors.error, 0.14),
      ('fermee', 'Fermée', AdColors.error, 0.14),
      ('closed', 'Fermée', AdColors.error, 0.14),
      ('archivée', 'Archivée', AdColors.onSurfaceMuted, 0.14),
      ('archivee', 'Archivée', AdColors.onSurfaceMuted, 0.14),
      ('archived', 'Archivée', AdColors.onSurfaceMuted, 0.14),
      ('brouillon', 'Brouillon', AdColors.warning, 0.18),
      ('draft', 'Brouillon', AdColors.warning, 0.18),
      (' Inconnue ', 'inconnue', scheme.secondary, 0.14),
    ]) {
      await check(
        AdOpportunityStatusBadge.offer(status: status),
        label,
        color,
        opacity,
      );
    }
  });
}
