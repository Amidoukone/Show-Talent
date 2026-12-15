import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/action_response.dart';
import 'package:adfoot/models/managed_player_declaration.dart';
import 'package:adfoot/screens/club/managed_players_screen.dart';
import 'package:adfoot/services/users/managed_player_repository.dart';
import 'package:adfoot/theme/app_theme.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

class _InterruptedRoster extends ManagedPlayerRepository {
  _InterruptedRoster({required super.firestore});
  int attempts = 0;

  @override
  Stream<List<ManagedPlayerDeclaration>> watchDeclarations(String clubUid) {
    if (++attempts == 1) return Stream.error(StateError('offline'));
    return super.watchDeclarations(clubUid);
  }
}

class _InterruptedCorrection extends ManagedPlayerRepository {
  _InterruptedCorrection({required super.firestore});
  final requests = <String>[];

  @override
  Future<ActionResponse> submitCorrection({
    required String requestId,
    required String playerUid,
    required Map<String, dynamic> declaredFacts,
    String? replacesDeclarationId,
  }) async {
    requests.add(requestId);
    return ActionResponse.failure(message: 'timeout', retriable: true);
  }
}

void main() {
  late FakeFirebaseFirestore db;
  setUp(() => db = FakeFirebaseFirestore());

  Future<void> showRoster(
    WidgetTester tester, {
    ManagedPlayerRepository? repository,
  }) async {
    await tester.pumpWidget(
      GetMaterialApp(
        theme: AppTheme.light(),
        locale: const Locale('fr'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ManagedPlayersScreen(
          clubUid: 'club',
          repository: repository ?? ManagedPlayerRepository(firestore: db),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> declare(int day, String status, {bool incomplete = false}) =>
      db.doc('managed_player_declarations/d$day').set({
        'status': status,
        'clubUid': 'club',
        'managedPlayerUid': 'player',
        'managedPlayerNom': 'Awa',
        'declaredAt': DateTime(2026, 1, day),
        'declaredFacts': {
          'positionCodes': ['ST'],
          if (!incomplete) 'nationalities': ['ML'],
        },
      });

  testWidgets('deux envois après une coupure gardent une seule référence', (
    tester,
  ) async {
    await declare(1, 'approved');
    final repository = _InterruptedCorrection(firestore: db);
    await showRoster(tester, repository: repository);
    await tester.tap(find.text('Corriger'));
    await tester.pumpAndSettle();
    final button = find.text('Envoyer la correction');
    await tester.scrollUntilVisible(
      button,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    for (var i = 0; i < 2; i++) {
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.textContaining('Envoi non confirmé'), findsOneWidget);
    }
    expect(repository.requests, hasLength(2));
    expect(repository.requests.toSet(), hasLength(1));
    expect(repository.requests.first, isNotEmpty);
  });

  testWidgets('réessayer recharge les joueurs après une interruption', (
    tester,
  ) async {
    await declare(1, 'approved');
    final repository = _InterruptedRoster(firestore: db);
    await showRoster(tester, repository: repository);
    expect(find.text('Aucun joueur géré'), findsNothing);
    await tester.tap(find.text('Réessayer'));
    await tester.pumpAndSettle();
    expect(repository.attempts, 2);
    expect(find.textContaining('Awa'), findsOneWidget);
  });

  testWidgets(
    'une correction conserve la vidéo puis le retrait masque tout l’historique',
    (tester) async {
      await declare(1, 'approved');
      await declare(2, 'pending_review');
      await showRoster(tester);
      expect(find.textContaining('Awa'), findsOneWidget);
      expect(find.text('Correction en attente'), findsOneWidget);
      expect(find.text('Ajouter une vidéo de ce joueur'), findsOneWidget);
      await db.doc('managed_player_declarations/d2').update({
        'managedPlayerArchived': true,
        'status': 'withdrawn',
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('Awa'), findsNothing);
      expect(find.text('Aucun joueur géré'), findsOneWidget);
    },
  );

  testWidgets('une validation sans accord média ne propose pas de vidéo', (
    tester,
  ) async {
    await declare(1, 'approved');
    await db.doc('managed_player_declarations/d1').update({
      'mediaAllowed': false,
    });
    await showRoster(tester);
    expect(find.text('Ajouter une vidéo de ce joueur'), findsNothing);
    expect(find.textContaining('accord parental'), findsOneWidget);
  });

  testWidgets(
    'une fiche ancienne indique le champ à compléter et bloque un renvoi vide',
    (tester) async {
      await declare(1, 'pending_review', incomplete: true);
      await showRoster(tester);
      expect(find.text('Nationalité à renseigner'), findsOneWidget);
      await tester.tap(find.text('Compléter la fiche'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Envoyer la correction'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text('Envoyer la correction'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Nationalité à renseigner'), findsOneWidget);
      expect(find.textContaining('Poste à renseigner'), findsNothing);
    },
  );

  testWidgets('aucune soumission vide depuis la création', (tester) async {
    await showRoster(tester);
    await tester.tap(find.text('Ajouter un joueur'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Déclarer'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Déclarer'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Poste à renseigner'), findsOneWidget);
    expect(find.textContaining('Nationalité à renseigner'), findsOneWidget);
    expect(
      find.textContaining('date de naissance est requise'),
      findsOneWidget,
    );
  });

  testWidgets(
    'une correction conserve les champs et signale une taille invalide',
    (tester) async {
      await declare(1, 'approved');
      await showRoster(tester);
      await tester.tap(find.text('Corriger'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Envoyer la correction'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.enterText(find.byType(EditableText).first, '300');
      await tester.tap(find.text('Envoyer la correction'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Taille entre 120 et 230 cm'), findsOneWidget);
      expect(find.textContaining('Nationalité à renseigner'), findsNothing);
      expect(find.textContaining('Poste à renseigner'), findsNothing);
    },
  );
}
