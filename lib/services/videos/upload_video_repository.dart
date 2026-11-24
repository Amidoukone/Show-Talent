import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_storage/firebase_storage.dart';

class UploadVideoProcessingState {
  const UploadVideoProcessingState({
    required this.status,
    required this.optimized,
  });

  final String? status;
  final bool optimized;

  static UploadVideoProcessingState fromData(Map<String, dynamic>? data) {
    return UploadVideoProcessingState(
      status: data?['status']?.toString(),
      optimized: data?['optimized'] == true,
    );
  }
}

class UploadVideoRepository {
  UploadVideoRepository({FirebaseFirestore? firestore, FirebaseStorage? storage})
    : _injectedFirestore = firestore,
      _injectedStorage = storage;

  // Resolved on use, not in the constructor. `FirebaseFirestore.instance` and
  // `FirebaseStorage.instance` both throw outright when no Firebase app
  // exists, which made the whole repository unconstructible anywhere Firebase
  // is not booted -- including a test that only ever wanted to count
  // documents in a fake.
  final FirebaseFirestore? _injectedFirestore;
  final FirebaseStorage? _injectedStorage;

  FirebaseFirestore get _firestore =>
      _injectedFirestore ?? FirebaseFirestore.instance;
  FirebaseStorage get _storage => _injectedStorage ?? FirebaseStorage.instance;
  static const Duration processingReadTimeout = Duration(seconds: 12);
  // Must outlive UploadVideoController._optimizationOverallTimeout (120s).
  // This is an inactivity timeout on the snapshot stream, so if it fires
  // first the controller loses its live signal and silently degrades to the
  // 10s polling fallback for the rest of the wait.
  static const Duration processingWatchTimeout = Duration(seconds: 150);

  DocumentReference<Map<String, dynamic>> _videoDoc(String videoId) {
    return _firestore.collection('videos').doc(videoId);
  }

  Future<UploadVideoProcessingState> fetchProcessingState(
    String videoId,
  ) async {
    final doc = await _videoDoc(videoId).get().timeout(processingReadTimeout);
    return UploadVideoProcessingState.fromData(doc.data());
  }

  Stream<UploadVideoProcessingState> watchProcessingState(String videoId) {
    return _videoDoc(videoId)
        .snapshots()
        .timeout(
          processingWatchTimeout,
          onTimeout: (sink) {
            sink.addError(
              TimeoutException('Video processing watch timed out.'),
            );
          },
        )
        .map((doc) => UploadVideoProcessingState.fromData(doc.data()));
  }

  /// Combien de vidéos publiées ce joueur sujet détient déjà (propres + club).
  ///
  /// Miroir de `countPublicPlayerVideos()` côté serveur : compte les vidéos
  /// publiées où `uid == subjectUid` ou `playerUid == subjectUid` sans compter
  /// deux fois un même document, ni bloquer un club après 10 vidéos sur
  /// l'ensemble de son effectif.
  Future<int> countPublishedVideos(
    String subjectUid, {
    String? requesterUid,
  }) async {
    final isThirdPartyClub =
        requesterUid != null &&
        requesterUid.isNotEmpty &&
        requesterUid != subjectUid;

    if (!isThirdPartyClub) {
      final results = await Future.wait<QuerySnapshot<Map<String, dynamic>>>([
        _firestore
            .collection('videos')
            .where('uid', isEqualTo: subjectUid)
            .where('status', isEqualTo: 'ready')
            .get()
            .timeout(processingReadTimeout),
        _firestore
            .collection('videos')
            .where('playerUid', isEqualTo: subjectUid)
            .where('status', isEqualTo: 'ready')
            .get()
            .timeout(processingReadTimeout),
      ]);

      final uniqueIds = <String>{
        for (final snap in results)
          for (final doc in snap.docs) doc.id,
      };
      return uniqueIds.length;
    }

    // For a club uploading on behalf of a player, Firestore rules only permit
    // list queries constrained to `publicFeedVisible == true` OR authored by
    // the club itself (`uid == requesterUid`). Combining both avoids
    // permission-denied while still counting club-authored minor/private clips.
    final results = await Future.wait<QuerySnapshot<Map<String, dynamic>>>([
      _firestore
          .collection('videos')
          .where('uid', isEqualTo: subjectUid)
          .where('status', isEqualTo: 'ready')
          .where('publicFeedVisible', isEqualTo: true)
          .get()
          .timeout(processingReadTimeout),
      _firestore
          .collection('videos')
          .where('playerUid', isEqualTo: subjectUid)
          .where('status', isEqualTo: 'ready')
          .where('publicFeedVisible', isEqualTo: true)
          .get()
          .timeout(processingReadTimeout),
      _firestore
          .collection('videos')
          .where('uid', isEqualTo: requesterUid)
          .where('status', isEqualTo: 'ready')
          .get()
          .timeout(processingReadTimeout),
    ]);

    final uniqueIds = <String>{
      for (final doc in results[0].docs) doc.id,
      for (final doc in results[1].docs) doc.id,
      for (final doc in results[2].docs)
        if (doc.data()['playerUid']?.toString() == subjectUid) doc.id,
    };
    return uniqueIds.length;
  }

  Future<void> deletePartialUpload(String videoPath, String thumbPath) {
    return Future.wait([
      _deleteIfPresent(_storage.ref(videoPath)),
      _deleteIfPresent(_storage.ref(thumbPath)),
    ]);
  }

  Future<void> _deleteIfPresent(Reference ref) async {
    try {
      await ref.delete();
    } on FirebaseException catch (error) {
      // A partial upload can fail before either object is written. That state
      // is already clean; every other Storage failure must reach the caller
      // so it can be recorded and investigated.
      if (error.code != 'object-not-found') rethrow;
    }
  }
}
