import 'package:adfoot/l10n/video_ui_translations.dart';
import 'package:adfoot/services/users/user_repository.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:mocktail/mocktail.dart';

class _MockFirebaseFunctions extends Mock implements FirebaseFunctions {}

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
  // UserRepository's titles/messages resolve through GetX's `.tr`, which
  // needs Get.locale/Get.translations populated -- set directly (no widget
  // to pump in a pure test) so the assertions below check real French text,
  // not `.tr` silently falling back to the bare key.
  setUp(() {
    Get.testMode = true;
    Get.addTranslations(VideoUiTranslations().keys);
    Get.locale = const Locale('fr');
    Get.fallbackLocale = const Locale('fr');
  });
  tearDown(() {
    Get.clearTranslations();
    Get.reset();
  });

  group('UserRepository.evaluateUserData', () {
    test('flags a missing profile document', () {
      final decision = UserRepository.evaluateUserData(null);

      expect(decision.exists, isFalse);
      expect(decision.issue, UserAccessIssue.missingProfile);
      expect(decision.user, isNull);
      expect(decision.title, 'Compte indisponible');
      expect(decision.message, contains('plus disponible'));
    });

    test('blocks admin portal only roles on mobile', () {
      final decision = UserRepository.evaluateUserData({
        'uid': 'admin-1',
        'nom': 'Admin',
        'email': 'admin@adfoot.org',
        'role': 'admin',
      });

      expect(decision.exists, isTrue);
      expect(decision.issue, UserAccessIssue.adminPortalOnly);
      expect(decision.user?.uid, 'admin-1');
      expect(decision.title, 'Accès refusé');
      expect(decision.message, contains('administration Adfoot'));
    });

    test('blocks disabled accounts', () {
      final decision = UserRepository.evaluateUserData({
        'uid': 'user-1',
        'nom': 'Blocked User',
        'email': 'blocked@adfoot.org',
        'role': 'joueur',
        'authDisabled': true,
        'authDisabledReason': 'fraude détectée',
      });

      expect(decision.exists, isTrue);
      expect(decision.issue, UserAccessIssue.disabledAccount);
      expect(decision.title, 'Compte désactivé');
      expect(decision.user?.authDisabled, isTrue);
      expect(decision.message, contains('fraude détectée'));
    });

    test('ignores legacy block metadata on mobile access', () {
      final decision = UserRepository.evaluateUserData({
        'uid': 'user-2',
        'nom': 'Sanctioned User',
        'email': 'sanctioned@adfoot.org',
        'role': 'joueur',
        'estBloque': true,
        'blockMode': 'permanent',
        'authDisabled': false,
        'blockedReason': 'contenu non conforme',
      });

      expect(decision.exists, isTrue);
      expect(decision.issue, isNull);
    });

    test('allows managed roles when profile is valid', () {
      for (final role in const ['club', 'recruteur', 'agent']) {
        final decision = UserRepository.evaluateUserData({
          'uid': 'uid-$role',
          'nom': 'Compte $role',
          'email': '$role@adfoot.org',
          'role': role,
          'authDisabled': false,
        });

        expect(decision.exists, isTrue);
        expect(
          decision.issue,
          isNull,
          reason: 'Le role $role doit pouvoir se connecter sur mobile.',
        );
      }
    });
  });

  test('buildPublicSignupUser rejects any public signup', () {
    expect(
      () => UserRepository.buildPublicSignupUser(
        uid: 'player-1',
        nom: 'Moussa Traore',
        email: 'moussa@adfoot.org',
        role: 'joueur',
        phone: '70000000',
        now: DateTime.utc(2026, 4, 2, 10),
      ),
      throwsA(isA<StateError>()),
    );

    expect(
      () => UserRepository.buildPublicSignupUser(
        uid: 'club-1',
        nom: 'Club Privilegie',
        email: 'club@adfoot.org',
        role: 'club',
      ),
      throwsA(isA<StateError>()),
    );
  });

  group('UserRepository.fetchPublicUsersByIds', () {
    test('returns published adults while skipping missing and minor profiles', () async {
      final db = FakeFirebaseFirestore();
      await db.collection('public_profiles').doc('adult_1').set({
        'nom': 'Adult One',
        'role': 'joueur',
        'isMinorProfile': false,
        'profilePublic': true,
      });
      await db.collection('public_profiles').doc('minor_1').set({
        'nom': 'Minor One',
        'role': 'joueur',
        'isMinorProfile': true,
        'profilePublic': true,
      });

      final repo = UserRepository(
        firestore: db,
        functions: _MockFirebaseFunctions(),
      );
      final users = await repo.fetchPublicUsersByIds(const [
        'adult_1',
        'minor_1',
        'deleted_user',
      ]);

      expect(users.map((u) => u.uid), const ['adult_1']);
      expect(users.single.isPublishedProfile, isTrue);
    });

    test('isolates per-document permission-denied without failing the batch', () async {
      final mockFirestore = _MockFirestore();
      final mockCollection = _MockCollection();
      final adultRef = _MockDocumentReference();
      final deniedRef = _MockDocumentReference();
      final adultSnap = _MockDocumentSnapshot();

      when(
        () => mockFirestore.collection('public_profiles'),
      ).thenReturn(mockCollection);
      when(() => mockCollection.doc('adult_ok')).thenReturn(adultRef);
      when(() => mockCollection.doc('minor_denied')).thenReturn(deniedRef);
      when(() => adultSnap.exists).thenReturn(true);
      when(() => adultSnap.id).thenReturn('adult_ok');
      when(() => adultSnap.data()).thenReturn(<String, dynamic>{
        'nom': 'Adult Ok',
        'role': 'joueur',
        'isMinorProfile': false,
        'profilePublic': true,
      });
      when(() => adultRef.get()).thenAnswer((_) async => adultSnap);
      when(() => deniedRef.get()).thenThrow(
        FirebaseException(
          plugin: 'cloud_firestore',
          code: 'permission-denied',
        ),
      );

      final repo = UserRepository(
        firestore: mockFirestore,
        functions: _MockFirebaseFunctions(),
      );
      final users = await repo.fetchPublicUsersByIds(const [
        'adult_ok',
        'minor_denied',
      ]);

      expect(users.map((u) => u.uid), const ['adult_ok']);
      expect(users.single.isPublishedProfile, isTrue);
    });
  });
}
