import 'dart:async';

import 'package:adfoot/controller/favorite_controller.dart';
import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/player_football_profile.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/screens/favorites_screen.dart';
import 'package:adfoot/services/users/favorite_repository.dart';
import 'package:adfoot/theme/app_theme.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:adfoot/widgets/favorite_player_sheet.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

AppUser _player({
  required String uid,
  required String name,
  required List<FootballPosition> positions,
  String? clubName,
  bool open = true,
}) {
  return AppUser(
    uid: uid,
    nom: name,
    email: '$uid@example.com',
    role: 'joueur',
    photoProfil: '',
    estActif: true,
    emailVerified: true,
    followers: 0,
    followings: 0,
    dateInscription: DateTime(2026, 1, 1),
    dernierLogin: DateTime(2026, 1, 1),
    followersList: const <String>[],
    followingsList: const <String>[],
    openToOpportunities: open,
    football: PlayerFootballProfile(
      positions: positions,
      nationalities: const ['ML'],
      birthYear: 2005,
      currentClubName: clubName,
    ),
  );
}

AppUser _agent() {
  return AppUser(
    uid: 'agent_1',
    nom: 'Agent Adfoot',
    email: 'agent@example.com',
    role: 'agent',
    photoProfil: '',
    estActif: true,
    emailVerified: true,
    followers: 0,
    followings: 0,
    dateInscription: DateTime(2026, 1, 1),
    dernierLogin: DateTime(2026, 1, 1),
    followersList: const <String>[],
    followingsList: const <String>[],
  );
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
  tearDown(() {
    AdFeedback.dismissCurrent();
    Get.reset();
  });

  testWidgets('FavoritesScreen renders lists, filters players and shows notes', (
    tester,
  ) async {
    final firestore = FakeFirebaseFirestore();
    final repo = FavoriteRepository(firestore: firestore);
    final agent = _agent();

    final striker = _player(
      uid: 'p1',
      name: 'Ibrahim Konate',
      positions: const [FootballPosition.striker],
      clubName: 'Stade Malien',
    );
    final keeper = _player(
      uid: 'p2',
      name: 'Oumar Traore',
      positions: const [FootballPosition.goalkeeper],
      clubName: 'Djoliba AC',
      open: false,
    );

    await firestore.collection('public_profiles').doc('p1').set({
      'uid': 'p1',
      'nom': 'Ibrahim Konate',
      'role': 'joueur',
      'isMinorProfile': false,
      'profilePublic': true,
      'positionCodes': ['ST'],
      'nationalities': ['ML'],
      'birthYear': 2005,
      'currentClubName': 'Stade Malien',
      'openToOpportunities': true,
    });
    await firestore.collection('public_profiles').doc('p2').set({
      'uid': 'p2',
      'nom': 'Oumar Traore',
      'role': 'joueur',
      'isMinorProfile': false,
      'profilePublic': true,
      'positionCodes': ['GK'],
      'nationalities': ['ML'],
      'birthYear': 2004,
      'currentClubName': 'Djoliba AC',
      'openToOpportunities': false,
    });

    final controller = FavoriteController(
      repository: repo,
      currentUserResolver: () => agent,
      userChangesStream: const Stream<AppUser?>.empty(),
      isBlockedResolver: (_) => false,
    );
    controller.onInit();
    addTearDown(controller.onClose);

    final list = await controller.createList(
      name: 'Mercato ete',
      description: 'Priorites offensives',
    );
    await controller.savePlayerFavorites(
      playerUid: striker.uid,
      listIds: [list!.id],
      note: 'Excellent appel en profondeur',
      playerSnapshot: striker,
    );
    await controller.savePlayerFavorites(
      playerUid: keeper.uid,
      listIds: const [],
      note: 'Bon jeu au pied',
      playerSnapshot: keeper,
    );

    await tester.pumpWidget(_wrap(FavoritesScreen(controller: controller)));
    await tester.pumpAndSettle();

    expect(find.text('Mes favoris'), findsOneWidget);
    expect(find.text('Ibrahim Konate'), findsOneWidget);
    expect(find.text('Oumar Traore'), findsOneWidget);
    expect(find.text('Excellent appel en profondeur'), findsOneWidget);

    // Filter to the custom list "Mercato ete"
    await tester.tap(find.text('Mercato ete (1)'));
    await tester.pumpAndSettle();

    expect(find.text('Ibrahim Konate'), findsOneWidget);
    expect(find.text('Oumar Traore'), findsNothing);
    expect(find.text('Priorites offensives'), findsOneWidget);
  });

  testWidgets('showFavoritePlayerSheet saves selected lists and private note', (
    tester,
  ) async {
    final firestore = FakeFirebaseFirestore();
    final repo = FavoriteRepository(firestore: firestore);
    final agent = _agent();
    final striker = _player(
      uid: 'p1',
      name: 'Moussa Diallo',
      positions: const [FootballPosition.leftWinger],
    );

    final controller = FavoriteController(
      repository: repo,
      currentUserResolver: () => agent,
      userChangesStream: const Stream<AppUser?>.empty(),
      isBlockedResolver: (_) => false,
    );
    controller.onInit();
    addTearDown(controller.onClose);

    final list = await controller.createList(name: 'Ailiers U20');

    await tester.pumpWidget(
      _wrap(
        Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () => unawaited(
                  showFavoritePlayerSheet(
                    context,
                    playerUid: striker.uid,
                    player: striker,
                    controller: controller,
                  ),
                ),
                child: const Text('Open sheet'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Open sheet'));
    await tester.pumpAndSettle();

    expect(find.text('Ajouter aux favoris'), findsOneWidget);
    await tester.tap(find.text('Ailiers U20'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byType(TextField),
      'Tres bon pied gauche, rapide',
    );
    await tester.tap(find.text('Enregistrer'));
    await tester.pumpAndSettle();

    expect(controller.isFavorite('p1'), isTrue);
    expect(controller.entryFor('p1')?.listIds, [list!.id]);
    expect(controller.entryFor('p1')?.note, 'Tres bon pied gauche, rapide');

    AdFeedback.dismissCurrent();
    await tester.pump();
  });

  testWidgets(
    'selected list deleted remotely falls back to All and notifies',
    (tester) async {
      final firestore = FakeFirebaseFirestore();
      final repo = FavoriteRepository(firestore: firestore);
      final agent = _agent();
      final striker = _player(
        uid: 'p1',
        name: 'Seydou Keita',
        positions: const [FootballPosition.striker],
      );

      final controller = FavoriteController(
        repository: repo,
        currentUserResolver: () => agent,
        userChangesStream: const Stream<AppUser?>.empty(),
        isBlockedResolver: (_) => false,
      );
      controller.onInit();
      addTearDown(controller.onClose);

      final list = await controller.createList(name: 'Mercato ete');
      await controller.savePlayerFavorites(
        playerUid: striker.uid,
        listIds: [list!.id],
        note: '',
        playerSnapshot: striker,
      );

      await tester.pumpWidget(
        _wrap(FavoritesScreen(controller: controller, initialListId: list.id)),
      );
      await tester.pumpAndSettle();

      expect(find.text('Seydou Keita'), findsOneWidget);

      // Deletion bypassing the screen's own _confirmDeleteList path -- this
      // is what a remote device deleting the list looks like from here.
      final deleted = await controller.deleteList(list.id);
      expect(deleted, isTrue);
      await tester.pumpAndSettle();

      // The screen falls back to showing every favorite under "Tous" and
      // tells the recruiter why, instead of silently going quiet.
      expect(find.text('Seydou Keita'), findsOneWidget);
      expect(find.text('Liste introuvable'), findsOneWidget);

      AdFeedback.dismissCurrent();
      await tester.pump();
    },
  );
}
