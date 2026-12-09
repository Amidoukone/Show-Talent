import 'dart:async';

import 'package:adfoot/controller/block_controller.dart';
import 'package:adfoot/controller/user_controller.dart';
import 'package:adfoot/models/favorite_shortlist.dart';
import 'package:adfoot/models/profile_withhold_reason.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/app_logger.dart';
import 'package:adfoot/services/users/favorite_repository.dart';
import 'package:adfoot/utils/account_role_policy.dart';
import 'package:adfoot/utils/video_search_matcher.dart';
import 'package:adfoot/utils/video_ui_strings.dart';
import 'package:get/get.dart';

/// Gere en temps reel les listes de favoris / shortlists des recruteurs,
/// agents et clubs.
///
/// Ne souscrit a Firestore que lorsqu'un compte recruteur, agent ou club est
/// connecte : aucun cout de lecture ni d'ecoute pour les joueurs et les fans.
class FavoriteController extends GetxController {
  FavoriteController({
    FavoriteRepository? repository,
    this._currentUserResolver,
    this._userChangesStream,
    this._isBlockedResolver,
  }) : _repository = repository ?? FavoriteRepository();

  final FavoriteRepository _repository;
  final AppUser? Function()? _currentUserResolver;
  final Stream<AppUser?>? _userChangesStream;
  final bool Function(String uid)? _isBlockedResolver;

  final RxList<FavoriteList> lists = <FavoriteList>[].obs;
  final RxMap<String, FavoritePlayerEntry> favoritesByPlayerUid =
      <String, FavoritePlayerEntry>{}.obs;
  final RxMap<String, AppUser> playerCache = <String, AppUser>{}.obs;
  final RxBool isLoading = false.obs;
  final RxBool isHydratingPlayers = false.obs;
  final RxnString loadError = RxnString();

  StreamSubscription<AppUser?>? _userSub;
  StreamSubscription<List<FavoriteList>>? _listsSub;
  StreamSubscription<List<FavoritePlayerEntry>>? _favoritesSub;

  int _bindEpoch = 0;
  String? _boundUid;
  bool _boundVerifiedRecruiter = false;
  bool _hasLoadedLists = false;
  bool _hasLoadedFavorites = false;
  String? _listsLoadError;
  String? _favoritesLoadError;
  int _activeHydrations = 0;
  final Set<String> _unavailablePlayerUids = <String>{};
  final Map<String, ProfileWithholdReason> _withheldReasons =
      <String, ProfileWithholdReason>{};

  /// Why [playerUid]'s profile could not be hydrated, when known -- see
  /// FavoritePlayerHydration. Null means either the player hydrated fine, or
  /// no explicit reason is available (deleted, denied, never existed).
  ProfileWithholdReason? withholdReasonFor(String playerUid) =>
      _withheldReasons[playerUid.trim()];

  AppUser? get _currentUser {
    if (_currentUserResolver != null) {
      return _currentUserResolver();
    }
    if (Get.isRegistered<UserController>()) {
      return Get.find<UserController>().user;
    }
    return null;
  }

  bool _isBlocked(String uid) {
    if (_isBlockedResolver != null) {
      return _isBlockedResolver(uid);
    }
    if (Get.isRegistered<BlockController>()) {
      return Get.find<BlockController>().isBlocked(uid);
    }
    return false;
  }

  /// Vrai si [playerUid] est bloque dans un sens ou dans l'autre.
  bool isBlockedPlayer(String playerUid) {
    final cleanUid = playerUid.trim();
    return cleanUid.isNotEmpty && _isBlocked(cleanUid);
  }

  /// Vrai si le compte connecte peut gerer des listes de favoris.
  bool get canUseFavorites {
    final user = _currentUser;
    if (user == null || user.uid.trim().isEmpty || user.authDisabled) {
      return false;
    }
    return isOpportunityPublisherRole(user.role);
  }

  /// Vrai si le compte connecte peut ajouter [target] a ses favoris.
  ///
  /// Miroir cote client de `canFavoritePlayer()` dans `firestore.rules` :
  /// uniquement les joueurs actifs, non bloques, non soi-meme, dont le
  /// dossier a ete soumis a l'examen (sinon le compte n'existe nulle part
  /// publiquement), et pour un joueur mineur uniquement si le visiteur est
  /// un recruteur ou club verifie.
  bool canFavoriteTarget(AppUser target) {
    final viewer = _currentUser;
    if (!canUseFavorites || viewer == null) return false;
    if (!target.isPlayer) return false;
    if (target.uid.trim().isEmpty || target.uid == viewer.uid) return false;
    if (target.authDisabled || !target.estActif) return false;
    if (_isBlocked(target.uid)) return false;
    if (target.isMinorProfile) {
      return viewer.isVerifiedRecruiter &&
          (target.isPublishedProfile || target.minorProfileApproved) &&
          target.profilePublic;
    }
    return target.isAdultProfilePublishedForFavorites;
  }

  bool isFavorite(String playerUid) {
    final cleanUid = playerUid.trim();
    if (cleanUid.isEmpty || _isBlocked(cleanUid)) return false;
    return favoritesByPlayerUid.containsKey(cleanUid);
  }

  FavoritePlayerEntry? entryFor(String playerUid) {
    final cleanUid = playerUid.trim();
    if (cleanUid.isEmpty || _isBlocked(cleanUid)) return null;
    return favoritesByPlayerUid[cleanUid];
  }

  int get totalFavoritesCount {
    var count = 0;
    for (final uid in favoritesByPlayerUid.keys) {
      if (!_isBlocked(uid)) count++;
    }
    return count;
  }

  List<FavoriteList> listsForPlayer(String playerUid) {
    final entry = entryFor(playerUid);
    if (entry == null || entry.listIds.isEmpty) {
      return const <FavoriteList>[];
    }
    final byId = <String, FavoriteList>{
      for (final list in lists) list.id: list,
    };
    return entry.listIds
        .map((id) => byId[id])
        .whereType<FavoriteList>()
        .toList(growable: false);
  }

  int countInList(String listId) {
    var count = 0;
    for (final entry in favoritesByPlayerUid.values) {
      if (!_isBlocked(entry.playerUid) && entry.isInList(listId)) {
        count++;
      }
    }
    return count;
  }

  List<FavoritePlayerEntry> entriesInList(String? listId) {
    final now = DateTime.now();
    final items = (listId == null
            ? favoritesByPlayerUid.values
            : favoritesByPlayerUid.values.where(
                (entry) => entry.isInList(listId),
              ))
        .where((entry) => !_isBlocked(entry.playerUid))
        .toList(growable: false);
    items.sort((a, b) {
      final bTime = b.updatedAt ?? b.createdAt ?? now;
      final aTime = a.updatedAt ?? a.createdAt ?? now;
      return bTime.compareTo(aTime);
    });
    return items;
  }

  @override
  void onInit() {
    super.onInit();
    _syncBinding(_currentUser);
    final stream = _userChangesStream ??
        (Get.isRegistered<UserController>()
            ? Get.find<UserController>().userChanges
            : null);
    _userSub = stream?.listen(_syncBinding);
  }

  @override
  void onClose() {
    unawaited(_userSub?.cancel());
    _unbind();
    super.onClose();
  }

  void _syncBinding(AppUser? user) {
    if (user == null ||
        user.uid.trim().isEmpty ||
        user.authDisabled ||
        !isOpportunityPublisherRole(user.role)) {
      _bindEpoch++;
      _boundUid = null;
      _boundVerifiedRecruiter = false;
      _unbind();
      _resetLocalState();
      return;
    }

    final verifiedRecruiter = user.isVerifiedRecruiter;
    if (_boundUid == user.uid && _listsSub != null && _favoritesSub != null) {
      if (_boundVerifiedRecruiter != verifiedRecruiter) {
        _boundVerifiedRecruiter = verifiedRecruiter;
        if (!verifiedRecruiter) {
          playerCache.removeWhere((_, cached) => cached.isMinorProfile);
        }
        _unavailablePlayerUids.clear();
        _withheldReasons.clear();
        unawaited(hydratePlayers(force: true));
      }
      return;
    }

    _boundVerifiedRecruiter = verifiedRecruiter;
    _bindFor(user.uid);
  }

  void _bindFor(String uid) {
    if (_boundUid == uid && _listsSub != null && _favoritesSub != null) {
      return;
    }

    _boundUid = uid;
    _unbind();
    _resetLocalState();
    isLoading.value = true;
    _hasLoadedLists = false;
    _hasLoadedFavorites = false;

    final myEpoch = ++_bindEpoch;

    _listsSub = _repository
        .watchLists(uid)
        .listen(
          (nextLists) {
            if (myEpoch != _bindEpoch) return;
            lists.assignAll(nextLists);
            _hasLoadedLists = true;
            _listsLoadError = null;
            _syncLoadError();
            _updateLoadingState();
          },
          onError: (Object error, StackTrace stackTrace) {
            if (myEpoch != _bindEpoch) return;
            AppLogger.warning(
              'watchLists error: $error',
              source: 'FavoriteController._bindFor',
              error: error,
              stackTrace: stackTrace,
            );
            _listsLoadError = error.toString();
            _syncLoadError();
            unawaited(_listsSub?.cancel());
            _listsSub = null;
            _hasLoadedLists = true;
            _updateLoadingState();
            if (FavoriteRepository.isPermissionDenied(error)) {
              unawaited(_handleProtectedAccessDenied());
            }
          },
        );

    _favoritesSub = _repository
        .watchFavorites(uid)
        .listen(
          (nextEntries) {
            if (myEpoch != _bindEpoch) return;
            final nextMap = <String, FavoritePlayerEntry>{};
            for (final entry in nextEntries) {
              final existing = favoritesByPlayerUid[entry.playerUid];
              // Preserve local optimistic timestamps while a serverTimestamp
              // write is still pending acknowledgment, so newly saved items
              // do not briefly jump to the bottom of the list.
              nextMap[entry.playerUid] = entry.updatedAt == null &&
                      existing?.updatedAt != null
                  ? entry.copyWith(
                      createdAt: entry.createdAt ?? existing?.createdAt,
                      updatedAt: existing!.updatedAt,
                    )
                  : entry;
            }
            favoritesByPlayerUid.assignAll(nextMap);
            _hasLoadedFavorites = true;
            _favoritesLoadError = null;
            _syncLoadError();
            _updateLoadingState();
            unawaited(hydratePlayers());
          },
          onError: (Object error, StackTrace stackTrace) {
            if (myEpoch != _bindEpoch) return;
            AppLogger.warning(
              'watchFavorites error: $error',
              source: 'FavoriteController._bindFor',
              error: error,
              stackTrace: stackTrace,
            );
            _favoritesLoadError = error.toString();
            _syncLoadError();
            unawaited(_favoritesSub?.cancel());
            _favoritesSub = null;
            _hasLoadedFavorites = true;
            _updateLoadingState();
            if (FavoriteRepository.isPermissionDenied(error)) {
              unawaited(_handleProtectedAccessDenied());
            }
          },
        );
  }

  void _syncLoadError() {
    loadError.value = _favoritesLoadError ?? _listsLoadError;
  }

  void _updateLoadingState() {
    if (_hasLoadedLists && _hasLoadedFavorites) {
      isLoading.value = false;
    }
  }

  void _unbind() {
    unawaited(_listsSub?.cancel());
    _listsSub = null;
    unawaited(_favoritesSub?.cancel());
    _favoritesSub = null;
  }

  void _resetLocalState() {
    lists.clear();
    favoritesByPlayerUid.clear();
    playerCache.clear();
    _unavailablePlayerUids.clear();
    _withheldReasons.clear();
    _listsLoadError = null;
    _favoritesLoadError = null;
    _activeHydrations = 0;
    isLoading.value = false;
    isHydratingPlayers.value = false;
    loadError.value = null;
  }

  Future<void> _handleProtectedAccessDenied() async {
    if (!Get.isRegistered<UserController>()) return;
    await Get.find<UserController>().handleProtectedAccessDenied(
      fallbackTitle: VideoUiStrings.protectedAccessTitle,
      fallbackMessage: VideoUiStrings.protectedAccessMessage,
    );
  }

  void retryBinding() {
    final user = _currentUser;
    _boundUid = null;
    _syncBinding(user);
  }

  /// Hydrate les profils publics manquants (ou tous si [force] vaut true).
  Future<void> hydratePlayers({bool force = false}) async {
    final viewer = _currentUser;
    if (!canUseFavorites || viewer == null) return;

    if (force) {
      _unavailablePlayerUids.clear();
      _withheldReasons.clear();
    }

    final missingIds = favoritesByPlayerUid.keys
        .where(
          (uid) =>
              !_isBlocked(uid) &&
              (force ||
                  (!playerCache.containsKey(uid) &&
                      !_unavailablePlayerUids.contains(uid))),
        )
        .toList(growable: false);
    if (missingIds.isEmpty) return;

    _activeHydrations++;
    isHydratingPlayers.value = true;
    final myEpoch = _bindEpoch;
    try {
      final hydration = await _repository.fetchPublicPlayersByIds(
        missingIds,
        includeMinorProfiles: viewer.isVerifiedRecruiter,
      );
      if (myEpoch != _bindEpoch) return;
      if (force) {
        for (final uid in missingIds) {
          if (!hydration.players.containsKey(uid)) {
            playerCache.remove(uid);
          }
        }
      }
      playerCache.addAll(hydration.players);
      for (final uid in missingIds) {
        if (!hydration.players.containsKey(uid)) {
          _unavailablePlayerUids.add(uid);
          final reason = hydration.withheldReasons[uid];
          if (reason != null) {
            _withheldReasons[uid] = reason;
          } else {
            _withheldReasons.remove(uid);
          }
        } else {
          _unavailablePlayerUids.remove(uid);
          _withheldReasons.remove(uid);
        }
      }
    } catch (error, stackTrace) {
      AppLogger.warning(
        'hydratePlayers error: $error',
        source: 'FavoriteController.hydratePlayers',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      if (myEpoch == _bindEpoch) {
        _activeHydrations = (_activeHydrations - 1).clamp(0, 1000);
        isHydratingPlayers.value = _activeHydrations > 0;
      }
    }
  }

  /// Ajout rapide en un tap (sans liste specifique ni note).
  Future<bool> quickAddFavorite(
    String playerUid, {
    AppUser? playerSnapshot,
  }) {
    final existing = entryFor(playerUid);
    return savePlayerFavorites(
      playerUid: playerUid,
      listIds: existing?.listIds ?? const <String>[],
      note: existing?.note ?? '',
      playerSnapshot: playerSnapshot,
    );
  }

  /// Ajoute ou met a jour un joueur dans les favoris (listes + note privee).
  Future<bool> savePlayerFavorites({
    required String playerUid,
    required List<String> listIds,
    required String note,
    AppUser? playerSnapshot,
  }) async {
    final viewer = _currentUser;
    final cleanPlayerUid = playerUid.trim();
    if (!canUseFavorites ||
        viewer == null ||
        cleanPlayerUid.isEmpty ||
        cleanPlayerUid == viewer.uid ||
        _isBlocked(cleanPlayerUid)) {
      return false;
    }

    final validListIds = lists.map((list) => list.id).toSet();
    final filteredListIds = FavoritePlayerEntry.normalizeListIds(
      listIds.where(validListIds.contains),
    );
    final normalizedNote = FavoritePlayerEntry.normalizeNote(note);

    final previous = favoritesByPlayerUid[cleanPlayerUid];
    final myEpoch = _bindEpoch;
    final now = DateTime.now();
    final optimistic = FavoritePlayerEntry(
      playerUid: cleanPlayerUid,
      listIds: filteredListIds,
      note: normalizedNote,
      createdAt: previous?.createdAt ?? now,
      updatedAt: now,
    );

    favoritesByPlayerUid[cleanPlayerUid] = optimistic;
    if (playerSnapshot != null) {
      playerCache[cleanPlayerUid] = playerSnapshot;
    }

    try {
      await _repository.saveFavorite(
        ownerUid: viewer.uid,
        playerUid: cleanPlayerUid,
        listIds: filteredListIds,
        note: normalizedNote,
      );
      return true;
    } catch (error, stackTrace) {
      AppLogger.warning(
        'savePlayerFavorites error: $error',
        source: 'FavoriteController.savePlayerFavorites',
        error: error,
        stackTrace: stackTrace,
      );
      if (myEpoch == _bindEpoch) {
        if (previous != null) {
          favoritesByPlayerUid[cleanPlayerUid] = previous;
        } else {
          favoritesByPlayerUid.remove(cleanPlayerUid);
        }
      }
      return false;
    }
  }

  /// Retire completement un joueur des favoris.
  Future<bool> removeFavorite(String playerUid) async {
    final viewer = _currentUser;
    final cleanPlayerUid = playerUid.trim();
    if (!canUseFavorites || viewer == null || cleanPlayerUid.isEmpty) {
      return false;
    }

    final myEpoch = _bindEpoch;
    final previous = favoritesByPlayerUid.remove(cleanPlayerUid);
    if (previous == null) {
      return true;
    }

    try {
      await _repository.removeFavorite(
        ownerUid: viewer.uid,
        playerUid: cleanPlayerUid,
      );
      return true;
    } catch (error, stackTrace) {
      AppLogger.warning(
        'removeFavorite error: $error',
        source: 'FavoriteController.removeFavorite',
        error: error,
        stackTrace: stackTrace,
      );
      if (myEpoch == _bindEpoch) {
        favoritesByPlayerUid[cleanPlayerUid] = previous;
      }
      return false;
    }
  }

  String _listNameComparisonKey(String rawName) {
    final normalized = FavoriteList.normalizeName(rawName);
    final folded = normalizeVideoSearchText(normalized);
    return folded.isNotEmpty ? folded : normalized.toLowerCase();
  }

  bool hasListNamed(String rawName, {String? excludingListId}) {
    final targetKey = _listNameComparisonKey(rawName);
    if (targetKey.isEmpty) return false;
    return lists.any(
      (list) =>
          list.id != excludingListId &&
          _listNameComparisonKey(list.name) == targetKey,
    );
  }

  Future<FavoriteList?> createList({
    required String name,
    String description = '',
  }) async {
    final viewer = _currentUser;
    final normalizedName = FavoriteList.normalizeName(name);
    if (!canUseFavorites || viewer == null || normalizedName.isEmpty) {
      return null;
    }
    if (lists.length >= FavoriteList.maxListsPerUser) {
      return null;
    }

    final myEpoch = _bindEpoch;
    try {
      final created = await _repository.createList(
        ownerUid: viewer.uid,
        name: normalizedName,
        description: description,
      );
      if (myEpoch == _bindEpoch && !lists.any((item) => item.id == created.id)) {
        lists.add(created);
      }
      return created;
    } catch (error, stackTrace) {
      AppLogger.warning(
        'createList error: $error',
        source: 'FavoriteController.createList',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  Future<bool> updateList({
    required String listId,
    required String name,
    String description = '',
  }) async {
    final viewer = _currentUser;
    final normalizedName = FavoriteList.normalizeName(name);
    if (!canUseFavorites ||
        viewer == null ||
        listId.trim().isEmpty ||
        normalizedName.isEmpty) {
      return false;
    }

    final myEpoch = _bindEpoch;
    final index = lists.indexWhere((item) => item.id == listId);
    final previous = index >= 0 ? lists[index] : null;
    if (previous != null) {
      lists[index] = previous.copyWith(
        name: normalizedName,
        description: FavoriteList.normalizeDescription(description),
        updatedAt: DateTime.now(),
      );
    }

    try {
      await _repository.updateList(
        ownerUid: viewer.uid,
        listId: listId,
        name: normalizedName,
        description: description,
      );
      return true;
    } catch (error, stackTrace) {
      AppLogger.warning(
        'updateList error: $error',
        source: 'FavoriteController.updateList',
        error: error,
        stackTrace: stackTrace,
      );
      if (myEpoch == _bindEpoch && previous != null) {
        final currentIndex = lists.indexWhere((item) => item.id == listId);
        if (currentIndex >= 0) {
          lists[currentIndex] = previous;
        }
      }
      return false;
    }
  }

  Future<bool> deleteList(String listId) async {
    final viewer = _currentUser;
    if (!canUseFavorites || viewer == null || listId.trim().isEmpty) {
      return false;
    }

    final myEpoch = _bindEpoch;
    final previousLists = List<FavoriteList>.of(lists);
    final affected = <String, FavoritePlayerEntry>{};
    for (final entry in favoritesByPlayerUid.values) {
      if (entry.isInList(listId)) {
        affected[entry.playerUid] = entry;
      }
    }

    lists.removeWhere((item) => item.id == listId);
    for (final entry in affected.values) {
      favoritesByPlayerUid[entry.playerUid] = entry.copyWith(
        listIds: entry.listIds.where((id) => id != listId).toList(),
        updatedAt: DateTime.now(),
      );
    }

    try {
      await _repository.deleteList(
        ownerUid: viewer.uid,
        listId: listId,
        affectedPlayerUids: affected.keys,
      );
      return true;
    } catch (error, stackTrace) {
      AppLogger.warning(
        'deleteList error: $error',
        source: 'FavoriteController.deleteList',
        error: error,
        stackTrace: stackTrace,
      );
      if (myEpoch == _bindEpoch) {
        lists.assignAll(previousLists);
        favoritesByPlayerUid.addAll(affected);
      }
      return false;
    }
  }
}
