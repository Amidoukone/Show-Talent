import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/screens/club_squad_screen.dart';
import 'package:adfoot/services/clubs/club_link_repository.dart';
import 'package:adfoot/theme/app_theme.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

AppUser _club() {
  return AppUser.fromMap(<String, dynamic>{
    'uid': 'club-1',
    'nom': 'AS Test',
    'role': 'club',
  });
}

Widget _wrap(Widget child) {
  return GetMaterialApp(
    theme: AppTheme.light(),
    locale: const Locale('fr'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: child,
  );
}

void main() {
  setUp(() => Get.testMode = true);
  tearDown(() => Get.reset());

  testWidgets(
    'a confirmed player shows their published name, a declared one does not',
    (tester) async {
      final firestore = FakeFirebaseFirestore();

      await firestore.collection('player_club_links').doc('link-confirmed').set({
        'id': 'link-confirmed',
        'clubUid': 'club-1',
        'clubName': 'AS Test',
        'playerUid': 'player-confirmed',
        'status': 'confirmed',
        'declaredAt': DateTime(2026, 1, 1),
        'confirmedFacts': {'positionCodes': ['ST']},
      });
      await firestore.collection('public_profiles').doc('player-confirmed').set({
        'uid': 'player-confirmed',
        'nom': 'Seydou Keita',
      });

      await firestore.collection('player_club_links').doc('link-declared').set({
        'id': 'link-declared',
        'clubUid': 'club-1',
        'clubName': 'AS Test',
        'playerUid': 'player-declared',
        'status': 'declared',
        'declaredAt': DateTime(2026, 1, 2),
        'declaredFacts': {'positionCodes': ['GK']},
      });
      // Volontairement aucun public_profiles pour player-declared : sa
      // fiche n'est pas encore publiee, exactement le cas que l'ecran doit
      // continuer a traiter sans jamais tenter de lire un nom.

      final repository = ClubLinkRepository(firestore: firestore);

      await tester.pumpWidget(
        _wrap(ClubSquadScreen(club: _club(), repository: repository)),
      );
      await tester.pumpAndSettle();

      expect(find.text('Seydou Keita'), findsOneWidget);
      expect(find.text('Attaquant'), findsOneWidget);
      expect(find.text('Gardien'), findsOneWidget);
      await firestore.doc('public_profiles/player-confirmed').update({'nom': 'Awa'});
      await tester.pumpAndSettle();
      expect(find.text('Awa'), findsOneWidget);
      expect(find.text('Seydou Keita'), findsNothing);
      // The declared player's own name is never fetched or shown.
      expect(find.text('player-declared'), findsNothing);
    },
  );
}
