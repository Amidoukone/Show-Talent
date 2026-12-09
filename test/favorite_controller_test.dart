import 'dart:async';

import 'package:adfoot/controller/favorite_controller.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/users/favorite_repository.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

AppUser _makeUser({
  required String uid,
  required String role,
  bool verified = false,
  bool isMinor = false,
  bool minorApproved = false,
  bool profilePublic = true,
  bool authDisabled = false,
  // Soumis par defaut : un profil non soumis n'est decouvrable nulle part
  // dans l'app (voir hasSubmittedProfileForReview), donc un fixture "joueur
  // normal" doit l'etre sauf a tester explicitement ce cas-la.
  bool submitted = true,
}) {
  return AppUser(
    uid: uid,
    nom: 'User $uid',
    email: '$uid@example.com',
    role: role,
    photoProfil: '',
    estActif: true,
    authDisabled: authDisabled,
    emailVerified: true,
    profileVerified: verified,
    profileVerificationStatus: verified ? 'verified' : 'unverified',
    followers: 0,
    followings: 0,
    dateInscription: DateTime(2026, 1, 1),
    dernierLogin: DateTime(2026, 1, 1),
    followersList: const <String>[],
    followingsList: const <String>[],
    profilePublic: profilePublic,
    isMinorProfile: isMinor,
    minorProfileApproved: minorApproved,
    profileSubmittedAt: submitted ? DateTime(2026, 1, 1) : null,
  );
}

void main() {
  setUp(() => Get.testMode = true);
  tearDown(() => Get.reset());

  group('FavoriteController', () {
    test('uses the public projection for favorites without private review data', () async {
      final db = FakeFirebaseFirestore();
      final repo = FavoriteRepository(firestore: db);
      for (final uid in ['adult', 'minor', 'private']) {
        await db.collection('public_profiles').doc(uid).set({
          'role': 'joueur',
          'isMinorProfile': uid == 'minor',
          'profilePublic': uid != 'private',
          'profileVerificationStatus': 'unverified',
        });
      }
      final players = (await repo.fetchPublicPlayersByIds(
        ['adult', 'minor', 'private'],
        includeMinorProfiles: true,
      )).players;
      var viewer = _makeUser(uid: 'agent', role: 'agent');
      final ctrl = FavoriteController(
        repository: repo,
        currentUserResolver: () => viewer,
        userChangesStream: const Stream<AppUser?>.empty(),
        isBlockedResolver: (_) => false,
      );
      expect(ctrl.canFavoriteTarget(players['adult']!), isTrue);
      expect(ctrl.canFavoriteTarget(players['private']!), isFalse);
      expect(ctrl.canFavoriteTarget(players['minor']!), isFalse);
      viewer = _makeUser(uid: 'club', role: 'club', verified: true);
      expect(ctrl.canFavoriteTarget(players['minor']!), isTrue);
      expect(players['minor']!.minorProfileApproved, isFalse);
      expect(players['adult']!.profileSubmittedAt, isNull);
      expect(ctrl.canFavoriteTarget(AppUser.fromMap(players['adult']!.toMap())), isFalse);
    });

    test('allows only recruiter, agent and club roles', () {
      final firestore = FakeFirebaseFirestore();
      final repo = FavoriteRepository(firestore: firestore);

      for (final role in const ['recruteur', 'agent', 'club']) {
        final viewer = _makeUser(uid: 'u_$role', role: role);
        final ctrl = FavoriteController(
          repository: repo,
          currentUserResolver: () => viewer,
          userChangesStream: const Stream<AppUser?>.empty(),
          isBlockedResolver: (_) => false,
        );
        expect(ctrl.canUseFavorites, isTrue, reason: '$role should be allowed');
      }

      for (final role in const ['joueur', 'fan', 'coach']) {
        final viewer = _makeUser(uid: 'u_$role', role: role);
        final ctrl = FavoriteController(
          repository: repo,
          currentUserResolver: () => viewer,
          userChangesStream: const Stream<AppUser?>.empty(),
          isBlockedResolver: (_) => false,
        );
        expect(ctrl.canUseFavorites, isFalse, reason: '$role should be denied');
      }
    });

    test('enforces target eligibility including blocks and minor protection', () {
      final firestore = FakeFirebaseFirestore();
      final repo = FavoriteRepository(firestore: firestore);
      final adultPlayer = _makeUser(uid: 'p_adult', role: 'joueur');
      final privatePlayer = _makeUser(
        uid: 'p_priv',
        role: 'joueur',
        profilePublic: false,
      );
      final minorPlayer = _makeUser(
        uid: 'p_minor',
        role: 'joueur',
        isMinor: true,
        minorApproved: true,
      );
      final anotherAgent = _makeUser(uid: 'agent_2', role: 'agent');
      final unsubmittedPlayer = _makeUser(
        uid: 'p_unsubmitted',
        role: 'joueur',
        submitted: false,
      );

      final agent = _makeUser(uid: 'agent_1', role: 'agent', verified: true);
      final agentCtrl = FavoriteController(
        repository: repo,
        currentUserResolver: () => agent,
        userChangesStream: const Stream<AppUser?>.empty(),
        isBlockedResolver: (uid) => uid == 'p_blocked',
      );
      expect(agentCtrl.canFavoriteTarget(adultPlayer), isTrue);
      expect(agentCtrl.canFavoriteTarget(privatePlayer), isFalse);
      expect(agentCtrl.canFavoriteTarget(anotherAgent), isFalse);
      expect(agentCtrl.canFavoriteTarget(minorPlayer), isFalse);
      // Jamais soumis a l'examen : aucune projection publique nulle part,
      // donc pas plus favorisable qu'un profil prive. Miroir de
      // hasSubmittedProfileForReview() dans firestore.rules.
      expect(agentCtrl.canFavoriteTarget(unsubmittedPlayer), isFalse);
      expect(
        agentCtrl.canFavoriteTarget(_makeUser(uid: 'p_blocked', role: 'joueur')),
        isFalse,
      );

      final verifiedScout = _makeUser(
        uid: 'scout_1',
        role: 'recruteur',
        verified: true,
      );
      final scoutCtrl = FavoriteController(
        repository: repo,
        currentUserResolver: () => verifiedScout,
        userChangesStream: const Stream<AppUser?>.empty(),
        isBlockedResolver: (_) => false,
      );
      expect(scoutCtrl.canFavoriteTarget(minorPlayer), isTrue);
    });

    test(
      'creates lists, assigns players, updates notes and cleans up on list delete',
      () async {
        final firestore = FakeFirebaseFirestore();
        final repo = FavoriteRepository(firestore: firestore);
        final userChanges = StreamController<AppUser?>.broadcast();
        addTearDown(userChanges.close);

        final club = _makeUser(uid: 'club_1', role: 'club');
        final player = _makeUser(uid: 'player_1', role: 'joueur');

        await firestore.collection('public_profiles').doc('player_1').set({
          'uid': 'player_1',
          'nom': 'Moussa Diallo',
          'role': 'joueur',
          'isMinorProfile': false,
          'profilePublic': true,
        });

        final ctrl = FavoriteController(
          repository: repo,
          currentUserResolver: () => club,
          userChangesStream: userChanges.stream,
          isBlockedResolver: (_) => false,
        );
        ctrl.onInit();
        addTearDown(ctrl.onClose);

        final list = await ctrl.createList(
          name: 'Attaquants U20',
          description: 'Profils rapides',
        );
        expect(list, isNotNull);

        final saved = await ctrl.savePlayerFavorites(
          playerUid: player.uid,
          listIds: [list!.id, 'nonexistent_list'],
          note: 'Tres vif en 1 contre 1',
          playerSnapshot: player,
        );
        expect(saved, isTrue);
        expect(ctrl.isFavorite(player.uid), isTrue);
        expect(ctrl.countInList(list.id), 1);
        expect(ctrl.entryFor(player.uid)?.listIds, [list.id]);
        expect(ctrl.entryFor(player.uid)?.note, 'Tres vif en 1 contre 1');

        final deleted = await ctrl.deleteList(list.id);
        expect(deleted, isTrue);
        expect(ctrl.lists, isEmpty);
        // Player remains in "All favorites" with their private note intact.
        expect(ctrl.isFavorite(player.uid), isTrue);
        expect(ctrl.entryFor(player.uid)?.listIds, isEmpty);
        expect(ctrl.entryFor(player.uid)?.note, 'Tres vif en 1 contre 1');

        final removed = await ctrl.removeFavorite(player.uid);
        expect(removed, isTrue);
        expect(ctrl.isFavorite(player.uid), isFalse);
      },
    );

    test(
      'excludes blocked players consistently from counts and entries and evicts minors on verification loss',
      () async {
        final firestore = FakeFirebaseFirestore();
        final repo = FavoriteRepository(firestore: firestore);
        final userChanges = StreamController<AppUser?>.broadcast();
        addTearDown(userChanges.close);

        var currentViewer = _makeUser(
          uid: 'scout_1',
          role: 'recruteur',
          verified: true,
        );
        final blockedSet = <String>{};

        final adultPlayer = _makeUser(uid: 'p_adult', role: 'joueur');
        final minorPlayer = _makeUser(
          uid: 'p_minor',
          role: 'joueur',
          isMinor: true,
          minorApproved: true,
        );

        await firestore.collection('public_profiles').doc('p_adult').set({
          'uid': 'p_adult',
          'nom': 'Adult Player',
          'role': 'joueur',
          'isMinorProfile': false,
          'profilePublic': true,
        });
        await firestore.collection('public_profiles').doc('p_minor').set({
          'uid': 'p_minor',
          'nom': 'Minor Player',
          'role': 'joueur',
          'isMinorProfile': true,
          'minorProfileApproved': true,
          'profilePublic': true,
        });

        final ctrl = FavoriteController(
          repository: repo,
          currentUserResolver: () => currentViewer,
          userChangesStream: userChanges.stream,
          isBlockedResolver: blockedSet.contains,
        );
        ctrl.onInit();
        addTearDown(ctrl.onClose);

        final list = await ctrl.createList(name: 'Mercato');
        await ctrl.savePlayerFavorites(
          playerUid: adultPlayer.uid,
          listIds: [list!.id],
          note: '',
          playerSnapshot: adultPlayer,
        );
        await ctrl.savePlayerFavorites(
          playerUid: minorPlayer.uid,
          listIds: [list.id],
          note: '',
          playerSnapshot: minorPlayer,
        );

        expect(ctrl.totalFavoritesCount, 2);
        expect(ctrl.countInList(list.id), 2);
        expect(ctrl.playerCache.containsKey('p_minor'), isTrue);

        // Blocking a player immediately excludes them from counts and entries.
        blockedSet.add('p_adult');
        expect(ctrl.totalFavoritesCount, 1);
        expect(ctrl.countInList(list.id), 1);
        expect(ctrl.entriesInList(list.id).map((e) => e.playerUid), [
          'p_minor',
        ]);
        expect(ctrl.isFavorite('p_adult'), isFalse);

        // Losing verification immediately evicts minor profiles from cache.
        currentViewer = _makeUser(
          uid: 'scout_1',
          role: 'recruteur',
          verified: false,
        );
        userChanges.add(currentViewer);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(ctrl.playerCache.containsKey('p_minor'), isFalse);

        // Duplicate list name check is case- and accent-insensitive.
        expect(ctrl.hasListNamed('mercato'), isTrue);
        expect(ctrl.hasListNamed('  MERCATO  '), isTrue);
        expect(ctrl.hasListNamed('Mercato', excludingListId: list.id), isFalse);

        // Signing out resets all local state cleanly.
        userChanges.add(null);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(ctrl.lists, isEmpty);
        expect(ctrl.favoritesByPlayerUid, isEmpty);
        expect(ctrl.playerCache, isEmpty);
      },
    );
  });
}
