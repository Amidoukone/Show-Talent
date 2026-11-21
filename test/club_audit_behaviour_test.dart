import 'dart:async';

import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/action_response.dart';
import 'package:adfoot/models/club_link.dart';
import 'package:adfoot/services/clubs/club_link_repository.dart';
import 'package:adfoot/screens/club_link_confirmation_screen.dart';
import 'package:adfoot/widgets/club_active_link_notice.dart';
import 'package:adfoot/widgets/club_link_pending_notice.dart';
import 'package:adfoot/widgets/club_video_consent_notice.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

class _Repository extends ClubLinkRepository {
  _Repository() : super(firestore: FakeFirebaseFirestore());
  Map<String, dynamic>? confirmed;

  @override
  Future<ActionResponse> confirm({
    required String linkId,
    Map<String, dynamic> corrections = const <String, dynamic>{},
  }) async {
    confirmed = corrections;
    return const ActionResponse(success: true, message: 'Confirmé');
  }

  int pendingReads = 0;
  int endings = 0;
  final changes = StreamController<ClubLink?>.broadcast();

  @override
  Stream<List<ClubLink>> watchPendingLinks(String playerUid) {
    pendingReads++;
    return pendingReads == 1
        ? Stream.error(StateError('Temporary network failure'))
        : Stream.value(const <ClubLink>[]);
  }

  @override
  Stream<ClubLink?> watchActiveLink(String playerUid) async* {
    yield ClubLink.fromMap({
      'id': 'link-1',
      'clubUid': 'club-1',
      'clubName': 'AS Test',
      'playerUid': playerUid,
      'status': 'confirmed',
    });
    yield* changes.stream;
  }

  @override
  Future<ActionResponse> end({required String linkId}) async {
    endings++;
    changes.add(null);
    return const ActionResponse(success: true, message: 'Terminé');
  }

  @override
  Stream<List<Map<String, dynamic>>> watchVideosAwaitingConsent(String uid) =>
      Stream.value([
        {
          'id': 'video-1',
          'uid': 'club-1',
          'playerUid': uid,
          'videoUrl': 'https://example.invalid/video.mp4',
          'optimized': true,
        },
      ]);
}

Widget _host(Widget child) => GetMaterialApp(
  locale: const Locale('fr'),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: Scaffold(body: child),
);

void main() {
  setUp(() => Get.testMode = true);
  tearDown(() => Get.reset());

  testWidgets(
    'clearing the last position and nationality sends both empty lists',
    (tester) async {
      final repository = _Repository();
      addTearDown(repository.changes.close);
      await tester.binding.setSurfaceSize(const Size(900, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final link = ClubLink.fromMap({
        'id': 'link-1',
        'clubUid': 'club-1',
        'playerUid': 'player-1',
        'status': 'declared',
        'declaredFacts': {
          'positionCodes': ['ST'],
          'nationalities': ['ML'],
        },
      });
      await tester.pumpWidget(
        _host(ClubLinkConfirmationScreen(link: link, repository: repository)),
      );
      await tester.pumpAndSettle();
      final selected = find.byWidgetPredicate(
        (w) => w is FilterChip && w.selected,
      );
      await tester.tap(selected);
      await tester.pumpAndSettle();
      final nationality = tester.widget<InputChip>(find.byType(InputChip));
      nationality.onDeleted!();
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(ClubLinkConfirmationScreen)),
      )!;
      await tester.tap(find.text(l10n.clubLinkConfirmAction));
      await tester.pumpAndSettle();
      expect(repository.confirmed, {'positionCodes': [], 'nationalities': []});
      Get.closeAllSnackbars();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('a failed club stream is visible and can be retried', (
    tester,
  ) async {
    final repository = _Repository();
    addTearDown(repository.changes.close);
    await tester.pumpWidget(
      _host(
        ClubLinkPendingNotice(playerUid: 'player-1', repository: repository),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ClubLinkPendingNotice)),
    )!;
    expect(find.text(l10n.clubLoadUnavailable), findsOneWidget);
    await tester.tap(find.text(l10n.commonRetry));
    await tester.pumpAndSettle();
    expect(repository.pendingReads, 2);
    expect(find.text(l10n.clubLoadUnavailable), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a player can close an active link after confirming the action', (
    tester,
  ) async {
    final repository = _Repository();
    addTearDown(repository.changes.close);
    await tester.pumpWidget(
      _host(
        ClubActiveLinkNotice(playerUid: 'player-1', repository: repository),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ClubActiveLinkNotice)),
    )!;
    expect(find.text('AS Test'), findsOneWidget);
    await tester.tap(find.text(l10n.clubLeaveAction));
    await tester.pumpAndSettle();
    expect(repository.endings, 0);
    await tester.tap(find.text(l10n.clubLeaveAction).last);
    await tester.pumpAndSettle();
    expect(repository.endings, 1);
    expect(find.text('AS Test'), findsNothing);
    Get.closeAllSnackbars();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('a video cannot be accepted before its private preview', (
    tester,
  ) async {
    final repository = _Repository();
    addTearDown(repository.changes.close);
    await tester.pumpWidget(
      _host(
        ClubVideoConsentNotice(playerUid: 'player-1', repository: repository),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ClubVideoConsentNotice)),
    )!;
    final accept = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, l10n.clubVideoAcceptAction),
    );
    expect(accept.onPressed, isNull);
    expect(find.text(l10n.clubVideoPreviewAction), findsOneWidget);
    expect(find.text(l10n.clubVideoPreviewUnavailable), findsOneWidget);
  });
}
