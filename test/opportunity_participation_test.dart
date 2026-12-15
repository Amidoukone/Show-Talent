import 'package:adfoot/services/opportunity_participation.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'invalid memberships are isolated and only display fields are retained',
    () async {
      final events = FakeFirebaseFirestore().collection('events');
      final responses = {
        'valid': [
          {
            'uid': 'player',
            'email': 'private@example.invalid',
            'nom': 'Joueur',
          },
        ],
        'empty': [
          {'uid': ' '},
        ],
        'duplicate': [
          {'uid': 'same'},
          {'uid': 'same'},
        ],
        'invalid': [
          {'uid': 'player', 'photoProfil': 42},
        ],
      };
      for (final id in responses.keys) {
        await events.doc(id).set({
          'privateParticipation': true,
          'participantCount': 2,
        });
      }
      final result = await OpportunityParticipation.read(
        'events',
        (await events.get()).docs,
        call: (_, _, _) async => responses,
      );
      expect(result.keys, ['valid']);
      expect(result['valid']!.single.nom, 'Joueur');
      expect(result['valid']!.single.email, isEmpty);
    },
  );

  test('a missing private roster does not hide the other 39 or imply zero participants', () async {
    final events = FakeFirebaseFirestore().collection('events');
    for (var i = 0; i < 40; i++) {
      await events.doc('e$i').set({
        'privateParticipation': true,
        'participantCount': 1,
      });
    }
    final result = await OpportunityParticipation.read(
      'events',
      (await events.get()).docs,
      call: (kind, ids, action) async => {
        for (final id in ids) id: id == 'e7' ? null : <dynamic>[],
      },
    );
    expect(result.length, 39);
    expect(result.containsKey('e7'), isFalse);
    expect(result['e8'], isEmpty);
  });

  test(
    'private reads skip legacy and empty rows and batch unique IDs',
    () async {
      final events = FakeFirebaseFirestore().collection('events');
      await events.doc('legacy').set({'participants': []});
      await events.doc('empty').set({
        'privateParticipation': true,
        'participantCount': 0,
      });
      for (var i = 0; i < 51; i++) {
        await events.doc('event$i').set({
          'privateParticipation': true,
          if (i > 0) 'participantCount': 1,
        });
      }
      final docs = (await events.get()).docs;
      final sizes = <int>[];
      final result = await OpportunityParticipation.read(
        'events',
        [...docs, ...docs],
        call: (kind, ids, action) async {
          expect(kind, 'events');
          expect(action, 'read');
          sizes.add(ids.length);
          return {
            for (final id in ids)
              id: [
                {'uid': 'player-$id'},
              ],
          };
        },
      );
      expect(sizes, [50, 1]);
      expect(result.length, 52);
      expect(result.containsKey('legacy'), isFalse);
      expect(result['empty'], isEmpty);
      expect(result['event0']!.single.uid, 'player-event0');
    },
  );
}
