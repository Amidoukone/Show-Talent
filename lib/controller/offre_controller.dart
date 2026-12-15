import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:get/get.dart';

import 'package:adfoot/controller/push_notification.dart';
import 'package:adfoot/controller/user_controller.dart';
import 'package:adfoot/models/action_response.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/offre.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/auth/auth_diagnostics.dart';
import 'package:adfoot/services/auth/auth_session_service.dart';
import 'package:adfoot/services/offers/offer_repository.dart';
import 'package:adfoot/services/opportunity_participation.dart';
import 'package:adfoot/utils/video_ui_strings.dart';

import 'package:adfoot/services/app_logger.dart';

class OffreController extends GetxController {
  static OffreController instance = Get.find();
  static const int _offerPageSize = OfferRepository.defaultPageSize;

  OffreController({
    OfferRepository? offerRepository,
    AuthSessionService? authSessionService,
  }) : _offerRepository = offerRepository ?? OfferRepository(),
       _authSessionService = authSessionService ?? AuthSessionService();

  final OfferRepository _offerRepository;
  final AuthSessionService _authSessionService;

  final Rx<List<Offre>> _offres = Rx<List<Offre>>([]);
  List<Offre> get offres => _offres.value;

  final RxBool _isLoading = true.obs;
  bool get isLoading => _isLoading.value;

  final RxBool _isLoadingMore = false.obs;
  bool get isLoadingMore => _isLoadingMore.value;

  final RxBool _hasMoreOffres = false.obs;
  bool get hasMoreOffres => _hasMoreOffres.value;

  StreamSubscription<User?>? _authSub;
  StreamSubscription<OfferLiveBatch>? _offresSubscription;
  OfferFeedCursor? _lastCursor;
  OfferQueryFilter _activeFilter = const OfferQueryFilter();
  String? _activeAuthUid;
  String? _activeOffersQueryKey;
  bool _hasLoadedAdditionalPages = false;
  int _generation = 0;
  int _pageGeneration = 0;
  int _retryCount = 0;
  Set<String> _liveIds = {};
  Object? _boundary;
  bool _current(int generation) =>
      generation == _generation && _activeAuthUid != null &&
      _authSessionService.currentUser?.uid == _activeAuthUid;

  bool _isPermissionDenied(Object error) =>
      error is FirebaseException && error.code == 'permission-denied';

  Future<void> _handleProtectedAccessDenied() async {
    if (!Get.isRegistered<UserController>()) {
      return;
    }

    await Get.find<UserController>().handleProtectedAccessDenied(
      fallbackTitle: VideoUiStrings.protectedAccessTitle,
      fallbackMessage: VideoUiStrings.protectedAccessMessage,
    );
  }

  ActionResponse _sessionRevokedResponse() {
    return ActionResponse(
      success: false,
      code: 'session_revoked',
      message: 'sessionClosedReconnectMessage'.tr,
      toast: ToastLevel.none,
    );
  }

  ActionResponse _offerRepositoryExceptionResponse(
    OfferRepositoryException exception,
  ) {
    return ActionResponse.failure(
      code: exception.code,
      message: exception.message,
      toast: switch (exception.code) {
        'offer_closed' || 'already_applied' || 'not_applied' => ToastLevel.info,
        _ => ToastLevel.error,
      },
    );
  }

  @override
  void onInit() {
    super.onInit();
    _authSub = _authSessionService.idTokenChanges().listen(
      (user) {
        if (user == null) {
          unawaited(_stopOffresStream(clearData: true));
          return;
        }

        _fetchOffres();
      },
      onError: (Object error) {
        // `developer.log` writes to the attached debugger and nowhere else:
        // it reaches neither `client_logs` nor Crashlytics, so on a real
        // device this failure produced no record at all. Nothing
        // re-subscribes either, so offers stop following the session.
        AuthDiagnostics.failure(
          'auth state stream failed; offers have stopped following the session',
          stage: 'auth_stream',
          error: error,
        );
      },
    );

    if (_authSessionService.currentUser != null) {
      _fetchOffres();
    } else {
      _isLoading.value = false;
    }
  }

  @override
  void onClose() {
    _generation++;
    _authSub?.cancel();
    _offresSubscription?.cancel();
    super.onClose();
  }

  /// Les postes actuellement demandes au serveur. Vide signifie « tous ».
  List<FootballPosition> get positionFilter => _activeFilter.positions;

  /// Change le filtre par poste et relance le fil.
  ///
  /// C'est le seul filtre de l'ecran des offres qui parte au serveur. Les
  /// autres -- statut, role, mes offres, expire bientot, et desormais
  /// categorie et niveau -- s'appliquent sur la page deja chargee, ou ils ne
  /// coutent rien. Celui-ci change la requete, donc l'index utilise, donc ce
  /// que « charger plus » rapporte : sans lui, un joueur qui cherche un
  /// lateral gauche paginerait toutes les offres pour en ecarter la plupart
  /// sur le telephone.
  ///
  /// Le fil est vide avant la relance : garder les offres precedentes le temps
  /// de la nouvelle page afficherait, sous un filtre par poste, des offres qui
  /// n'y repondent pas.
  void setPositionFilter(List<FootballPosition> positions) {
    final next = OfferQueryFilter(
      status: _activeFilter.status,
      endingAfter: _activeFilter.endingAfter,
      positions: List<FootballPosition>.unmodifiable(positions),
    );
    if (next.cacheKey == _activeFilter.cacheKey) {
      return;
    }

    _activeFilter = next;
    _offres.value = const <Offre>[];
    _isLoading.value = true;
    update();
    _fetchOffres();
  }

  void _fetchOffres() {
    final currentUid = _authSessionService.currentUser?.uid;
    final queryKey = _activeFilter.cacheKey;
    final hasActiveStream =
        _offresSubscription != null &&
        _activeAuthUid == currentUid &&
        _activeOffersQueryKey == queryKey;
    if (hasActiveStream) {
      return;
    }

    if (currentUid == null) {
      unawaited(_stopOffresStream(clearData: true));
      return;
    }
    if (_activeAuthUid != currentUid) {
      _offres.value = const <Offre>[];
    }
    if (_activeAuthUid != currentUid || _activeOffersQueryKey != queryKey) {
      _retryCount = 0;
    }
    final generation = ++_generation;
    _liveIds = {};
    _boundary = null;
    _activeAuthUid = currentUid;
    _activeOffersQueryKey = queryKey;
    _lastCursor = null;
    _hasLoadedAdditionalPages = false;
    _hasMoreOffres.value = false;
    _isLoadingMore.value = false;
    if (_offres.value.isEmpty) {
      _isLoading.value = true;
    }
    _offresSubscription?.cancel();

    _offresSubscription = _offerRepository
        .watchOffers(limit: _offerPageSize, filter: _activeFilter)
        .listen(
          (batch) {
            if (!_current(generation)) return;
            _retryCount = 0;
            final boundary = batch.boundary ?? batch.offers.lastOrNull?.id;
            if (boundary != _boundary) {
              _boundary = boundary;
              _pageGeneration++;
              _isLoadingMore.value = false;
              _hasLoadedAdditionalPages = false;
            }
            final previousIds = _liveIds;
            _liveIds = batch.offers.map((row) => row.id).toSet();
            if (_hasLoadedAdditionalPages) {
              final mergedById = <String, Offre>{
                for (final offer in _offres.value)
                  if (!previousIds.contains(offer.id)) offer.id: offer,
              };
              for (final offer in batch.offers) {
                mergedById[offer.id] = offer;
              }
              _offres.value = _sortOffers(mergedById.values);
            } else {
              _lastCursor = batch.cursor;
              _hasMoreOffres.value =
                  batch.cursor != null && batch.fetchedCount >= _offerPageSize;
              _offres.value = _sortOffers(batch.offers);
            }
            update();
            _isLoading.value = false;
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!_current(generation)) return;
            // A failed asyncMap conversion need not terminate its upstream.
            _offresSubscription?.cancel();
            _offresSubscription = null;
            _generation++;
            _isLoadingMore.value = false;
            _hasMoreOffres.value = false;
            _isLoading.value = false;
            AppLogger.error(
              'offers stream stopped; the tab will not refresh until it is '
              'rebound',
              source: 'offers/watch',
              error: error,
              stackTrace: stackTrace,
            );

            if (_isPermissionDenied(error)) {
              _offres.value = const <Offre>[];
              final hasResolvedSession =
                  Get.isRegistered<UserController>() &&
                  Get.find<UserController>().user != null;
              if (hasResolvedSession &&
                  _authSessionService.currentUser != null) {
                unawaited(_handleProtectedAccessDenied());
                return;
              }
            }
            unawaited(_scheduleRebind());
          },
        );
  }

  Future<void> _scheduleRebind() async {
    if (_retryCount >= 3) return;
    final generation = _generation;
    await Future<void>.delayed(Duration(seconds: 2 * ++_retryCount));
    if (_current(generation) && _offresSubscription == null) _fetchOffres();
  }

  Future<void> loadMoreOffres() async {
    if (_isLoadingMore.value || !_hasMoreOffres.value) {
      return;
    }

    final cursor = _lastCursor;
    if (cursor == null) {
      _hasMoreOffres.value = false;
      return;
    }

    final generation = _generation;
    final pageGeneration = _pageGeneration;
    bool valid() => _current(generation) && pageGeneration == _pageGeneration;
    if (!valid()) return;
    _isLoadingMore.value = true;
    try {
      final page = await _offerRepository.fetchOffersPage(
        limit: _offerPageSize,
        startAfter: cursor,
        filter: _activeFilter,
      );

      if (!valid()) return;
      final mergedById = <String, Offre>{
        for (final offer in _offres.value) offer.id: offer,
      };
      for (final offer in page.offers) {
        mergedById[offer.id] = offer;
      }

      _lastCursor = page.cursor;
      _hasMoreOffres.value =
          page.cursor != null && page.fetchedCount >= _offerPageSize;
      if (page.fetchedCount > 0) {
        _hasLoadedAdditionalPages = true;
      }
      _offres.value = _sortOffers(mergedById.values);
      update();
    } on FirebaseException catch (error, stackTrace) {
      if (!valid()) return;
      AppLogger.warning(
        'Erreur pagination Firestore pour les offres: $error',
        source: 'OffreController.loadMoreOffres',
        error: error,
        stackTrace: stackTrace,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
      }
    } catch (error, stackTrace) {
      if (!valid()) return;
      AppLogger.warning(
        'Erreur pagination offres: $error',
        source: 'OffreController.loadMoreOffres',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      if (valid()) _isLoadingMore.value = false;
    }
  }

  Future<void> _stopOffresStream({bool clearData = false}) async {
    _generation++;
    _retryCount = 0;
    _liveIds = {};
    _boundary = null;
    final previous = _offresSubscription;
    _offresSubscription = null;
    _activeAuthUid = null;
    _activeOffersQueryKey = null;
    _activeFilter = const OfferQueryFilter();
    _lastCursor = null;
    _hasLoadedAdditionalPages = false;
    _hasMoreOffres.value = false;
    _isLoadingMore.value = false;

    if (clearData) {
      _offres.value = const <Offre>[];
      _isLoading.value = false;
      update();
    }
    await previous?.cancel();
  }

  Future<void> incrementVues({
    required Offre offre,
    required AppUser viewer,
  }) async {
    if (viewer.uid == offre.recruteur.uid) return;

    try {
      await _offerRepository.incrementViews(offer: offre, viewer: viewer);
    } catch (e, st) {
      AppLogger.warning(
        'Erreur incrementation vues: $e',
        source: 'OffreController.incrementVues',
        error: e,
        stackTrace: st,
      );
    }
  }

  Future<ActionResponse> publierOffre(Offre offre, AppUser utilisateur) async {
    if (!utilisateur.canPublishOpportunities) {
      return ActionResponse.failure(
        code: 'permission-denied',
        message: 'offreCreatePublisherOnlyMessage'.tr,
        toast: ToastLevel.info,
      );
    }

    try {
      final generation = _generation;
      await _offerRepository.publishOffer(offre);
      if (_authSessionService.currentUser?.uid != utilisateur.uid) {
        return _sessionRevokedResponse();
      }
      if (_current(generation)) _insertLocalOffer(offre);

      final fanoutResult = await _notifierJoueurs(offre, utilisateur);
      if (!fanoutResult.success) {
        return ActionResponse(
          success: true,
          message: 'offreCreatedNotificationFailedMessage'.tr,
          code: 'published_notification_failed',
          toast: ToastLevel.info,
        );
      }

      return ActionResponse(
        success: true,
        code: 'published',
        message: 'offreCreatedSuccessMessage'.tr,
        toast: ToastLevel.success,
      );
    } on FirebaseException catch (error, st) {
      // .error, not .warning: a reported "crash on publish" was untraceable
      // in client_logs because AppLogLevel.warning is sampled in
      // production (see AppLogger._shouldSendToRemote) -- a repeat failure
      // here would have had an 85% chance of leaving no trace at all. This
      // is the one offer-creation failure path a user could mistake for a
      // crash, so it must always reach client_logs.
      AppLogger.error(
        'Erreur lors de la publication de l’offre: $error',
        source: 'OffreController.publierOffre',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        return _sessionRevokedResponse();
      }
      return ActionResponse.failure(
        code: 'publish_failed',
        message: 'offreCreateFailedMessage'.tr,
      );
    } catch (e, st) {
      AppLogger.error(
        'Erreur lors de la publication de l’offre: $e',
        source: 'OffreController.publierOffre',
        error: e,
        stackTrace: st,
      );
      return ActionResponse.failure(
        code: 'publish_failed',
        message: 'offreCreateFailedMessage'.tr,
      );
    }
  }

  Future<ActionResponse> _notifierJoueurs(
    Offre offre,
    AppUser recruteur,
  ) async {
    final response = await PushNotificationService.sendOfferFanout(
      offerId: offre.id,
      // Composed in the publisher's own locale, not each recipient's --
      // same limitation as event_controller.dart's notification.
      title: 'offreNewNotificationTitle'.tr,
      body: 'offreNewNotificationBody'.trParams({'name': recruteur.nom}),
    );

    if (!response.success) {
      AppLogger.warning(
        'Erreur lors de l’envoi des notifications offre: ${response.message}',
        source: 'OffreController._notifierJoueurs',
      );
    }

    return response;
  }

  Future<ActionResponse> modifierOffre(Offre offre, AppUser utilisateur) async {
    if (utilisateur.uid != offre.recruteur.uid) {
      return ActionResponse.failure(
        code: 'permission-denied',
        message: 'offreUpdateOwnOnlyMessage'.tr,
        toast: ToastLevel.info,
      );
    }

    try {
      final generation = _generation;
      await _offerRepository.updateOffer(offre);
      if (_current(generation)) _replaceLocalOffer(offre);
      return ActionResponse(
        success: true,
        code: 'updated',
        message: 'offreUpdateSuccessMessage'.tr,
        toast: ToastLevel.success,
      );
    } on FirebaseException catch (error, st) {
      AppLogger.warning(
        'Erreur lors de la modification de l’offre: $error',
        source: 'OffreController.modifierOffre',
        error: error,
        stackTrace: st,
      );

      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        return _sessionRevokedResponse();
      }

      return ActionResponse.failure(
        code: 'update_failed',
        message: 'offreUpdateFailedMessage'.tr,
      );
    } catch (e, st) {
      AppLogger.warning(
        'Erreur lors de la modification de l’offre: $e',
        source: 'OffreController.modifierOffre',
        error: e,
        stackTrace: st,
      );

      return ActionResponse.failure(
        code: 'update_failed',
        message: 'offreUpdateFailedMessage'.tr,
      );
    }
  }

  Future<ActionResponse> changerStatut(
    Offre offre,
    String nouveauStatut,
    AppUser utilisateur,
  ) async {
    if (utilisateur.uid != offre.recruteur.uid) {
      return ActionResponse.failure(
        code: 'permission-denied',
        message: 'offreUpdateOwnOnlyMessage'.tr,
        toast: ToastLevel.info,
      );
    }

    final normalized = Offre.normalizeStatus(nouveauStatut);
    const allowed = <String>{'brouillon', 'ouverte', 'fermee', 'archivee'};
    if (!allowed.contains(normalized)) {
      return ActionResponse.failure(
        code: 'invalid-argument',
        message: 'offreInvalidStatusMessage'.tr,
        toast: ToastLevel.info,
      );
    }

    try {
      final generation = _generation;
      await _offerRepository.updateStatus(
        offerId: offre.id,
        status: normalized,
      );
      offre.statut = normalized;
      offre.lastUpdated = DateTime.now();
      if (_current(generation)) _replaceLocalOffer(offre);

      return ActionResponse(
        success: true,
        code: 'status_updated',
        message: 'offreStatusUpdatedMessage'.trParams({'status': normalized}),
        toast: ToastLevel.success,
      );
    } on FirebaseException catch (error, st) {
      AppLogger.warning(
        'Erreur lors du changement de statut offre: $error',
        source: 'OffreController.changerStatut',
        error: error,
        stackTrace: st,
      );

      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        return _sessionRevokedResponse();
      }

      return ActionResponse.failure(
        code: 'status_update_failed',
        message: 'offreStatusUpdateFailedMessage'.tr,
      );
    } catch (e, st) {
      AppLogger.warning(
        'Erreur lors du changement de statut offre: $e',
        source: 'OffreController.changerStatut',
        error: e,
        stackTrace: st,
      );

      return ActionResponse.failure(
        code: 'status_update_failed',
        message: 'offreStatusUpdateFailedMessage'.tr,
      );
    }
  }

  Future<ActionResponse> supprimerOffre(
    String offreId,
    AppUser utilisateur,
    Offre offre,
  ) async {
    if (utilisateur.uid != offre.recruteur.uid) {
      return ActionResponse.failure(
        code: 'permission-denied',
        message: 'offreDeleteOwnOnlyMessage'.tr,
        toast: ToastLevel.info,
      );
    }

    try {
      final generation = _generation;
      await _offerRepository.deleteOffer(offreId);
      if (_current(generation)) _removeLocalOffer(offreId);
      return ActionResponse(
        success: true,
        code: 'deleted',
        message: 'offreDeleteSuccessMessage'.tr,
        toast: ToastLevel.success,
      );
    } on FirebaseException catch (error, st) {
      AppLogger.warning(
        'Erreur lors de la suppression de l’offre: $error',
        source: 'OffreController.supprimerOffre',
        error: error,
        stackTrace: st,
      );

      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        return _sessionRevokedResponse();
      }

      return ActionResponse.failure(
        code: 'delete_failed',
        message: 'offreDeleteFailedMessage'.tr,
      );
    } catch (e, st) {
      AppLogger.warning(
        'Erreur lors de la suppression de l’offre: $e',
        source: 'OffreController.supprimerOffre',
        error: e,
        stackTrace: st,
      );

      return ActionResponse.failure(
        code: 'delete_failed',
        message: 'offreDeleteFailedMessage'.tr,
      );
    }
  }

  Future<ActionResponse> postulerOffre(AppUser joueur, Offre offre) async {
    if (joueur.role != 'joueur' || joueur.isMinorProfile) {
      return ActionResponse.failure(
        code: 'permission-denied',
        message: 'offreApplyPlayersOnlyMessage'.tr,
        toast: ToastLevel.info,
      );
    }

    if (_authSessionService.currentUser?.uid != joueur.uid) {
      return _sessionRevokedResponse();
    }
    final previousCandidates = ParticipationSnapshot(
      offre.candidats,
      offre.privateParticipantCount,
    );
    _setLocalOfferCandidateState(offre, joueur, applied: true);

    try {
      await _offerRepository.applyToOffer(player: joueur, offer: offre);
      if (_authSessionService.currentUser?.uid != joueur.uid) {
        return _sessionRevokedResponse();
      }
      _setLocalOfferCandidateState(offre, joueur, applied: true);

      return ActionResponse(
        success: true,
        code: 'applied',
        message: 'offreApplySuccessMessage'.tr,
        toast: ToastLevel.success,
      );
    } on OfferRepositoryException catch (e) {
      if (_authSessionService.currentUser?.uid != joueur.uid) {
        return _sessionRevokedResponse();
      }
      if (e.code == 'already_applied') {
        _setLocalOfferCandidateState(offre, joueur, applied: true);
      } else {
        _restoreLocalOfferCandidates(offre, previousCandidates);
      }
      return _offerRepositoryExceptionResponse(e);
    } on FirebaseException catch (error, st) {
      if (_authSessionService.currentUser?.uid != joueur.uid) {
        return _sessionRevokedResponse();
      }
      _restoreLocalOfferCandidates(offre, previousCandidates);
      AppLogger.warning(
        'Erreur lors de la postulation offre: $error',
        source: 'OffreController.postulerOffre',
        error: error,
        stackTrace: st,
      );

      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        return _sessionRevokedResponse();
      }

      return ActionResponse.failure(
        code: 'apply_failed',
        message: 'offreApplyFailedMessage'.tr,
      );
    } catch (e, st) {
      _restoreLocalOfferCandidates(offre, previousCandidates);
      AppLogger.warning(
        'Erreur lors de la postulation offre: $e',
        source: 'OffreController.postulerOffre',
        error: e,
        stackTrace: st,
      );

      return ActionResponse.failure(
        code: 'apply_failed',
        message: 'offreApplyFailedMessage'.tr,
      );
    }
  }

  Future<ActionResponse> seDesinscrireOffre(AppUser joueur, Offre offre) async {
    if (joueur.role != 'joueur' || joueur.isMinorProfile) {
      return ActionResponse.failure(
        code: 'permission-denied',
        message: 'offreWithdrawPlayersOnlyMessage'.tr,
        toast: ToastLevel.info,
      );
    }

    if (_authSessionService.currentUser?.uid != joueur.uid) {
      return _sessionRevokedResponse();
    }
    final previousCandidates = ParticipationSnapshot(
      offre.candidats,
      offre.privateParticipantCount,
    );
    _setLocalOfferCandidateState(offre, joueur, applied: false);

    try {
      await _offerRepository.withdrawFromOffer(player: joueur, offer: offre);
      if (_authSessionService.currentUser?.uid != joueur.uid) {
        return _sessionRevokedResponse();
      }
      _setLocalOfferCandidateState(offre, joueur, applied: false);

      return ActionResponse(
        success: true,
        code: 'withdrawn',
        message: 'offreWithdrawSuccessMessage'.tr,
        toast: ToastLevel.success,
      );
    } on OfferRepositoryException catch (e) {
      if (_authSessionService.currentUser?.uid != joueur.uid) {
        return _sessionRevokedResponse();
      }
      if (e.code == 'not_applied') {
        _setLocalOfferCandidateState(offre, joueur, applied: false);
      } else {
        _restoreLocalOfferCandidates(offre, previousCandidates);
      }
      return _offerRepositoryExceptionResponse(e);
    } on FirebaseException catch (error, st) {
      if (_authSessionService.currentUser?.uid != joueur.uid) {
        return _sessionRevokedResponse();
      }
      _restoreLocalOfferCandidates(offre, previousCandidates);
      AppLogger.warning(
        'Erreur lors de la désinscription offre: $error',
        source: 'OffreController.seDesinscrireOffre',
        error: error,
        stackTrace: st,
      );

      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        return _sessionRevokedResponse();
      }

      return ActionResponse.failure(
        code: 'withdraw_failed',
        message: 'offreWithdrawFailedMessage'.tr,
      );
    } catch (e, st) {
      _restoreLocalOfferCandidates(offre, previousCandidates);
      AppLogger.warning(
        'Erreur lors de la désinscription offre: $e',
        source: 'OffreController.seDesinscrireOffre',
        error: e,
        stackTrace: st,
      );

      return ActionResponse.failure(
        code: 'withdraw_failed',
        message: 'offreWithdrawFailedMessage'.tr,
      );
    }
  }

  List<Offre> _sortOffers(Iterable<Offre> offers) {
    return offers.toList(growable: false)
      ..sort((a, b) => b.dateCreation.compareTo(a.dateCreation));
  }

  void _setLocalOfferCandidateState(
    Offre offer,
    AppUser player, {
    required bool applied,
  }) {
    if (!_offres.value.any((row) => identical(row, offer))) return;
    offer.privateParticipantCount = OpportunityParticipation.adjustedCount(
      offer.privateParticipantCount,
      wasPresent: offer.candidats.any((row) => row.uid == player.uid),
      present: applied,
    );
    offer.candidats.removeWhere((candidate) => candidate.uid == player.uid);
    if (applied) {
      offer.candidats.add(player);
    }
    _offres.value = List<Offre>.of(_offres.value);
    update();
  }

  void _restoreLocalOfferCandidates(
    Offre offer,
    ParticipationSnapshot previousCandidates,
  ) {
    if (!_offres.value.any((row) => identical(row, offer))) return;
    offer.candidats = previousCandidates.players;
    offer.privateParticipantCount = previousCandidates.total;
    _offres.value = List<Offre>.of(_offres.value);
    update();
  }

  /// Remplace l'entree locale par l'offre qui vient d'etre enregistree, sans
  /// reprendre les champs que le serveur possede.
  ///
  /// `updateOffer` ne les envoie plus -- voir `_serverOwnedOfferFields` --
  /// donc l'objet soumis par le formulaire porte l'etat d'il y a dix minutes.
  /// Le recopier ici annulerait la moitie du benefice : Firestore serait juste
  /// et l'ecran faux, et il resterait faux. `snapshots()` ne redelivre pas :
  /// la compensation de latence a deja pousse le bon document avant que
  /// `await` ne rende la main, et l'acquittement serveur qui suit n'est qu'un
  /// changement de metadonnees, que le flux ne rediffuse pas par defaut. Le
  /// recruteur verrait ses candidatures tomber a zero juste apres avoir
  /// enregistre -- l'apparence exacte de la panne qu'on vient de supprimer.
  void _replaceLocalOffer(Offre offer) {
    final existing = _offres.value;
    final index = existing.indexWhere((candidate) => candidate.id == offer.id);
    if (index == -1) {
      update();
      return;
    }

    final previous = existing[index];
    offer.participationUnavailable = previous.participationUnavailable;
    offer.privateParticipantCount = previous.privateParticipantCount;
    offer.candidats = previous.candidats;
    offer.vues = previous.vues;
    offer.viewedBy = previous.viewedBy;

    final next = List<Offre>.from(existing);
    next[index] = offer;
    _offres.value = _sortOffers(next);
    update();
  }

  /// Ajoute l'offre qui vient d'etre publiee a la liste locale.
  ///
  /// `publierOffre` est la seule mutation de ce controleur qui ne touchait
  /// pas `_offres.value` : modifier, supprimer, postuler et se desinscrire le
  /// font toutes immediatement apres leur ecriture, mais publier comptait
  /// uniquement sur `watchOffers` pour faire reapparaitre le nouveau document
  /// -- un aller-retour serveur que l'ecran peut quitter avant qu'il arrive.
  /// Sans retour local, l'offre restait invisible jusqu'a ce que quelque
  /// chose d'autre relance `_fetchOffres` (changement de session, filtre),
  /// ce qui n'arrivait en pratique qu'au redemarrage de l'application.
  void _insertLocalOffer(Offre offer) {
    final existing = _offres.value;
    if (existing.any((candidate) => candidate.id == offer.id)) {
      return;
    }

    _offres.value = _sortOffers([...existing, offer]);
    update();
  }

  void _removeLocalOffer(String offerId) {
    final next = _offres.value
        .where((offer) => offer.id != offerId)
        .toList(growable: false);
    if (next.length == _offres.value.length) {
      return;
    }

    _offres.value = next;
    update();
  }
}
