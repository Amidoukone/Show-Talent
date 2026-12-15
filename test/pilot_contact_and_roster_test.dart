import 'package:adfoot/services/messaging_policy_service.dart';
import 'package:adfoot/services/clubs/club_link_repository.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('contact always resolves to Support regardless of legacy policy', () {
    for (final mode in [true, false]) {
      final policy = MessagingPolicy(
        mediatedOnly: mode,
        supportUids: const ['support'],
      );
      expect(policy.supportFor('sender'), 'support');
      expect(policy.isSupportConversation('sender', 'peer'), isFalse);
      expect(policy.isSupportConversation('sender', 'support'), isTrue);
      expect(policy.isSupportConversation('support', 'sender'), isTrue);
      expect(policy.supportFor('support'), isNull);
      expect(policy.supportFor(''), isNull);
    }
  });

  test('missing or invalid Support never falls back to a user', () {
    expect(MessagingPolicy.direct.supportFor('sender'), isNull);
    expect(MessagingPolicy.awaitingConfig.supportFor('sender'), isNull);
    const invalid = MessagingPolicy(supportUids: ['invalid/path']);
    expect(invalid.supportFor('sender'), isNull);
  });

  test('a late public projection updates the squad and respects withdrawal', () async {
    final db = FakeFirebaseFirestore();
    final repo = ClubLinkRepository(firestore: db);
    final doc = db.doc('public_profiles/player');
    final names = <String?>[];
    final sub = repo.watchConfirmedPlayerName('player').listen(names.add);
    addTearDown(sub.cancel);
    await pumpEventQueue();
    await doc.set({'nom': ' Awa '});
    await pumpEventQueue();
    await doc.update({'profileState': 'withheld'});
    await pumpEventQueue();
    expect(names, [null, 'Awa', null]);
  });
}
