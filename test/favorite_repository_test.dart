import 'package:adfoot/models/profile_withhold_reason.dart';
import 'package:adfoot/services/users/favorite_repository.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockFirestore extends Mock implements FirebaseFirestore {}

// ignore: subtype_of_sealed_class
class _MockCollection extends Mock
    implements CollectionReference<Map<String, dynamic>> {}

// ignore: subtype_of_sealed_class
class _MockDocumentReference extends Mock
    implements DocumentReference<Map<String, dynamic>> {}

// ignore: subtype_of_sealed_class
class _MockDocumentSnapshot extends Mock
    implements DocumentSnapshot<Map<String, dynamic>> {}

void main() {
  group('FavoriteRepository', () {
    late FakeFirebaseFirestore firestore;
    late FavoriteRepository repository;

    setUp(() {
      firestore = FakeFirebaseFirestore();
      repository = FavoriteRepository(firestore: firestore);
    });

    test('creates, updates and watches favorite lists', () async {
      final created = await repository.createList(
        ownerUid: 'agent_1',
        name: '  Mercato ete  ',
        description: '  Ailiers rapides  ',
      );

      expect(created.id, isNotEmpty);
      expect(created.name, 'Mercato ete');
      expect(created.description, 'Ailiers rapides');

      var watched = await repository.watchLists('agent_1').first;
      expect(watched.length, 1);
      expect(watched.first.name, 'Mercato ete');

      await repository.updateList(
        ownerUid: 'agent_1',
        listId: created.id,
        name: 'Mercato hiver',
        description: 'Priorite absolue',
      );

      watched = await repository.watchLists('agent_1').first;
      expect(watched.first.name, 'Mercato hiver');
      expect(watched.first.description, 'Priorite absolue');
    });

    test('saves, updates and removes favorite players', () async {
      await repository.saveFavorite(
        ownerUid: 'recruiter_1',
        playerUid: 'player_1',
        listIds: const ['list_a', 'list_a', ' list_b '],
        note: '  Tres bon pied gauche  ',
      );

      var entries = await repository.watchFavorites('recruiter_1').first;
      expect(entries.length, 1);
      expect(entries.first.playerUid, 'player_1');
      expect(entries.first.listIds, const ['list_a', 'list_b']);
      expect(entries.first.note, 'Tres bon pied gauche');

      await repository.saveFavorite(
        ownerUid: 'recruiter_1',
        playerUid: 'player_1',
        listIds: const ['list_b'],
        note: 'Vu en match U20',
      );

      entries = await repository.watchFavorites('recruiter_1').first;
      expect(entries.length, 1);
      expect(entries.first.listIds, const ['list_b']);
      expect(entries.first.note, 'Vu en match U20');

      await repository.removeFavorite(
        ownerUid: 'recruiter_1',
        playerUid: 'player_1',
      );
      entries = await repository.watchFavorites('recruiter_1').first;
      expect(entries, isEmpty);
    });

    test(
      'deleteList removes list doc and strips listId from affected players without deleting favorites',
      () async {
        final listA = await repository.createList(
          ownerUid: 'club_1',
          name: 'Prioritaires',
        );
        final listB = await repository.createList(
          ownerUid: 'club_1',
          name: 'A revoir',
        );

        await repository.saveFavorite(
          ownerUid: 'club_1',
          playerUid: 'p1',
          listIds: [listA.id, listB.id],
          note: 'Excellent pressing',
        );
        await repository.saveFavorite(
          ownerUid: 'club_1',
          playerUid: 'p2',
          listIds: [listA.id],
          note: 'Bon jeu de tete',
        );

        await repository.deleteList(
          ownerUid: 'club_1',
          listId: listA.id,
          affectedPlayerUids: const ['p1', 'p2'],
        );

        final lists = await repository.watchLists('club_1').first;
        expect(lists.map((l) => l.id), [listB.id]);

        final entries = await repository.watchFavorites('club_1').first;
        final byUid = {for (final e in entries) e.playerUid: e};
        expect(byUid['p1']?.listIds, [listB.id]);
        expect(byUid['p1']?.note, 'Excellent pressing');
        expect(byUid['p2']?.listIds, isEmpty);
        expect(byUid['p2']?.note, 'Bon jeu de tete');
      },
    );

    test(
      'fetchPublicPlayersByIds respects minor profile visibility and chunks over 10 ids',
      () async {
        for (var i = 0; i < 12; i++) {
          await firestore.collection('public_profiles').doc('adult_$i').set({
            'uid': 'adult_$i',
            'nom': 'Adult $i',
            'role': 'joueur',
            'isMinorProfile': false,
            'profilePublic': true,
          });
        }
        await firestore.collection('public_profiles').doc('minor_1').set({
          'uid': 'minor_1',
          'nom': 'Minor Talent',
          'role': 'joueur',
          'isMinorProfile': true,
          'minorProfileApproved': true,
          'profilePublic': true,
        });

        final ids = [
          ...List<String>.generate(12, (i) => 'adult_$i'),
          'minor_1',
          'deleted_player',
        ];

        final agentView =
            (await repository.fetchPublicPlayersByIds(
              ids,
              includeMinorProfiles: false,
            )).players;
        expect(agentView.length, 12);
        expect(agentView.containsKey('minor_1'), isFalse);
        expect(agentView.containsKey('deleted_player'), isFalse);

        final verifiedScoutView =
            (await repository.fetchPublicPlayersByIds(
              ids,
              includeMinorProfiles: true,
            )).players;
        expect(verifiedScoutView.length, 13);
        expect(verifiedScoutView['minor_1']?.nom, 'Minor Talent');
        expect(verifiedScoutView['minor_1']?.isPublishedProfile, isTrue);
      },
    );

    test(
      'fetchPublicPlayersByIds excludes a withheld tombstone and reports its reason',
      () async {
        await firestore.collection('public_profiles').doc('pending_1').set({
          'uid': 'pending_1',
          'role': 'joueur',
          'isMinorProfile': false,
          'allowMessages': false,
          'profileState': 'withheld',
          'profileWithholdReason': 'pending_review',
        });
        await firestore.collection('public_profiles').doc('adult_ok').set({
          'uid': 'adult_ok',
          'nom': 'Adult Ok',
          'role': 'joueur',
          'isMinorProfile': false,
          'profilePublic': true,
        });

        final hydration = await repository.fetchPublicPlayersByIds(
          const ['pending_1', 'adult_ok'],
          includeMinorProfiles: false,
        );
        expect(hydration.players.containsKey('pending_1'), isFalse);
        expect(hydration.players.containsKey('adult_ok'), isTrue);
        expect(
          hydration.withheldReasons['pending_1'],
          ProfileWithholdReason.pendingReview,
        );
        expect(hydration.withheldReasons.containsKey('adult_ok'), isFalse);
      },
    );

    test(
      'fetchPublicPlayersByIds isolates per-document permission-denied and rethrows transient errors',
      () async {
        final mockFirestore = _MockFirestore();
        final mockCollection = _MockCollection();
        final adultRef = _MockDocumentReference();
        final forbiddenRef = _MockDocumentReference();
        final transientRef = _MockDocumentReference();
        final adultSnap = _MockDocumentSnapshot();

        when(
          () => mockFirestore.collection('public_profiles'),
        ).thenReturn(mockCollection);
        when(() => mockCollection.doc('adult_ok')).thenReturn(adultRef);
        when(() => mockCollection.doc('minor_denied')).thenReturn(forbiddenRef);
        when(() => mockCollection.doc('offline_doc')).thenReturn(transientRef);

        when(() => adultSnap.exists).thenReturn(true);
        when(() => adultSnap.id).thenReturn('adult_ok');
        when(() => adultSnap.data()).thenReturn(<String, dynamic>{
          'uid': 'adult_ok',
          'nom': 'Adult Ok',
          'role': 'joueur',
          'isMinorProfile': false,
          'profilePublic': true,
        });
        when(() => adultRef.get()).thenAnswer((_) async => adultSnap);
        when(() => forbiddenRef.get()).thenThrow(
          FirebaseException(
            plugin: 'cloud_firestore',
            code: 'permission-denied',
          ),
        );
        when(() => transientRef.get()).thenThrow(
          FirebaseException(plugin: 'cloud_firestore', code: 'unavailable'),
        );

        final repo = FavoriteRepository(firestore: mockFirestore);
        final fetched = (await repo.fetchPublicPlayersByIds(
          const ['adult_ok', 'minor_denied'],
          includeMinorProfiles: false,
        )).players;
        expect(fetched.keys, const ['adult_ok']);
        expect(fetched['adult_ok']?.isPublishedProfile, isTrue);

        await expectLater(
          repo.fetchPublicPlayersByIds(
            const ['adult_ok', 'offline_doc'],
            includeMinorProfiles: false,
          ),
          throwsA(
            isA<FirebaseException>().having(
              (e) => e.code,
              'code',
              'unavailable',
            ),
          ),
        );
      },
    );
  });
}
