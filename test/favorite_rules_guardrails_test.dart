import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Favorites / shortlists architecture & security guardrails', () {
    late String rules;

    setUpAll(() {
      rules = File('firestore.rules').readAsStringSync();
    });

    test('firestore.rules restricts favorite_lists and favorites to owner recruiters/agents/clubs', () {
      expect(rules, contains('function canAccessFavoriteLists(ownerUid)'));
      expect(rules, contains('isOwner(ownerUid) && isRecruiterOrClub()'));
      expect(rules, contains('match /favorite_lists/{listId}'));
      expect(rules, contains('match /favorites/{playerUid}'));
      expect(rules, contains('function canFavoritePlayer(targetPlayerUid)'));
      expect(
        rules,
        contains('userDoc(targetPlayerUid).data.get("role", "") == "joueur"'),
      );
      expect(
        rules,
        contains('!isBlockedPair(request.auth.uid, targetPlayerUid)'),
      );
      expect(rules, contains('targetUserIsMinor(targetPlayerUid)'));
      expect(rules, contains('isVerifiedRecruiter()'));
      expect(
        rules,
        contains('hasSubmittedProfileForReview(targetPlayerUid)'),
        reason:
            'un profil majeur jamais soumis n\'a pas de projection publique '
            'et ne doit pas etre favorisable non plus',
      );
    });

    test('FavoriteController is permanently registered in AppBindings', () {
      final bindings = File('lib/config/app_bindings.dart').readAsStringSync();
      expect(
        bindings,
        contains(
          '_registerPermanent<FavoriteController>(() => FavoriteController())',
        ),
      );
    });

    test('account deletion automatically purges favorite subcollections via recursiveDelete', () {
      final adminActions = File(
        'functions/src/admin_account_actions.ts',
      ).readAsStringSync();
      expect(
        adminActions,
        contains('await db.recursiveDelete(db.collection("users").doc(uid));'),
      );
    });
  });
}
