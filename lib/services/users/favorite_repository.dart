import 'package:adfoot/models/favorite_shortlist.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/app_logger.dart';
import 'package:cloud_firestore/cloud_firestore.dart';

/// Persistance Firestore des listes de favoris / shortlists de recrutement.
///
/// Deux sous-collections privees sous `users/{ownerUid}` :
/// - `favorite_lists/{listId}` : les listes nommees du recruteur/agent/club.
/// - `favorites/{playerUid}` : un document par joueur favori, portant ses
///   `listIds` et une note privee.
///
/// Aucune Cloud Function n'est necessaire : toutes les ecritures restent dans
/// l'espace du proprietaire, sont encadrees par `firestore.rules`, et sont
/// purgees automatiquement par `db.recursiveDelete` lors de la suppression du
/// compte.
class FavoriteRepository {
  FavoriteRepository({FirebaseFirestore? firestore}) : _injected = firestore;

  // Resolu a l'usage, comme BlockRepository et FollowRepository : construire le
  // repository ne doit jamais exiger un runtime Firebase deja demarre.
  final FirebaseFirestore? _injected;

  FirebaseFirestore get _firestore => _injected ?? FirebaseFirestore.instance;

  CollectionReference<Map<String, dynamic>> _listsCollection(String ownerUid) =>
      _firestore.collection('users').doc(ownerUid).collection('favorite_lists');

  CollectionReference<Map<String, dynamic>> _favoritesCollection(
    String ownerUid,
  ) => _firestore.collection('users').doc(ownerUid).collection('favorites');

  CollectionReference<Map<String, dynamic>> get _publicProfilesCollection =>
      _firestore.collection('public_profiles');

  static const int maxWatchedLists = 50;
  static const int maxWatchedFavorites = 500;

  Stream<List<FavoriteList>> watchLists(String ownerUid) {
    return _listsCollection(ownerUid)
        .orderBy('createdAt', descending: false)
        .limit(maxWatchedLists)
        .snapshots()
        .map(
          (snapshot) => snapshot.docs
              .map((doc) => FavoriteList.fromMap(doc.id, doc.data()))
              .where((list) => list.id.isNotEmpty && list.name.isNotEmpty)
              .toList(growable: false),
        );
  }

  Stream<List<FavoritePlayerEntry>> watchFavorites(String ownerUid) {
    return _favoritesCollection(ownerUid)
        .orderBy('updatedAt', descending: true)
        .limit(maxWatchedFavorites)
        .snapshots()
        .map(
          (snapshot) => snapshot.docs
              .map((doc) => FavoritePlayerEntry.fromMap(doc.id, doc.data()))
              .where((entry) => entry.playerUid.isNotEmpty)
              .toList(growable: false),
        );
  }

  Future<FavoriteList> createList({
    required String ownerUid,
    required String name,
    String description = '',
  }) async {
    final normalizedName = FavoriteList.normalizeName(name);
    if (normalizedName.isEmpty) {
      throw ArgumentError.value(name, 'name', 'List name cannot be empty');
    }
    final normalizedDescription = FavoriteList.normalizeDescription(
      description,
    );
    final docRef = _listsCollection(ownerUid).doc();
    final now = DateTime.now();

    await docRef.set(<String, dynamic>{
      'name': normalizedName,
      'description': normalizedDescription,
      'createdAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
    });

    return FavoriteList(
      id: docRef.id,
      name: normalizedName,
      description: normalizedDescription,
      createdAt: now,
      updatedAt: now,
    );
  }

  Future<void> updateList({
    required String ownerUid,
    required String listId,
    required String name,
    String description = '',
  }) async {
    final normalizedName = FavoriteList.normalizeName(name);
    if (normalizedName.isEmpty) {
      throw ArgumentError.value(name, 'name', 'List name cannot be empty');
    }
    final normalizedDescription = FavoriteList.normalizeDescription(
      description,
    );

    await _listsCollection(ownerUid).doc(listId).update(<String, dynamic>{
      'name': normalizedName,
      'description': normalizedDescription,
      'updatedAt': FieldValue.serverTimestamp(),
    });
  }

  /// Supprime une liste et retire son identifiant des joueurs qui y figuraient.
  ///
  /// Les joueurs restent dans « Tous les favoris » : supprimer une categorie
  /// ne doit pas effacer le travail de reperage ni les notes privees.
  Future<void> deleteList({
    required String ownerUid,
    required String listId,
    Iterable<String> affectedPlayerUids = const <String>[],
  }) async {
    final playerUids = affectedPlayerUids
        .map((uid) => uid.trim())
        .where((uid) => uid.isNotEmpty)
        .toSet()
        .toList(growable: false);

    final listRef = _listsCollection(ownerUid).doc(listId);

    if (playerUids.isEmpty) {
      await listRef.delete();
      return;
    }

    const maxWritesPerBatch = 400;
    for (var offset = 0; offset < playerUids.length; offset += maxWritesPerBatch) {
      final chunk = playerUids.sublist(
        offset,
        (offset + maxWritesPerBatch).clamp(0, playerUids.length),
      );
      final batch = _firestore.batch();
      for (final playerUid in chunk) {
        batch.update(_favoritesCollection(ownerUid).doc(playerUid), {
          'listIds': FieldValue.arrayRemove(<String>[listId]),
          'updatedAt': FieldValue.serverTimestamp(),
        });
      }
      if (offset + maxWritesPerBatch >= playerUids.length) {
        batch.delete(listRef);
      }
      await batch.commit();
    }
  }

  /// Enregistre ou met a jour un joueur dans les favoris.
  ///
  /// Passe par une transaction pour distinguer a coup sur creation et mise a
  /// jour : les regles Firestore exigent `createdAt == request.time` a la
  /// creation et interdisent toute modification de `createdAt` ensuite.
  Future<void> saveFavorite({
    required String ownerUid,
    required String playerUid,
    required List<String> listIds,
    String note = '',
  }) async {
    final cleanPlayerUid = playerUid.trim();
    if (cleanPlayerUid.isEmpty) {
      throw ArgumentError.value(playerUid, 'playerUid', 'must not be empty');
    }

    final normalizedListIds = FavoritePlayerEntry.normalizeListIds(listIds);
    final normalizedNote = FavoritePlayerEntry.normalizeNote(note);
    final docRef = _favoritesCollection(ownerUid).doc(cleanPlayerUid);

    await _firestore.runTransaction((tx) async {
      final existing = await tx.get(docRef);
      if (existing.exists) {
        tx.update(docRef, <String, dynamic>{
          'listIds': normalizedListIds,
          'note': normalizedNote,
          'updatedAt': FieldValue.serverTimestamp(),
        });
      } else {
        tx.set(docRef, <String, dynamic>{
          'playerUid': cleanPlayerUid,
          'listIds': normalizedListIds,
          'note': normalizedNote,
          'createdAt': FieldValue.serverTimestamp(),
          'updatedAt': FieldValue.serverTimestamp(),
        });
      }
    });
  }

  Future<void> removeFavorite({
    required String ownerUid,
    required String playerUid,
  }) {
    return _favoritesCollection(ownerUid).doc(playerUid.trim()).delete();
  }

  /// Hydrate les projections publiques (`public_profiles`) des joueurs favoris.
  ///
  /// Filtre explicitement `isMinorProfile` pour rester compatible avec la regle
  /// `allow list` de `public_profiles` : un recruteur/club verifie peut lire
  /// `[false, true]`, tout autre compte (`agent` ou non verifie) ne demande
  /// que `false`.
  Future<Map<String, AppUser>> fetchPublicPlayersByIds(
    Iterable<String> rawIds, {
    bool includeMinorProfiles = false,
  }) async {
    final ids = rawIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (ids.isEmpty) {
      return const <String, AppUser>{};
    }

    final players = <String, AppUser>{};
    for (var offset = 0; offset < ids.length; offset += 10) {
      final chunk = ids.sublist(offset, (offset + 10).clamp(0, ids.length));
      Query<Map<String, dynamic>> query = _publicProfilesCollection.where(
        FieldPath.documentId,
        whereIn: chunk,
      );
      if (includeMinorProfiles) {
        query = query.where('isMinorProfile', whereIn: const [false, true]);
      } else {
        query = query.where('isMinorProfile', isEqualTo: false);
      }

      final snapshot = await query.get();
      for (final doc in snapshot.docs) {
        try {
          final user = AppUser.fromMap(<String, dynamic>{
            ...doc.data(),
            'uid': doc.data()['uid'] ?? doc.id,
          });
          if (user.uid.trim().isNotEmpty) {
            players[user.uid] = user;
          }
        } catch (error, stackTrace) {
          AppLogger.warning(
            'favorite player profile parse warning for ${doc.id}',
            source: 'FavoriteRepository.fetchPublicPlayersByIds',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    }
    return players;
  }

  static bool isPermissionDenied(Object error) {
    return error is FirebaseException && error.code == 'permission-denied';
  }
}
