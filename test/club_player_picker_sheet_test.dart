import 'dart:async';

import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/users/user_repository.dart';
import 'package:adfoot/widgets/club_load_failure.dart';
import 'package:adfoot/widgets/club_player_picker_sheet.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart' as mocks;

class _Functions extends mocks.Mock implements FirebaseFunctions {}

class _Directory extends Fake implements UserRepository {
  final searches = <String>[];
  final requests = <Completer<PublicUserPage>>[];
  final cursors = <PublicUserCursor?>[];

  @override
  Future<PublicUserPage> fetchPublicDirectoryPage({
    String search = '',
    PublicUserCursor? cursor,
    int pageSize = 30,
  }) {
    searches.add(search);
    cursors.add(cursor);
    final request = Completer<PublicUserPage>();
    requests.add(request);
    return request.future;
  }
}

Future<void> _open(WidgetTester tester, UserRepository directory) async {
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('fr'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showClubPlayerPicker(
              context,
              repository: directory,
              eventExcludedUids: {'excluded'},
            ),
            child: const Text('ouvrir'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('ouvrir'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

PublicUserPage _page(String name, {PublicUserCursor? cursor}) => PublicUserPage(
  users: [
    AppUser.fromEmbeddedMap({'uid': name, 'nom': name, 'role': 'joueur'}),
  ],
  cursor: cursor,
  hasMore: cursor != null,
);

void main() {
  testWidgets('une page entièrement filtrée donne accès aux joueurs suivants', (
    tester,
  ) async {
    final db = FakeFirebaseFirestore();
    for (var i = 0; i < 32; i++) {
      await db
          .collection('public_profiles')
          .doc('p${i.toString().padLeft(2, '0')}')
          .set({
            'role': i < 30 ? 'club' : 'joueur',
            'nom': 'Profil $i',
            'profilePublic': true,
            'isMinorProfile': false,
            'isManagedProfile': i == 30,
          });
    }
    await _open(tester, UserRepository(firestore: db, functions: _Functions()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Charger plus de joueurs'));
    await tester.pumpAndSettle();
    expect(find.text('Profil 30'), findsNothing);
    expect(find.text('Profil 31'), findsOneWidget);
    expect(find.text('Charger plus de joueurs'), findsNothing);
  });

  testWidgets('seule la dernière recherche peut publier ses résultats', (
    tester,
  ) async {
    final repo = _Directory();
    await _open(tester, repo);
    await tester.enterText(find.byType(TextField), 'Am');
    await tester.pump(const Duration(milliseconds: 100));
    await tester.enterText(find.byType(TextField), 'Ami');
    await tester.pump(const Duration(milliseconds: 400));
    expect(repo.searches, ['', 'Ami']);
    repo.requests.last.complete(_page('Ami'));
    await tester.pump();
    repo.requests.first.complete(_page('Autre'));
    await tester.pumpAndSettle();
    expect(find.text('Autre'), findsNothing);
    expect(find.widgetWithText(ListTile, 'Ami'), findsOneWidget);
  });

  testWidgets('une reprise garde le curseur et dédoublonne les joueurs', (
    tester,
  ) async {
    final db = FakeFirebaseFirestore();
    await db.collection('public_profiles').doc('a').set({
      'role': 'joueur',
      'isMinorProfile': false,
    });
    final cursor = (await UserRepository(
      firestore: db,
      functions: _Functions(),
    ).fetchPublicDirectoryPage()).cursor!;
    final repo = _Directory();
    await _open(tester, repo);
    repo.requests.first.complete(_page('Ami', cursor: cursor));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Charger plus de joueurs'));
    repo.requests.last.completeError(StateError('offline'));
    await tester.pumpAndSettle();
    expect(find.text('Ami'), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(ClubLoadFailure),
        matching: find.byType(TextButton),
      ),
    );
    expect(repo.cursors, [null, cursor, cursor]);
    repo.requests.last.complete(_page('Ami'));
    await tester.pumpAndSettle();
    expect(find.text('Ami'), findsOneWidget);
    expect(find.byType(ClubLoadFailure), findsNothing);
  });
}
