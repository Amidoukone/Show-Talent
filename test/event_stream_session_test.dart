import 'dart:async';

import 'package:adfoot/controller/event_controller.dart';
import 'package:adfoot/models/event.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/auth/auth_session_service.dart';
import 'package:adfoot/services/events/event_repository.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';

class _Identity extends Fake implements User {
  _Identity(this.uid);
  @override
  final String uid;
}

class _Session extends Fake implements AuthSessionService {
  final changes = StreamController<User?>(sync: true);
  @override
  User? currentUser = _Identity('first');

  @override
  Stream<User?> idTokenChanges() => changes.stream;
}

class _Cursor extends Fake implements EventFeedCursor {}

class _Events extends Fake implements EventRepository {
  final registration = Completer<void>();

  @override
  Future<void> registerParticipant({
    required String eventId,
    required AppUser participant,
  }) => registration.future;

  @override
  Future<void> unregisterParticipant({
    required String eventId,
    required AppUser participant,
  }) async {}

  final feeds = <StreamController<EventLiveBatch>>[];
  final page = Completer<EventFeedPage>();

  @override
  Stream<EventLiveBatch> watchEvents({
    int limit = 40,
    EventQueryFilter filter = const EventQueryFilter(),
  }) {
    final stream = StreamController<EventLiveBatch>(sync: true);
    feeds.add(stream);
    return stream.stream;
  }

  @override
  Future<EventFeedPage> fetchEventsPage({
    int limit = 40,
    EventFeedCursor? startAfter,
    EventQueryFilter filter = const EventQueryFilter(),
  }) => page.future;
}

void main() {
  late _Events repo;
  late _Session auth;
  late EventController controller;

  setUp(() {
    repo = _Events();
    auth = _Session();
    controller = EventController(
      eventRepository: repo,
      authSessionService: auth,
    );
  });
  tearDown(() {
    controller.onClose();
    auth.changes.close();
    for (final stream in repo.feeds) {
      stream.close();
    }
  });

  testWidgets('three automatic retries per failing watch', (tester) async {
    controller.onInit();
    for (final seconds in [2, 4, 6]) {
      final count = repo.feeds.length;
      repo.feeds.last.addError(StateError('offline'));
      await tester.pump(Duration(seconds: seconds));
      expect(repo.feeds, hasLength(count + 1));
    }
    repo.feeds.last.addError(StateError('offline'));
    await tester.pump(const Duration(minutes: 1));
    expect(repo.feeds, hasLength(4));
    expect(repo.feeds.any((stream) => stream.hasListener), isFalse);
  });

  for (final denied in [false, true]) {
    test(
      'a late registration cannot affect a different account, denied=$denied',
      () async {
        controller.onInit();
        final player = AppUser.fromEmbeddedMap({
          'uid': 'first',
          'role': 'joueur',
        });
        final pending = controller.registerToEvent('event', player);
        auth.currentUser = _Identity('second');
        auth.changes.add(auth.currentUser);
        if (denied) {
          repo.registration.completeError(
            FirebaseAuthException(code: 'permission-denied'),
          );
        } else {
          repo.registration.complete();
        }
        expect((await pending).code, 'session_revoked');
        expect(repo.feeds.last.hasListener, isTrue);
      },
    );
  }

  for (final outcome in ['accepted', 'refused', 'new snapshot']) {
    test('private event count and scoped roster after $outcome', () async {
      controller.onInit();
      final player = AppUser.fromEmbeddedMap({
        'uid': 'first',
        'role': 'joueur',
      });
      void emit(int count) {
        final row = Event.fromMap({
          'id': 'event',
          'privateParticipation': true,
          'participantCount': count,
        });
        repo.feeds.single.add(
          EventLiveBatch(events: [row], cursor: null, fetchedCount: 1),
        );
      }

      emit(7);
      final pending = controller.registerToEvent('event', player);
      expect(controller.events.single.nbParticipants, 8);
      expect(controller.events.single.participants.single.uid, 'first');
      if (outcome == 'accepted') {
        repo.registration.complete();
        expect((await pending).success, isTrue);
        expect(controller.events.single.nbParticipants, 8);
        await controller.unregisterFromEvent('event', player);
      } else {
        if (outcome == 'new snapshot') emit(12);
        repo.registration.completeError(
          const EventRepositoryException(code: 'closed', message: 'closed'),
        );
        expect((await pending).success, isFalse);
      }
      expect(controller.events.single.participants, isEmpty);
      expect(
        controller.events.single.nbParticipants,
        outcome == 'new snapshot' ? 12 : 7,
      );
    });
  }

  test('a late page cannot overwrite a different session', () async {
    controller.onInit();
    final row = Event.fromMap({'id': 'first-event', 'statut': 'ferme'});
    repo.feeds.single.add(
      EventLiveBatch(events: [row], cursor: _Cursor(), fetchedCount: 40),
    );
    final pending = controller.loadMoreEvents();
    expect(controller.isLoadingMore, isTrue);
    auth.currentUser = _Identity('second');
    auth.changes.add(auth.currentUser);
    expect(controller.events, isEmpty);
    repo.page.complete(
      EventFeedPage(events: [row], cursor: null, fetchedCount: 1),
    );
    await pending;
    expect(controller.events, isEmpty);
    expect(controller.isLoadingMore, isFalse);
  });
}
