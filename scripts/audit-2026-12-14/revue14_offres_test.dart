import 'dart:async';

import 'package:adfoot/controller/offre_controller.dart';
import 'package:adfoot/services/auth/auth_session_service.dart';
import 'package:adfoot/services/offers/offer_repository.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/offre.dart';
import 'package:adfoot/models/user.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';

class _Cursor extends Fake implements OfferFeedCursor {}

class _User extends Fake implements User {
  @override
  String get uid => 'session-test';
}

class _Auth extends Fake implements AuthSessionService {
  final changes = StreamController<User?>(sync: true);
  @override
  User? currentUser = _User();
  @override
  Stream<User?> idTokenChanges() => changes.stream;
}

class _Offers extends Fake implements OfferRepository {
  @override
  Future<void> applyToOffer({
    required AppUser player,
    required Offre offer,
  }) async {}

  @override
  Future<void> withdrawFromOffer({
    required AppUser player,
    required Offre offer,
  }) async {
    throw const OfferRepositoryException(code: 'closed', message: 'closed');
  }

  final feeds = <StreamController<OfferLiveBatch>>[];
  final page = Completer<OfferFeedPage>();
  @override
  Stream<OfferLiveBatch> watchOffers({
    int limit = 40,
    OfferQueryFilter filter = const OfferQueryFilter(),
  }) {
    final feed = StreamController<OfferLiveBatch>(sync: true);
    feeds.add(feed);
    return feed.stream.asyncMap((batch) async {
      if (batch.fetchedCount == -1) throw StateError('indisponible');
      return batch;
    });
  }

  @override
  Future<OfferFeedPage> fetchOffersPage({
    int limit = 40,
    OfferFeedCursor? startAfter,
    OfferQueryFilter filter = const OfferQueryFilter(),
  }) => page.future;
  Future<void> emit(String id) async {
    final rows = [_offer(id), for (var i = 1; i < 40; i++) _offer('stable-$i')];
    feeds.last.add(
      OfferLiveBatch(offers: rows, cursor: _Cursor(), fetchedCount: 40),
    );
    await Future<void>.delayed(Duration.zero);
  }

  void resolve() => page.complete(
    OfferFeedPage(
      offers: [_offer('ancienne-page')],
      cursor: null,
      fetchedCount: 1,
    ),
  );
}

Offre _offer(String id) => Offre.fromMap({
  'id': id,
  'titre': id,
  'recruteur': {'uid': 'club'},
});

void main() {
  test('compteur privé, confirmation unique et retrait refusé', () async {
    final repo = _Offers();
    final auth = _Auth();
    final controller = OffreController(
      offerRepository: repo,
      authSessionService: auth,
    );
    controller.onInit();
    addTearDown(() {
      controller.onClose();
      auth.changes.close();
      for (final stream in repo.feeds) {
        stream.close();
      }
    });
    final player = AppUser.fromEmbeddedMap({
      'uid': 'session-test',
      'role': 'joueur',
    });
    final offer = _offer('privee')..privateParticipantCount = 6;
    repo.feeds.single.add(
      OfferLiveBatch(offers: [offer], cursor: null, fetchedCount: 1),
    );
    await Future<void>.delayed(Duration.zero);
    expect((await controller.postulerOffre(player, offer)).success, isTrue);
    expect(offer.participantCount, 7);
    expect(
      (await controller.seDesinscrireOffre(player, offer)).success,
      isFalse,
    );
    expect(offer.participantCount, 7);
    expect(offer.candidats.single.uid, player.uid);
  });

  for (final scenario in ['filtre', 'deconnexion', 'retrait', 'flux']) {
    test('invariant $scenario', () async {
      final repo = _Offers();
      final auth = _Auth();
      final controller = OffreController(
        offerRepository: repo,
        authSessionService: auth,
      );
      controller.onInit();
      addTearDown(() {
        controller.onClose();
        auth.changes.close();
        for (final f in repo.feeds) {
          f.close();
        }
      });
      await repo.emit('debut');
      Iterable<String> observed() => controller.offres
          .map((e) => e.id)
          .where((id) => !id.startsWith('stable-'));
      if (scenario == 'flux') {
        repo.feeds.first.add(
          const OfferLiveBatch(offers: [], cursor: null, fetchedCount: -1),
        );
        await Future<void>.delayed(Duration.zero);
        controller.setPositionFilter([FootballPosition.values.first]);
        await repo.emit('nouveau');
        repo.feeds.first.add(
          OfferLiveBatch(
            offers: [_offer('ancien-flux')],
            cursor: null,
            fetchedCount: 1,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(observed(), ['nouveau']);
        return;
      }
      final pending = controller.loadMoreOffres();
      if (scenario == 'filtre') {
        controller.setPositionFilter([FootballPosition.values.first]);
        await repo.emit('nouveau');
      } else if (scenario == 'deconnexion') {
        auth.currentUser = null;
        auth.changes.add(null);
        await Future<void>.delayed(Duration.zero);
        expect(controller.offres, isEmpty);
      }
      repo.resolve();
      await pending;
      if (scenario == 'retrait') await repo.emit('remplacement');
      final expected = switch (scenario) {
        'filtre' => ['nouveau'],
        'deconnexion' => <String>[],
        _ => ['remplacement', 'ancienne-page'],
      };
      expect(observed(), unorderedEquals(expected));
    });
  }
}
