import 'package:adfoot/services/users/favorite_repository.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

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

        final agentView = await repository.fetchPublicPlayersByIds(
          ids,
          includeMinorProfiles: false,
        );
        expect(agentView.length, 12);
        expect(agentView.containsKey('minor_1'), isFalse);
        expect(agentView.containsKey('deleted_player'), isFalse);

        final verifiedScoutView = await repository.fetchPublicPlayersByIds(
          ids,
          includeMinorProfiles: true,
        );
        expect(verifiedScoutView.length, 13);
        expect(verifiedScoutView['minor_1']?.nom, 'Minor Talent');
      },
    );
  });
}
