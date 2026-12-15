import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'dart:typed_data';

import 'package:adfoot/models/profile_withhold_reason.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/models/video.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:adfoot/config/app_environment.dart';
import 'package:adfoot/services/callable_auth_guard.dart';

import '../app_logger.dart';
import '../app_check_service.dart';

class ProfileFieldDelete {
  const ProfileFieldDelete._();
}

class _ProfileNestedFieldDelete {
  const _ProfileNestedFieldDelete();
}

class ProfilePatchWriteResult {
  const ProfilePatchWriteResult({required this.appliedPatch});

  final Map<String, dynamic> appliedPatch;
}

class CvUploadValidationException implements Exception {
  const CvUploadValidationException(this.messageKey);

  /// GetX translation key, never display copy. This repository has no
  /// `BuildContext` and must not pick a language: until 1.0.7+52 it carried
  /// the French sentence itself, so an English user who uploaded a rejected
  /// CV read a translated title above an untranslated body. The single
  /// consumer, `ProfileController.uploadCvPdf`, resolves it with `.tr` at
  /// the point where it is actually shown.
  final String messageKey;

  @override
  String toString() => messageKey;
}

/// Same shape as [CvUploadValidationException], kept as its own type rather
/// than reused: the class name is part of what a reader trusts when they see
/// it thrown from passport code, and "Cv" in a passport error path would be
/// exactly the kind of mismatch that gets copy-pasted wrong later.
class PassportUploadValidationException implements Exception {
  const PassportUploadValidationException(this.messageKey);

  final String messageKey;

  @override
  String toString() => messageKey;
}

/// Même forme que les deux exceptions ci-dessus, et son propre type pour la
/// même raison : le nom de la classe fait partie de ce qu'un lecteur croit
/// quand il la voit levée depuis le dépôt d'une pièce de statut.
class ContractProofUploadValidationException implements Exception {
  const ContractProofUploadValidationException(this.messageKey);

  final String messageKey;

  @override
  String toString() => messageKey;
}

class ProfileVideoCursor {
  const ProfileVideoCursor._(this.snapshot);

  final DocumentSnapshot<Map<String, dynamic>> snapshot;
}

class ProfileVideoPage {
  const ProfileVideoPage({
    required this.videos,
    required this.cursor,
    required this.fetchedCount,
  });

  final List<Video> videos;
  final ProfileVideoCursor? cursor;
  final int fetchedCount;
}

typedef AppCheckReadyCallback = Future<bool> Function({
  required bool forceRefresh,
  Duration? timeout,
});

class _SanitizedProfilePatch {
  const _SanitizedProfilePatch({
    required this.firestorePatch,
    required this.localPatch,
  });

  final Map<String, dynamic> firestorePatch;
  final Map<String, dynamic> localPatch;
}

class ProfileRepository {
  ProfileRepository({
    FirebaseFirestore? firestore,
    FirebaseStorage? storage,
    FirebaseAuth? auth,
    FirebaseFunctions? functions,
    AppCheckReadyCallback? appCheckReady,
  }) : _firestore = firestore ?? FirebaseFirestore.instance,
       _storageOverride = storage,
       _authOverride = auth,
       _functionsOverride = functions,
       _appCheckReady = appCheckReady ?? _defaultAppCheckReady;

  static const ProfileFieldDelete deleteField = ProfileFieldDelete._();
  static const Duration firestoreReadTimeout = Duration(seconds: 20);
  static const Duration firestoreWriteTimeout = Duration(seconds: 30);
  static const Duration storageWriteTimeout = Duration(seconds: 90);
  // Firestore/Storage attach the current Firebase Auth token themselves. This
  // preflight only verifies that a matching signed-in user is still present;
  // it must not force a network token refresh before every profile write.
  static const Duration authRefreshTimeout = Duration(seconds: 10);
  // Only bounds the background warm-up in _warmUpAppCheckForWrite(); no write
  // ever waits on it.
  static const Duration appCheckWriteTimeout = Duration(seconds: 6);
  static const int maxCvPdfBytes = 5 * 1024 * 1024;
  // Meme plafond que la photo de passeport : une piece est souvent
  // photographiee, et un scan de deux pages depasse vite cinq megaoctets.
  static const int maxContractProofBytes = 8 * 1024 * 1024;
  static const String _profileInvalidationReason = 'profile_updated_by_user';
  static const List<int> _pdfHeader = <int>[0x25, 0x50, 0x44, 0x46, 0x2D];
  static const Set<String> _advancedProfileKeys = {
    'playerProfile',
    'clubProfile',
    'agentProfile',
    'eventOrganizerProfile',
  };
  static const _deleteNestedProfileField = _ProfileNestedFieldDelete();
  static const Set<String> _trustSensitiveProfileKeys = {
    'nom',
    'phone',
    'languages',
    'bio',
    'birthDate',
    'position',
    'team',
    'clubActuel',
    'nombreDeMatchs',
    'buts',
    'assistances',
    'performances',
    'nomClub',
    'ligue',
    'entreprise',
    'nombreDeRecrutements',
    'country',
    'city',
    'region',
    'openToOpportunities',

    // Les faits footballistiques types.
    //
    // Leur absence ici n'etait pas un detail cosmetique : la regle
    // `verifiedOwnerProfileChangeIsInvalidated()` refuse l'ecriture d'un
    // profil verifie qui touche a l'un de ces champs sans porter la remise a
    // zero de la verification. Comme cette liste decide si le client joint
    // cette remise a zero, un joueur verifie qui corrigeait son poste, son
    // club ou ses statistiques voyait sa sauvegarde refusee -- et le
    // formulaire lui repondait de se reconnecter, ce qui n'y changeait rien.
    //
    // La liste doit rester le miroir exact de `ownerProfileTrustFieldsChanged()`
    // dans firestore.rules ; un test compare les deux et casse si l'une avance
    // sans l'autre.
    'nationalities',
    'positionCodes',
    'strongFoot',
    'heightCm',
    'weightKg',
    'contractStatus',
    'contractEndDate',
    'currentClubName',
    'currentClubLevel',
    'currentSeason',
    'seasonHistory',
    'clubLevel',
    'clubAgeCategories',
    'clubFederationId',
    'agentLicenceNumber',
    'agentLicenceCountry',
    'agentCountries',

    'playerProfile',
    'clubProfile',
    'agentProfile',
    'eventOrganizerProfile',
    'photoProfil',
    'cvUrl',
  };
  // Fields that must land in users/{uid}/private/contact instead of the
  // main doc. Still trust-sensitive (see above) — moving where a field is
  // physically stored doesn't change whether editing it should invalidate
  // an existing verification. cvUrl is a non-tokenized gs:// reference on
  // the main doc; Storage rules still authorize the actual download.
  static const Set<String> _privateContactKeys = {'phone', 'birthDate'};

  final FirebaseFirestore _firestore;
  final FirebaseStorage? _storageOverride;
  final FirebaseAuth? _authOverride;
  final FirebaseFunctions? _functionsOverride;
  final AppCheckReadyCallback _appCheckReady;

  FirebaseFunctions get _functions =>
      _functionsOverride ??
      FirebaseFunctions.instanceFor(
        region: AppEnvironmentConfig.functionsRegion,
      );

  CollectionReference<Map<String, dynamic>> get _usersCollection =>
      _firestore.collection('users');

  CollectionReference<Map<String, dynamic>> get _publicProfilesCollection =>
      _firestore.collection('public_profiles');

  CollectionReference<Map<String, dynamic>> get _videosCollection =>
      _firestore.collection('videos');

  DocumentReference<Map<String, dynamic>> _privateContactDoc(String uid) =>
      _usersCollection.doc(uid).collection('private').doc('contact');

  FirebaseStorage get _storage => _storageOverride ?? FirebaseStorage.instance;

  FirebaseAuth get _auth => _authOverride ?? FirebaseAuth.instance;

  String? get currentAuthUid => _auth.currentUser?.uid;

  static Future<bool> _defaultAppCheckReady({
    required bool forceRefresh,
    Duration? timeout,
  }) {
    return AppCheckService.ensureReady(
      forceRefresh: forceRefresh,
      timeout: timeout,
    );
  }

  // Fire-and-forget. App Check is UNENFORCED on both firestore.googleapis.com
  // and firebasestorage.googleapis.com for this project, so a token is not
  // required for any write below — it is only nudged along so the token is
  // fresher for the callables that do read it.
  //
  // This used to *await* a token and throw
  // "Connexion sécurisée indisponible" when none arrived. That turned a
  // service Firestore does not even consult into a hard blocker on saving a
  // profile, uploading a photo or attaching a CV, on every device where Play
  // Integrity attestation fails.
  void _warmUpAppCheckForWrite() {
    unawaited(
      _appCheckReady(forceRefresh: false, timeout: appCheckWriteTimeout),
    );
  }

  Future<void> _ensureAuthenticatedOwner(String uid) async {
    final currentUser = _auth.currentUser;
    if (currentUser == null || currentUser.uid != uid) {
      throw FirebaseException(
        plugin: 'firebase_auth',
        code: 'permission-denied',
        message: 'Authenticated profile owner required.',
      );
    }

    _warmUpAppCheckForWrite();

    try {
      await currentUser.getIdToken().timeout(authRefreshTimeout);
    } on TimeoutException catch (error, stackTrace) {
      _logAuthTokenWarmupWarning(error, stackTrace);
    } on FirebaseException catch (error, stackTrace) {
      if (!_isTransientAuthTokenRefreshError(error)) {
        rethrow;
      }
      _logAuthTokenWarmupWarning(error, stackTrace);
    }
  }

  static void _logAuthTokenWarmupWarning(Object error, StackTrace? stackTrace) {
    developer.log(
      'auth token warm-up warning; continuing with Firebase SDK token handling',
      name: 'ProfileRepository._ensureAuthenticatedOwner',
      error: error,
      stackTrace: stackTrace,
    );
  }

  static bool _isTransientAuthTokenRefreshError(FirebaseException error) {
    switch (error.code) {
      case 'network-request-failed':
      case 'timeout':
      case 'too-many-requests':
      case 'internal-error':
      case 'unknown':
        return true;
      default:
        return false;
    }
  }

  static bool isPermissionDenied(Object error) {
    return error is FirebaseException && error.code == 'permission-denied';
  }

  static bool isUnauthorized(Object error) {
    return error is FirebaseException && error.code == 'unauthorized';
  }

  /// The window between "signed in" and "Firestore knows it".
  ///
  /// Distinguished from a real authorization failure: the credential is on its
  /// way, not refused. Worth waiting out rather than reporting.
  static bool isTransientAuthPropagation(Object error) {
    return error is FirebaseException && error.code == 'unauthenticated';
  }

  static bool isTransientFirestoreError(Object error) {
    // Plain Dart TimeoutExceptions (from the .timeout() wrappers used
    // throughout this class, e.g. _ensureAuthenticatedOwner's token
    // refresh) aren't FirebaseExceptions, so without this check a slow
    // network hop fell through to the generic "Impossible de mettre a
    // jour le profil" dead-end instead of the actionable "Connexion
    // instable" message.
    if (error is TimeoutException) {
      return true;
    }

    if (error is! FirebaseException) {
      return false;
    }

    switch (error.code) {
      case 'unavailable':
      case 'deadline-exceeded':
      case 'aborted':
      case 'cancelled':
      case 'resource-exhausted':
      case 'internal':
        return true;
      // Firestore reports 'unauthenticated' while the ID token has not
      // reached its client yet — routinely for a second or two after a fresh
      // sign-in, and reliably after the user clears app data and signs back
      // in. It matched none of the buckets here, so it fell through to the
      // generic "Chargement du profil impossible" dead end: no retry offered,
      // no explanation, on a session that was about to be perfectly valid.
      //
      // A genuinely signed-out user also produces this, and treating it as
      // transient costs nothing there: the auth state listener routes them to
      // login regardless of what this message says.
      case 'unauthenticated':
        return true;
    }

    final message = error.message?.toLowerCase() ?? '';
    return message.contains('i/o error') ||
        message.contains('software caused connection abort') ||
        message.contains('connection abort') ||
        message.contains('network') ||
        message.contains('socket') ||
        message.contains('timeout');
  }

  /// [includePrivateFields] also fetches users/{uid}/private/contact
  /// (phone/birthDate/cvUrl) and merges it in. Only pass true for the
  /// signed-in owner's own uid or an admin session — the rules reject that
  /// read for anyone else, so requesting it for a third-party profile would
  /// just produce a noisy permission-denied for no reason.
  Future<AppUser?> fetchUser(
    String uid, {
    bool includePrivateFields = false,
  }) async {
    // Started before the main doc is awaited, not after: it only needs
    // `uid`, never the main doc's content, so the two reads have no
    // dependency on each other and don't need to be sequential. Halves the
    // network latency of loading your own profile (the common case, since
    // includePrivateFields is only true for the signed-in user's own uid).
    final privateContactFuture = includePrivateFields
        ? _fetchPrivateContact(uid)
        : null;

    final source = includePrivateFields
        ? _usersCollection
        : _publicProfilesCollection;
    final ref = source.doc(uid);
    var doc = await _getWithRetry(ref);
    // Projection creation is asynchronous after a club link or invitation.
    // Retry absence only, never bypass an explicit withheld projection.
    if (!includePrivateFields && !doc.exists) {
      await Future<void>.delayed(const Duration(milliseconds: 650));
      doc = await _getWithRetry(ref, source: Source.server);
    }
    if (!doc.exists) {
      return null;
    }

    final data = doc.data();
    if (data == null) {
      return null;
    }

    // A third-party public_profiles document can now exist as a withheld
    // tombstone (see withheldProjection() in
    // functions/src/public_profile_projection.ts) rather than a publishable
    // profile -- distinct from the document being entirely absent, which
    // still means "not found" above. Must be checked before
    // AppUser.fromPublicProfile, which would otherwise tolerate the sparse
    // tombstone fields and silently build a bogus profile ("Nom inconnu").
    if (!includePrivateFields) {
      if (data['profileState'] == 'withheld') {
        throw ProfileWithheldException(
          profileWithholdReasonFromWire(data['profileWithholdReason']),
        );
      }
      return AppUser.fromPublicProfile(data);
    }
    final privateContact = await privateContactFuture;
    return AppUser.fromMap(data, privateContact: privateContact);
  }

  AppUser? _parseUserSafely(
    Map<String, dynamic> data, {
    Map<String, dynamic>? privateContact,
    required String source,
    bool publicProfile = false,
  }) {
    try {
      return publicProfile
          ? AppUser.fromPublicProfile(data)
          : AppUser.fromMap(data, privateContact: privateContact);
    } catch (error, stackTrace) {
      // Returning null here is what puts "Profil indisponible" on screen, and
      // `developer.log` never left the device — so the one place that knows
      // *why* the profile is unavailable said nothing that could be read
      // afterwards.
      AppLogger.warning(
        'profile unavailable; its document did not parse',
        source: 'profile/parse',
        error: error,
        stackTrace: stackTrace,
        metadata: <String, dynamic>{'origin': source},
      );
      return null;
    }
  }

  Stream<AppUser?> watchUser(String uid, {bool includePrivateFields = false}) {
    if (!includePrivateFields) {
      return _publicProfilesCollection.doc(uid).snapshots().map((snapshot) {
        final data = snapshot.data();
        if (!snapshot.exists || data == null) {
          return null;
        }
        // Same tombstone exclusion as fetchUser above. A null emission here
        // is a no-op to the listener in
        // ProfileController._startUserListener (it keeps whatever was
        // already on screen), exactly as it already was when this withheld
        // profile was still a deleted document instead of a tombstone.
        if (data['profileState'] == 'withheld') {
          return null;
        }
        return _parseUserSafely(data, publicProfile: true, source: 'ProfileRepository.watchUser');
      });
    }

    return _watchUserWithPrivateContact(uid);
  }

  // phone/birthDate live in users/{uid}/private/contact (see
  // _privateContactKeys), a *subcollection* document. Firestore listeners on
  // the parent users/{uid} document never fire for a subcollection-only
  // write, so a single doc(uid).snapshots().asyncMap(...) — which only
  // re-fetches the private doc reactively when the parent doc itself also
  // changes — silently goes stale after a phone/birthDate-only edit. Listen
  // to both documents and re-emit a combined AppUser whenever either changes.
  Stream<AppUser?> _watchUserWithPrivateContact(String uid) {
    late final StreamController<AppUser?> controller;
    StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? userSub;
    StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? contactSub;

    bool hasUserSnapshot = false;
    bool userExists = false;
    Map<String, dynamic>? userData;
    Map<String, dynamic>? privateContact;

    void emit() {
      if (!hasUserSnapshot) {
        return;
      }
      if (!userExists || userData == null) {
        controller.add(null);
        return;
      }
      controller.add(
        _parseUserSafely(
          userData!,
          privateContact: privateContact,
          source: 'ProfileRepository.watchUser',
        ),
      );
    }

    controller = StreamController<AppUser?>.broadcast(
      onListen: () {
        userSub = _usersCollection.doc(uid).snapshots().listen((snapshot) {
          hasUserSnapshot = true;
          userExists = snapshot.exists;
          userData = snapshot.data();
          emit();
        }, onError: controller.addError);
        contactSub = _privateContactDoc(uid).snapshots().listen((snapshot) {
          privateContact = snapshot.data();
          emit();
        }, onError: controller.addError);
      },
      onCancel: () async {
        await userSub?.cancel();
        await contactSub?.cancel();
      },
    );

    return controller.stream;
  }

  /// Supplementary contact fields, never a reason to fail the profile.
  ///
  /// `users/{uid}/private/contact` holds phone and birth date — extras shown
  /// on your own profile. This read used to propagate, so a hiccup on that
  /// one subdocument threw straight out of [fetchUser] and left the caller
  /// with no user at all: the whole screen collapsed to "Profil indisponible"
  /// over a phone number. Only [fetchUser] with `includePrivateFields` (i.e.
  /// your own profile) even reaches here, so the failure was invisible on
  /// everyone else's profile and hit exactly the owner.
  ///
  /// UserRepository's counterpart already swallowed this; the two are now
  /// consistent. Degrading to a profile without the private extras beats
  /// showing no profile.
  Future<Map<String, dynamic>?> _fetchPrivateContact(String uid) async {
    try {
      final doc = await _getWithRetry(_privateContactDoc(uid));
      return doc.data();
    } catch (error, stackTrace) {
      developer.log(
        'ProfileRepository private contact unavailable for $uid',
        name: 'ProfileRepository._fetchPrivateContact',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  Future<void> saveUserProfile(AppUser updatedUser) async {
    final data = updatedUser.toMap();
    await _appendVerificationInvalidationIfCurrentProfileIsVerified(
      uid: updatedUser.uid,
      firestorePatch: data,
    );

    final privateContact = updatedUser.toPrivateContactMap();

    if (data.containsKey('profileVerificationInvalidatedAt')) {
      // The private/contact rule refuses phone/birthDate changes while the
      // profile is still verified, and can't see this parent-doc write's
      // pending value if both land in the same batch (see
      // contactOwnerProfileVerified() in firestore.rules). Commit the
      // invalidation first so the contact write below is evaluated against
      // an already-reset profile.
      await _usersCollection
          .doc(updatedUser.uid)
          .set(data, SetOptions(merge: true))
          .timeout(firestoreWriteTimeout);
      await _privateContactDoc(updatedUser.uid)
          .set(privateContact, SetOptions(merge: true))
          .timeout(firestoreWriteTimeout);
      return;
    }

    final batch = _firestore.batch()
      ..set(
        _usersCollection.doc(updatedUser.uid),
        data,
        SetOptions(merge: true),
      )
      ..set(
        _privateContactDoc(updatedUser.uid),
        privateContact,
        SetOptions(merge: true),
      );

    return batch.commit().timeout(firestoreWriteTimeout);
  }

  Future<ProfilePatchWriteResult> updateProfilePatch(
    String uid,
    Map<String, dynamic> patch,
  ) async {
    await _ensureAuthenticatedOwner(uid);

    if (patch.isEmpty) {
      return const ProfilePatchWriteResult(appliedPatch: <String, dynamic>{});
    }

    final sanitized = _sanitizePatch(patch);
    if (sanitized.firestorePatch.isEmpty) {
      return const ProfilePatchWriteResult(appliedPatch: <String, dynamic>{});
    }

    final firestorePatch = Map<String, dynamic>.from(sanitized.firestorePatch);
    final localPatch = Map<String, dynamic>.from(sanitized.localPatch);
    Map<String, dynamic>? existingData;
    Future<Map<String, dynamic>> loadExistingData() async {
      if (existingData != null) {
        return existingData!;
      }

      // Source.server, not the default serverAndCache: this result decides
      // whether the profile is *currently* verified, which in turn decides
      // whether this write includes the verification-reset fields the
      // Firestore rule requires. A stale cached "not verified" read (silent
      // fallback on a flaky connection) would omit them while the rule
      // evaluates the real (verified) server state -- rejecting the whole
      // write with permission-denied even for an innocuous nom/bio edit.
      final doc = await _getWithRetry(
        _usersCollection.doc(uid),
        source: Source.server,
      );
      existingData = doc.data() ?? <String, dynamic>{};
      return existingData!;
    }

    final needsDeepMerge = firestorePatch.keys.any(
      _advancedProfileKeys.contains,
    );
    if (needsDeepMerge) {
      final existing = await loadExistingData();

      for (final key in _advancedProfileKeys) {
        if (!firestorePatch.containsKey(key)) {
          continue;
        }

        final incomingLocal = localPatch[key];
        if (incomingLocal is ProfileFieldDelete || incomingLocal is! Map) {
          continue;
        }

        final old = existing[key];
        final merged = _deepMergeMap(
          old is Map ? Map<String, dynamic>.from(old) : <String, dynamic>{},
          Map<String, dynamic>.from(incomingLocal),
        );
        final cleaned = _pruneEmptyProfileMap(merged);
        firestorePatch.remove(key);
        if (cleaned.isEmpty) {
          firestorePatch[key] = FieldValue.delete();
          localPatch[key] = deleteField;
        } else {
          firestorePatch.addAll(
            _flattenAdvancedProfilePatch(
              profileKey: key,
              incoming: Map<String, dynamic>.from(incomingLocal),
              cleaned: cleaned,
            ),
          );
          localPatch[key] = cleaned;
        }
      }
    }

    if (firestorePatch.keys.any(_isTrustSensitivePatchKey)) {
      await _appendVerificationInvalidationIfCurrentProfileIsVerified(
        uid: uid,
        firestorePatch: firestorePatch,
        localPatch: localPatch,
        existingData: await loadExistingData(),
      );
    }

    final privatePatch = <String, dynamic>{};
    for (final key in _privateContactKeys) {
      if (firestorePatch.containsKey(key)) {
        privatePatch[key] = firestorePatch.remove(key);
      }
    }

    if (privatePatch.isNotEmpty &&
        firestorePatch.containsKey('profileVerificationInvalidatedAt')) {
      // See the matching comment in saveUserProfile(): the private/contact
      // rule can't observe this parent-doc write's pending value if both
      // land in the same batch, so commit the invalidation first.
      await _usersCollection
          .doc(uid)
          .update(firestorePatch)
          .timeout(firestoreWriteTimeout);
      await _privateContactDoc(uid)
          .set(privatePatch, SetOptions(merge: true))
          .timeout(firestoreWriteTimeout);
      return ProfilePatchWriteResult(appliedPatch: localPatch);
    }

    final batch = _firestore.batch();
    if (firestorePatch.isNotEmpty) {
      batch.update(_usersCollection.doc(uid), firestorePatch);
    }
    if (privatePatch.isNotEmpty) {
      batch.set(_privateContactDoc(uid), privatePatch, SetOptions(merge: true));
    }
    await batch.commit().timeout(firestoreWriteTimeout);

    return ProfilePatchWriteResult(appliedPatch: localPatch);
  }

  Future<String> updateProfilePhoto(String uid, String photoPath) async {
    await _ensureAuthenticatedOwner(uid);

    final ref = _storage.ref('profilePhotos/$uid');
    await ref
        .putFile(File(photoPath), SettableMetadata(contentType: 'image/jpeg'))
        .timeout(storageWriteTimeout);
    final url = await ref.getDownloadURL().timeout(firestoreReadTimeout);

    final patch = <String, dynamic>{'photoProfil': url};
    await _appendVerificationInvalidationIfCurrentProfileIsVerified(
      uid: uid,
      firestorePatch: patch,
    );

    await _usersCollection
        .doc(uid)
        .update(patch)
        .timeout(firestoreWriteTimeout);

    return url;
  }

  static const List<int> _pngHeader = [
    0x89,
    0x50,
    0x4E,
    0x47,
    0x0D,
    0x0A,
    0x1A,
    0x0A,
  ];

  /// Reads only the first few bytes of [file] to tell JPEG from PNG from
  /// anything else, without loading the whole file into memory.
  ///
  /// The extension on the Storage object is not decoration: `passportViewPage`
  /// (functions/src/passport_view.ts) infers the expected content type from
  /// it and then checks the real file's magic bytes against that expectation
  /// before ever serving it. Uploading a PNG under a hardcoded `.jpg` name --
  /// what this method did before this check existed -- passed every rule
  /// (storage.rules only looks at the *declared* content-type, which was also
  /// hardcoded to match) and then 404'd forever the first time anyone opened
  /// the view link, with no error ever shown to the player who uploaded it.
  /// `ImagePicker.pickImage(source: ImageSource.gallery)` can return a PNG --
  /// an Android screenshot, a scan saved from another app -- so the format
  /// cannot be assumed the way [updateProfilePhoto] assumes it for the
  /// avatar, where nothing downstream re-validates bytes against a label.
  @visibleForTesting
  static Future<String> detectPassportImageExtensionForTests(File file) =>
      _detectPassportImageExtension(file);

  static Future<String> _detectPassportImageExtension(File file) async {
    final raf = await file.open();
    try {
      final header = await raf.read(_pngHeader.length);
      if (header.length >= 3 &&
          header[0] == 0xFF &&
          header[1] == 0xD8 &&
          header[2] == 0xFF) {
        return 'jpg';
      }
      if (header.length == _pngHeader.length) {
        var isPng = true;
        for (var i = 0; i < _pngHeader.length; i++) {
          if (header[i] != _pngHeader[i]) {
            isPng = false;
            break;
          }
        }
        if (isPng) return 'png';
      }
      throw const PassportUploadValidationException(
        'profilePassportErrorUnsupportedFormat',
      );
    } finally {
      await raf.close();
    }
  }

  /// Uploads a passport photo, never a tokenized download URL.
  ///
  /// Simpler than [uploadCvPdf] on purpose: this is an image, the same shape
  /// of upload as [updateProfilePhoto], not a PDF needing byte-level
  /// validation -- except for the format check above, which exists for a
  /// narrower reason than the CV's: not to reject bad input, but to make the
  /// Storage object's extension actually match its bytes, which is what
  /// [createPassportViewUrl]'s server-side magic-byte check depends on.
  ///
  /// The URL itself borrows from the CV path -- `gs://bucket/path`, never
  /// `getDownloadURL()` -- because unlike the avatar this field is read by a
  /// verified recruiter, not the world, and a tokenized URL would let that
  /// recruiter keep viewing it forever even after access was revoked.
  ///
  /// Deliberately does **not** call
  /// `_appendVerificationInvalidationIfCurrentProfileIsVerified`: that reset
  /// exists because a new photo or CV can change the football evidence a
  /// verifier judged. A passport photo certifies identity, not a football
  /// fact, so replacing it must not touch the "Vérifié par Adfoot" badge.
  Future<String> uploadPassportPhoto(String uid, String photoPath) async {
    await _ensureAuthenticatedOwner(uid);

    final file = File(photoPath);
    final extension = await _detectPassportImageExtension(file);
    final contentType = extension == 'png' ? 'image/png' : 'image/jpeg';
    final fileName =
        'passport_${DateTime.now().millisecondsSinceEpoch}.$extension';
    final ref = _storage.ref('identityDocuments/$uid/$fileName');
    final uploadTask = await ref
        .putFile(file, SettableMetadata(contentType: contentType))
        .timeout(storageWriteTimeout);

    final url = 'gs://${uploadTask.ref.bucket}/${uploadTask.ref.fullPath}';

    await _usersCollection
        .doc(uid)
        .update({'passportPhotoUrl': url})
        .timeout(firestoreWriteTimeout);

    return url;
  }

  Future<void> deletePassportPhoto(
    String uid, {
    String? passportPhotoUrl,
  }) async {
    await _ensureAuthenticatedOwner(uid);

    await _usersCollection
        .doc(uid)
        .update({'passportPhotoUrl': FieldValue.delete()})
        .timeout(firestoreWriteTimeout);

    if (passportPhotoUrl != null && passportPhotoUrl.isNotEmpty) {
      try {
        await _storage
            .refFromURL(passportPhotoUrl)
            .delete()
            .timeout(storageWriteTimeout);
      } catch (cleanupError, cleanupStackTrace) {
        developer.log(
          'deletePassportPhoto storage cleanup warning',
          name: 'ProfileRepository.deletePassportPhoto',
          error: cleanupError,
          stackTrace: cleanupStackTrace,
        );
      }
    }
  }

  /// Creates a short-lived, authorized adfoot.org link. The browser never
  /// receives a persistent Firebase Storage download token. Mirrors
  /// [createCvViewUrl] exactly -- same callable shape, same URL validation.
  Future<String> createPassportViewUrl(String ownerUid) async {
    final uid = ownerUid.trim();
    if (uid.isEmpty) {
      throw const PassportUploadValidationException(
        'profilePassportErrorProfileInvalid',
      );
    }
    final callable = _functions.httpsCallable(
      'createPassportViewLink',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
    );
    final result =
        await CallableAuthGuard.callDataWithHttpFallback<Map<String, dynamic>>(
          callable,
          'createPassportViewLink',
          {'ownerUid': uid},
        );
    final rawUrl = result['url']?.toString() ?? '';
    final uri = Uri.tryParse(rawUrl);
    if (uri == null ||
        uri.scheme != 'https' ||
        !AppEnvironmentConfig.videoShareAllowedHosts.contains(
          uri.host.toLowerCase(),
        ) ||
        uri.pathSegments.length != 3 ||
        uri.pathSegments[0] != 'passport' ||
        uri.pathSegments[1] != 'view' ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(uri.pathSegments[2]) ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const PassportUploadValidationException(
        'profilePassportErrorLinkInvalid',
      );
    }
    return uri.toString();
  }

  /// Dépose la pièce qui justifie un statut contractuel, et la soumet.
  ///
  /// Deux temps, et dans cet ordre : le fichier part vers l'espace privé du
  /// joueur, puis le callable enregistre la pièce en attente d'examen. Le
  /// document utilisateur n'est jamais écrit ici — `contractStatusProof` est
  /// refusé au client par firestore.rules, et c'est ce refus qui donne sa
  /// valeur au statut publié : un titulaire qui pourrait y écrire
  /// « approuvé » rendrait l'examen décoratif.
  ///
  /// La référence stockée est un chemin `gs://`, jamais un lien de
  /// téléchargement porteur de jeton, pour la même raison que le CV et la
  /// photo de passeport : un jeton resterait ouvert après le retrait de
  /// l'accès.
  Future<void> submitContractStatusProof(String uid, String filePath) async {
    await _ensureAuthenticatedOwner(uid);

    final file = File(filePath);
    final extension = await _detectContractProofExtension(file);
    final size = await file.length();
    if (size <= 0 || size > maxContractProofBytes) {
      throw const ContractProofUploadValidationException(
        'profileContractProofErrorTooLarge',
      );
    }

    final contentType = switch (extension) {
      'pdf' => 'application/pdf',
      'png' => 'image/png',
      _ => 'image/jpeg',
    };
    final digest = await sha256.bind(file.openRead()).first;
    final prefs = SharedPreferencesAsync();
    final key = 'contractProofDraft:${_storage.bucket}:$uid:$digest';
    final previous = await prefs.getString(key);
    final folder = _storage.ref('identityDocuments/$uid/contractProofs');
    var ref = folder.child(
      previous ??
          'contract_${DateTime.now().microsecondsSinceEpoch}.$extension',
    );
    var uploaded = false;
    if (previous != null) {
      try {
        await ref.getMetadata();
        uploaded = true;
      } on FirebaseException catch (error) {
        if (error.code != 'object-not-found') rethrow;
        ref = folder.child(
          'contract_${DateTime.now().microsecondsSinceEpoch}.$extension',
        );
      }
    }
    if (!uploaded) {
      await prefs.setString(key, ref.name);
      await ref
          .putFile(
            file,
            SettableMetadata(
              contentType: contentType,
              cacheControl: 'private, no-store',
              customMetadata: <String, String>{
                'kind': 'contract_status_proof',
                'ownerUid': uid,
              },
            ),
          )
          .timeout(storageWriteTimeout);
    }

    final callable = _functions.httpsCallable(
      'submitContractStatusProof',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 30)),
    );
    await CallableAuthGuard.callDataWithHttpFallback<Map<String, dynamic>>(
      callable,
      'submitContractStatusProof',
      {'fileUrl': 'gs://${ref.bucket}/${ref.fullPath}'},
    );
    await prefs.remove(key);
  }

  /// Reconnaît un PDF, un JPEG ou un PNG à ses premiers octets.
  ///
  /// Pour la même raison que [detectPassportImageExtensionForTests] : c'est
  /// l'extension de l'objet stocké qui annonce son type, storage.rules ne
  /// contrôle que le type *déclaré*, et une pièce dont l'extension mentait
  /// serait ouverte par l'administration pour rien. Un joueur dépose ce qu'il
  /// a sous la main — un scan, une photo du document, un PDF reçu par
  /// courriel — donc les trois formats sont acceptés.
  static Future<String> _detectContractProofExtension(File file) async {
    final raf = await file.open();
    try {
      final header = await raf.read(8);
      if (header.length >= 5 &&
          header[0] == _pdfHeader[0] &&
          header[1] == _pdfHeader[1] &&
          header[2] == _pdfHeader[2] &&
          header[3] == _pdfHeader[3] &&
          header[4] == _pdfHeader[4]) {
        return 'pdf';
      }
      if (header.length >= 3 &&
          header[0] == 0xFF &&
          header[1] == 0xD8 &&
          header[2] == 0xFF) {
        return 'jpg';
      }
      if (header.length == _pngHeader.length) {
        var isPng = true;
        for (var i = 0; i < _pngHeader.length; i++) {
          if (header[i] != _pngHeader[i]) {
            isPng = false;
            break;
          }
        }
        if (isPng) return 'png';
      }
      throw const ContractProofUploadValidationException(
        'profileContractProofErrorUnsupportedFormat',
      );
    } finally {
      await raf.close();
    }
  }

  @visibleForTesting
  static Future<String> detectContractProofExtensionForTests(File file) =>
      _detectContractProofExtension(file);

  /// Loads a page of a profile's videos: the ones it published, and the ones
  /// published about it.
  ///
  /// A club deposits videos on its confirmed players, so those carry the club
  /// as author and the player as subject. They belong on the player's file,
  /// which is what the lot exists for, and `canReadVideo()` already derives
  /// their audience from the player rather than the author.
  ///
  /// [includeAllStates] must only be set when the signed-in user *is* [uid].
  /// It drops the `status == 'ready'` filter so authors can see their own
  /// videos while they are still being optimized or waiting on moderation.
  /// Without it the author gets the same view as a stranger: a video is
  /// invisible from the moment the upload finishes until an admin approves
  /// it, which reads as "my video was lost".
  ///
  /// This is not a privacy hole — `canReadVideo()` in firestore.rules already
  /// restricts non-`ready` documents to the owner and admin operators, so a
  /// caller passing this flag for somebody else's uid gets a
  /// permission-denied from the server rather than other people's drafts.
  Future<ProfileVideoPage> fetchUserVideos({
    required String uid,
    required int limit,
    ProfileVideoCursor? after,
    bool includeAllStates = false,
  }) async {
    // L'auteur du dépôt **ou** le joueur montré.
    //
    // Sans la seconde branche, une vidéo déposée par un club sur l'un de ses
    // joueurs n'apparaissait nulle part sur le dossier de celui-ci : elle a le
    // club pour auteur. Elle existait pourtant, dans le flux public et dans la
    // recherche, avec l'audience dérivée du joueur. Le lot L5 déposait donc
    // des vidéos pour enrichir un dossier qu'elles n'atteignaient pas.
    //
    // Les quatre index que cette disjonction demande sont déjà déclarés
    // (`uid`/`playerUid` croisés avec `status`, ordonnés par `updatedAt`) :
    // ils avaient été posés avec le lot, et la requête n'était jamais venue.
    Query<Map<String, dynamic>> query = _videosCollection.where(
      Filter.or(
        Filter('uid', isEqualTo: uid),
        Filter('playerUid', isEqualTo: uid),
      ),
    );

    if (!includeAllStates) {
      query = query.where('status', isEqualTo: 'ready');
      final profile = await _publicProfilesCollection
          .doc(uid)
          .get()
          .timeout(firestoreReadTimeout);
      final profileData = profile.data();
      if (profileData?['isMinorProfile'] == true) {
        if (profileData?['minorMediaConsentApproved'] != true) {
          return const ProfileVideoPage(
            videos: <Video>[],
            cursor: null,
            fetchedCount: 0,
          );
        }
        // Rules' `allow list` on /videos statically requires the query to
        // constrain `publicFeedVisible` whenever the rule itself tests it --
        // a query missing this where-clause is refused outright,
        // independently of what the matched documents actually contain. The
        // non-minor branch below already adds it; without it here too, this
        // branch alone fails every time with permission-denied and an
        // approved minor's video grid never loads for anyone but the player.
        query = query.where('publicFeedVisible', isEqualTo: true);
      } else {
        // A club can author videos of several audiences. This constraint
        // proves the public audience to Rules for both OR branches.
        query = query.where('publicFeedVisible', isEqualTo: true);
      }
    }

    query = query.orderBy('updatedAt', descending: true);

    if (after != null) {
      query = query.startAfterDocument(after.snapshot);
    }

    final snap = await query.limit(limit).get().timeout(firestoreReadTimeout);
    final videos = snap.docs
        .map(Video.fromDoc)
        // A video still being optimized has no playable URL yet — that is
        // precisely the state the owner needs to see, so only the public
        // view drops URL-less documents.
        .where((video) => includeAllStates || video.effectiveUrl.isNotEmpty)
        .toList(growable: false);

    return ProfileVideoPage(
      videos: videos,
      cursor: snap.docs.isEmpty ? after : ProfileVideoCursor._(snap.docs.last),
      fetchedCount: snap.docs.length,
    );
  }

  Future<String> uploadCvPdf(
    String uid, {
    File? pdfFile,
    Uint8List? pdfBytes,
    Stream<List<int>>? pdfReadStream,
    int? byteSize,
    String? previousCvUrl,
  }) async {
    await _ensureAuthenticatedOwner(uid);

    File? streamBackedFile;
    Reference? uploadedRef;

    try {
      Uint8List? uploadBytes = pdfBytes != null && pdfBytes.isNotEmpty
          ? Uint8List.fromList(pdfBytes)
          : null;
      File? uploadFile = pdfFile;

      if (uploadBytes != null) {
        _validatePdfBytes(uploadBytes);
      } else {
        if (uploadFile == null && pdfReadStream != null) {
          streamBackedFile = await _materializePdfStream(pdfReadStream);
          uploadFile = streamBackedFile;
        }

        if (uploadFile == null) {
          throw const CvUploadValidationException(
            'profileCvErrorFileUnreadable',
          );
        }

        await _validatePdfFile(uploadFile, knownSize: byteSize);
        uploadBytes = await uploadFile.readAsBytes();
        _validatePdfBytes(uploadBytes);
      }
      final bytesToUpload = uploadBytes;

      final targetFileName = _buildCvFileName();
      final storagePath = 'cvs/$uid/$targetFileName';
      final ref = _storage.ref(storagePath);
      final metadata = SettableMetadata(
        contentType: 'application/pdf',
        cacheControl: 'private, max-age=0, no-transform',
        customMetadata: <String, String>{'kind': 'player_cv', 'ownerUid': uid},
      );

      final uploadTask = await ref
          .putData(bytesToUpload, metadata)
          .timeout(storageWriteTimeout);
      uploadedRef = uploadTask.ref;

      late final String url;
      try {
        // Store an authenticated Storage reference, never the long-lived
        // tokenized download URL on a profile readable by other accounts.
        url = 'gs://${uploadTask.ref.bucket}/${uploadTask.ref.fullPath}';

        final patch = <String, dynamic>{'cvUrl': url};
        await _appendVerificationInvalidationIfCurrentProfileIsVerified(
          uid: uid,
          firestorePatch: patch,
        );

        await _usersCollection
            .doc(uid)
            .update(patch)
            .timeout(firestoreWriteTimeout);
      } catch (_) {
        await _deleteUploadedCvIfPresent(uploadedRef);
        rethrow;
      }

      if (previousCvUrl != null &&
          previousCvUrl.isNotEmpty &&
          previousCvUrl != url) {
        try {
          await _storage.refFromURL(previousCvUrl).delete();
        } catch (cleanupError, cleanupStackTrace) {
          developer.log(
            'uploadCvPdf previous CV cleanup warning',
            name: 'ProfileRepository.uploadCvPdf',
            error: cleanupError,
            stackTrace: cleanupStackTrace,
          );
        }
      }

      return url;
    } finally {
      if (streamBackedFile != null) {
        await _deleteTemporaryCvFile(streamBackedFile);
      }
    }
  }

  Future<void> deleteCv(String uid, {String? cvUrl}) async {
    await _ensureAuthenticatedOwner(uid);

    final patch = <String, dynamic>{'cvUrl': FieldValue.delete()};
    await _appendVerificationInvalidationIfCurrentProfileIsVerified(
      uid: uid,
      firestorePatch: patch,
    );

    await _usersCollection
        .doc(uid)
        .update(patch)
        .timeout(firestoreWriteTimeout);

    if (cvUrl != null && cvUrl.isNotEmpty) {
      try {
        await _storage.refFromURL(cvUrl).delete().timeout(storageWriteTimeout);
      } catch (cleanupError, cleanupStackTrace) {
        developer.log(
          'deleteCv storage cleanup warning',
          name: 'ProfileRepository.deleteCv',
          error: cleanupError,
          stackTrace: cleanupStackTrace,
        );
      }
    }
  }

  /// Creates a short-lived, authorized adfoot.org link. The browser never
  /// receives a persistent Firebase Storage download token.
  Future<String> createCvViewUrl(String ownerUid) async {
    final uid = ownerUid.trim();
    if (uid.isEmpty) {
      throw const CvUploadValidationException('profileCvErrorProfileInvalid');
    }
    final callable = _functions.httpsCallable(
      'createCvViewLink',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
    );
    final result =
        await CallableAuthGuard.callDataWithHttpFallback<Map<String, dynamic>>(
          callable,
          'createCvViewLink',
          {'ownerUid': uid},
        );
    final rawUrl = result['url']?.toString() ?? '';
    final uri = Uri.tryParse(rawUrl);
    if (uri == null ||
        uri.scheme != 'https' ||
        !AppEnvironmentConfig.videoShareAllowedHosts.contains(
          uri.host.toLowerCase(),
        ) ||
        uri.pathSegments.length != 3 ||
        uri.pathSegments[0] != 'cv' ||
        uri.pathSegments[1] != 'view' ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(uri.pathSegments[2]) ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const CvUploadValidationException('profileCvErrorLinkInvalid');
    }
    return uri.toString();
  }

  Future<DocumentSnapshot<Map<String, dynamic>>> _getWithRetry(
    DocumentReference<Map<String, dynamic>> ref, {
    Source source = Source.serverAndCache,
  }) async {
    int attempt = 0;
    while (attempt < 3) {
      try {
        return await ref
            .get(GetOptions(source: source))
            .timeout(firestoreReadTimeout);
      } catch (error) {
        attempt++;
        if (attempt >= 3) {
          rethrow;
        }
        // A pending ID token needs real time, not a token gesture: 300ms and
        // 600ms both land well before Firestore has one, so all three
        // attempts failed on the same missing credential and the caller saw a
        // hard error for a session that became valid a second later.
        final backoff = isTransientAuthPropagation(error)
            ? Duration(milliseconds: 900 * attempt)
            : Duration(milliseconds: 300 * attempt);
        await Future.delayed(backoff);
      }
    }
    throw Exception('Firestore retry failed');
  }

  Future<void> _appendVerificationInvalidationIfCurrentProfileIsVerified({
    required String uid,
    required Map<String, dynamic> firestorePatch,
    Map<String, dynamic>? localPatch,
    Map<String, dynamic>? existingData,
  }) async {
    // Source.server for the same reason as loadExistingData() in
    // updateProfilePatch: this decides whether the verification-reset
    // fields are included, and a stale cached read can disagree with what
    // the Firestore rule sees, turning an ordinary photo/CV/profile write
    // into a permission-denied.
    final data =
        existingData ??
        (await _getWithRetry(
          _usersCollection.doc(uid),
          source: Source.server,
        )).data() ??
        <String, dynamic>{};

    if (!_isProfileCurrentlyVerified(data)) {
      return;
    }

    final localNow = DateTime.now();
    firestorePatch.addAll({
      'profileVerified': false,
      'profileVerificationStatus': 'pending',
      'profileVerificationUpdatedAt': FieldValue.serverTimestamp(),
      'profileVerificationUpdatedBy': uid,
      'profileVerificationInvalidatedAt': FieldValue.serverTimestamp(),
      'profileVerificationInvalidatedBy': uid,
      'profileVerificationInvalidationReason': _profileInvalidationReason,
    });

    localPatch?.addAll({
      'profileVerified': false,
      'profileVerificationStatus': 'pending',
      'profileVerificationUpdatedAt': localNow,
      'profileVerificationUpdatedBy': uid,
      'profileVerificationInvalidatedAt': localNow,
      'profileVerificationInvalidatedBy': uid,
      'profileVerificationInvalidationReason': _profileInvalidationReason,
    });
  }

  static bool _isProfileCurrentlyVerified(Map<String, dynamic> data) {
    final status = data['profileVerificationStatus']
        ?.toString()
        .trim()
        .toLowerCase();
    return data['profileVerified'] == true || status == 'verified';
  }

  static String _buildCvFileName() {
    return 'cv_${DateTime.now().millisecondsSinceEpoch}.pdf';
  }

  static bool _hasPdfHeader(List<int> bytes) {
    if (bytes.length < _pdfHeader.length) {
      return false;
    }

    for (var i = 0; i < _pdfHeader.length; i++) {
      if (bytes[i] != _pdfHeader[i]) {
        return false;
      }
    }
    return true;
  }

  static void _validatePdfBytes(Uint8List bytes) {
    if (bytes.isEmpty) {
      throw const CvUploadValidationException('profileCvErrorFileEmpty');
    }
    if (bytes.length > maxCvPdfBytes) {
      throw const CvUploadValidationException('profileCvErrorTooLarge');
    }
    if (!_hasPdfHeader(bytes)) {
      throw const CvUploadValidationException('profileCvErrorNotPdf');
    }
  }

  static Future<void> _validatePdfFile(File file, {int? knownSize}) async {
    final exists = await file.exists();
    if (!exists) {
      throw const CvUploadValidationException('profileCvErrorFileUnreadable');
    }

    final measuredSize = await file.length();
    final size = measuredSize > 0 ? measuredSize : knownSize ?? 0;
    if (size <= 0) {
      throw const CvUploadValidationException('profileCvErrorFileEmpty');
    }
    if (size > maxCvPdfBytes) {
      throw const CvUploadValidationException('profileCvErrorTooLarge');
    }

    final headerLength = size < _pdfHeader.length ? size : _pdfHeader.length;
    final builder = BytesBuilder(copy: false);
    await for (final chunk in file.openRead(0, headerLength)) {
      builder.add(chunk);
    }
    if (!_hasPdfHeader(builder.takeBytes())) {
      throw const CvUploadValidationException('profileCvErrorNotPdf');
    }
  }

  static Future<File> _materializePdfStream(Stream<List<int>> stream) async {
    final tempDir = await Directory.systemTemp.createTemp('adfoot_cv_');
    final tempFile = File('${tempDir.path}/cv.pdf');
    final sink = tempFile.openWrite();
    var sinkClosed = false;
    var byteCount = 0;

    try {
      await for (final chunk in stream) {
        if (chunk.isEmpty) {
          continue;
        }
        byteCount += chunk.length;
        if (byteCount > maxCvPdfBytes) {
          throw const CvUploadValidationException('profileCvErrorTooLarge');
        }
        sink.add(chunk);
      }
      await sink.close();
      sinkClosed = true;
      await _validatePdfFile(tempFile, knownSize: byteCount);
      return tempFile;
    } catch (_) {
      if (!sinkClosed) {
        await sink.close();
      }
      await _deleteTemporaryCvFile(tempFile);
      rethrow;
    }
  }

  static Future<void> _deleteTemporaryCvFile(File file) async {
    try {
      final directory = file.parent;
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    } catch (cleanupError, cleanupStackTrace) {
      developer.log(
        'temporary CV cleanup warning',
        name: 'ProfileRepository.uploadCvPdf',
        error: cleanupError,
        stackTrace: cleanupStackTrace,
      );
    }
  }

  static Future<void> _deleteUploadedCvIfPresent(Reference? ref) async {
    if (ref == null) {
      return;
    }

    try {
      await ref.delete().timeout(storageWriteTimeout);
    } catch (cleanupError, cleanupStackTrace) {
      developer.log(
        'uploaded CV cleanup warning',
        name: 'ProfileRepository.uploadCvPdf',
        error: cleanupError,
        stackTrace: cleanupStackTrace,
      );
    }
  }

  static _SanitizedProfilePatch _sanitizePatch(Map<String, dynamic> patch) {
    final firestorePatch = <String, dynamic>{};
    final localPatch = <String, dynamic>{};

    void addIfValid(String key, dynamic value) {
      if (value == null) {
        return;
      }

      if (value is ProfileFieldDelete) {
        firestorePatch[key] = FieldValue.delete();
        localPatch[key] = deleteField;
        return;
      }

      if (value is FieldValue) {
        firestorePatch[key] = value;
        localPatch[key] = deleteField;
        return;
      }

      if (value is String) {
        final trimmed = value.trim();
        if (trimmed.isEmpty) {
          return;
        }
        firestorePatch[key] = trimmed;
        localPatch[key] = trimmed;
        return;
      }

      if (value is List) {
        if (value.isEmpty) {
          return;
        }
        firestorePatch[key] = value;
        localPatch[key] = value;
        return;
      }

      if (value is Map) {
        if (value.isEmpty) {
          return;
        }
        final mapped = _advancedProfileKeys.contains(key)
            ? _sanitizeAdvancedProfileMap(value)
            : Map<String, dynamic>.from(value);
        if (mapped.isEmpty) {
          return;
        }
        firestorePatch[key] = mapped;
        localPatch[key] = mapped;
        return;
      }

      firestorePatch[key] = value;
      localPatch[key] = value;
    }

    patch.forEach(addIfValid);
    return _SanitizedProfilePatch(
      firestorePatch: firestorePatch,
      localPatch: localPatch,
    );
  }

  static Map<String, dynamic> _sanitizeAdvancedProfileMap(Map value) {
    final mapped = <String, dynamic>{};

    value.forEach((rawKey, rawValue) {
      final key = rawKey.toString().trim();
      if (key.isEmpty) {
        return;
      }

      final sanitized = _sanitizeAdvancedProfileValue(rawValue);
      mapped[key] = sanitized;
    });

    return mapped;
  }

  static dynamic _sanitizeAdvancedProfileValue(dynamic value) {
    if (value == null || value is ProfileFieldDelete || value is FieldValue) {
      return _deleteNestedProfileField;
    }

    if (value is String) {
      final trimmed = value.trim();
      return trimmed.isEmpty ? _deleteNestedProfileField : trimmed;
    }

    if (value is Map) {
      final mapped = _sanitizeAdvancedProfileMap(value);
      return mapped.isEmpty ? _deleteNestedProfileField : mapped;
    }

    if (value is List) {
      final sanitizedItems = <dynamic>[];
      for (final item in value) {
        final sanitized = _sanitizeAdvancedProfileValue(item);
        if (sanitized is _ProfileNestedFieldDelete) {
          continue;
        }
        // A Map nested inside a List can't carry the delete sentinel: Firestore
        // has no concept of "delete this field of this array element", only
        // whole-array-field deletes. Drop the sentinel-valued keys instead so
        // the sentinel object never reaches the Firestore write.
        if (sanitized is Map) {
          final cleanedItem = <String, dynamic>{};
          sanitized.forEach((key, itemValue) {
            if (itemValue is _ProfileNestedFieldDelete) {
              return;
            }
            cleanedItem[key.toString()] = itemValue;
          });
          if (cleanedItem.isEmpty) {
            continue;
          }
          sanitizedItems.add(cleanedItem);
          continue;
        }
        sanitizedItems.add(sanitized);
      }
      return sanitizedItems.isEmpty
          ? _deleteNestedProfileField
          : sanitizedItems;
    }

    return value;
  }

  static Map<String, dynamic> _deepMergeMap(
    Map<String, dynamic> base,
    Map<String, dynamic> incoming,
  ) {
    final result = Map<String, dynamic>.from(base);

    incoming.forEach((key, value) {
      if (value == null || value is _ProfileNestedFieldDelete) {
        result.remove(key);
        return;
      }
      final old = result[key];
      if (old is Map && value is Map) {
        final merged = _deepMergeMap(
          Map<String, dynamic>.from(old),
          Map<String, dynamic>.from(value),
        );
        if (_isEmptyProfileValue(merged)) {
          result.remove(key);
        } else {
          result[key] = merged;
        }
      } else if (_isEmptyProfileValue(value)) {
        result.remove(key);
      } else {
        result[key] = value;
      }
    });

    return result;
  }

  static Map<String, dynamic> _pruneEmptyProfileMap(
    Map<String, dynamic> value,
  ) {
    final pruned = <String, dynamic>{};

    value.forEach((key, rawValue) {
      if (rawValue is Map) {
        final nested = _pruneEmptyProfileMap(
          Map<String, dynamic>.from(rawValue),
        );
        if (nested.isNotEmpty) {
          pruned[key] = nested;
        }
        return;
      }

      if (!_isEmptyProfileValue(rawValue)) {
        pruned[key] = rawValue;
      }
    });

    return pruned;
  }

  static Map<String, dynamic> _flattenAdvancedProfilePatch({
    required String profileKey,
    required Map<String, dynamic> incoming,
    required Map<String, dynamic> cleaned,
  }) {
    final patch = <String, dynamic>{};

    void visit(String path, dynamic value, dynamic cleanedValue) {
      if (value == null || value is _ProfileNestedFieldDelete) {
        patch[path] = FieldValue.delete();
        return;
      }

      if (value is Map) {
        if (cleanedValue is! Map || cleanedValue.isEmpty) {
          patch[path] = FieldValue.delete();
          return;
        }

        final cleanedMap = Map<String, dynamic>.from(cleanedValue);
        value.forEach((rawKey, rawValue) {
          final key = rawKey.toString().trim();
          if (key.isEmpty) {
            return;
          }
          visit('$path.$key', rawValue, cleanedMap[key]);
        });
        return;
      }

      if (value is List) {
        // Defense in depth: strip any residual delete sentinel before this
        // list ever reaches Firestore.update(), even though the sanitize
        // step above should already have removed them.
        final sanitizedList = _stripListSentinels(value);
        if (sanitizedList.isEmpty) {
          patch[path] = FieldValue.delete();
          return;
        }
        patch[path] = sanitizedList;
        return;
      }

      if (_isEmptyProfileValue(value)) {
        patch[path] = FieldValue.delete();
        return;
      }

      patch[path] = value;
    }

    incoming.forEach((key, value) {
      visit('$profileKey.$key', value, cleaned[key]);
    });

    return patch;
  }

  static List<dynamic> _stripListSentinels(List<dynamic> value) {
    final cleaned = <dynamic>[];
    for (final item in value) {
      if (item is _ProfileNestedFieldDelete) {
        continue;
      }
      if (item is Map) {
        final cleanedItem = <String, dynamic>{};
        item.forEach((key, itemValue) {
          if (itemValue is _ProfileNestedFieldDelete) {
            return;
          }
          cleanedItem[key.toString()] = itemValue is List
              ? _stripListSentinels(itemValue)
              : itemValue;
        });
        if (cleanedItem.isNotEmpty) {
          cleaned.add(cleanedItem);
        }
        continue;
      }
      if (item is List) {
        final nested = _stripListSentinels(item);
        if (nested.isNotEmpty) {
          cleaned.add(nested);
        }
        continue;
      }
      cleaned.add(item);
    }
    return cleaned;
  }

  static bool _isEmptyProfileValue(dynamic value) {
    if (value == null || value is _ProfileNestedFieldDelete) {
      return true;
    }
    if (value is String) {
      return value.trim().isEmpty;
    }
    // A Map/List is only *meaningfully* empty once every value inside it is
    // itself empty/a delete sentinel — a map with 3 keys where only one
    // holds real data (the rest were left blank in the form) is not empty,
    // even though its key count is non-zero. Keeping this in sync with
    // _pruneEmptyProfileMap's notion of "empty" avoids _deepMergeMap treating
    // an all-blank nested block as real data to preserve.
    if (value is Map) {
      return value.isEmpty || value.values.every(_isEmptyProfileValue);
    }
    if (value is List) {
      return value.isEmpty || value.every(_isEmptyProfileValue);
    }
    return false;
  }

  static bool _isTrustSensitivePatchKey(String key) {
    if (_trustSensitiveProfileKeys.contains(key)) {
      return true;
    }
    return _advancedProfileKeys.any(
      (profileKey) => key.startsWith('$profileKey.'),
    );
  }
}
