import 'dart:async';

import 'package:adfoot/controller/push_notification.dart';
import 'package:adfoot/controller/user_controller.dart';
import 'package:adfoot/models/action_response.dart';
import 'package:adfoot/models/event.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/auth/auth_diagnostics.dart';
import 'package:adfoot/services/auth/auth_session_service.dart';
import 'package:adfoot/services/events/event_repository.dart';
import 'package:adfoot/services/opportunity_participation.dart';
import 'package:adfoot/utils/video_ui_strings.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:get/get.dart';
import 'package:adfoot/services/app_logger.dart';

class EventController extends GetxController {
  static const int _eventPageSize = EventRepository.defaultPageSize;

  EventController({
    EventRepository? eventRepository,
    AuthSessionService? authSessionService,
  }) : _eventRepository = eventRepository ?? EventRepository(),
       _authSessionService = authSessionService ?? AuthSessionService();

  final EventRepository _eventRepository;
  final AuthSessionService _authSessionService;

  final Rx<List<Event>> _events = Rx<List<Event>>([]);
  List<Event> get events => _events.value;

  final RxBool _isLoading = true.obs;
  bool get isLoading => _isLoading.value;

  final RxBool _isLoadingMore = false.obs;
  bool get isLoadingMore => _isLoadingMore.value;

  final RxBool _hasMoreEvents = false.obs;
  bool get hasMoreEvents => _hasMoreEvents.value;

  StreamSubscription<User?>? _authSub;
  StreamSubscription<EventLiveBatch>? _eventsSub;
  EventFeedCursor? _lastCursor;
  EventQueryFilter _activeFilter = const EventQueryFilter();
  String? _activeAuthUid;
  String? _activeEventsQueryKey;
  bool _hasLoadedAdditionalPages = false;
  int _generation = 0;
  int _pageGeneration = 0;
  int _retryCount = 0;
  Set<String> _liveIds = {};
  Object? _boundary;
  bool _current(int generation) =>
      generation == _generation && _activeAuthUid != null &&
      _authSessionService.currentUser?.uid == _activeAuthUid;
  int _rebindSerial = 0;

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

  @override
  void onInit() {
    super.onInit();
    _authSub = _authSessionService.idTokenChanges().listen(
      (user) {
        if (user == null) {
          unawaited(_stopEventsStream(clearData: true));
          return;
        }

        fetchEvents();
      },
      onError: (Object error) {
        // Nothing re-subscribes, so events stop following the session
        // entirely from here on. Same stream and same failure as
        // UserController's and ChatController's — one incident, one stage.
        AuthDiagnostics.failure(
          'auth state stream failed; events have stopped following the session',
          stage: 'auth_stream',
          error: error,
        );
      },
    );

    if (_authSessionService.currentUser != null) {
      fetchEvents();
    } else {
      _isLoading.value = false;
    }
  }

  /// Les postes actuellement demandes au serveur. Vide signifie « tous ».
  List<FootballPosition> get positionFilter => _activeFilter.positions;

  /// Change le filtre par poste et relance le fil.
  ///
  /// Le pendant exact de `OffreController.setPositionFilter`, et le seul filtre
  /// de l'ecran des evenements qui parte au serveur. Les autres -- statut,
  /// inscription, a venir, mes evenements, et desormais categorie d'age et
  /// niveau -- s'appliquent sur la page deja chargee, ou ils ne coutent rien.
  /// Celui-ci change la requete, donc l'index utilise, donc ce que « charger
  /// plus » rapporte : sans lui, un joueur qui cherche une detection de
  /// lateraux gauches paginerait tous les evenements pour en ecarter la
  /// plupart sur le telephone.
  ///
  /// Le fil est vide avant la relance : garder les evenements precedents le
  /// temps de la nouvelle page afficherait, sous un filtre par poste, des
  /// evenements qui n'y repondent pas.
  Future<void> setPositionFilter(List<FootballPosition> positions) {
    final next = EventQueryFilter(
      status: _activeFilter.status,
      endingAfter: _activeFilter.endingAfter,
      positions: List<FootballPosition>.unmodifiable(positions),
    );
    if (next.cacheKey == _activeFilter.cacheKey) {
      return Future<void>.value();
    }

    _events.value = const <Event>[];
    _isLoading.value = true;
    update();
    return fetchEvents(filter: next);
  }

  /// Ouvre ou reprend le fil.
  ///
  /// [filter] omis veut dire « celui qui est deja actif », et non « aucun » :
  /// `EventDetailScreen` rafraichit par `fetchEvents()` sans argument, et un
  /// defaut a `const EventQueryFilter()` aurait alors efface le filtre par
  /// poste en cours -- le fil serait revenu a tous les evenements sans que la
  /// barre de filtres ne bouge, donc sans que rien n'explique pourquoi.
  Future<void> fetchEvents({
    EventQueryFilter? filter,
    bool forceRefresh = false,
  }) async {
    final effectiveFilter = filter ?? _activeFilter;
    final currentUid = _authSessionService.currentUser?.uid;
    final queryKey = effectiveFilter.cacheKey;
    final hasActiveStream =
        _eventsSub != null &&
        _activeAuthUid == currentUid &&
        _activeEventsQueryKey == queryKey &&
        !forceRefresh;
    if (hasActiveStream) {
      return;
    }

    if (currentUid == null) {
      unawaited(_stopEventsStream(clearData: true));
      return;
    }
    if (_activeAuthUid != currentUid) {
      _events.value = const <Event>[];
    }
    if (_activeAuthUid != currentUid || _activeEventsQueryKey != queryKey) {
      _retryCount = 0;
    }
    final generation = ++_generation;
    _liveIds = {};
    _boundary = null;
    _activeAuthUid = currentUid;
    _activeEventsQueryKey = queryKey;
    _activeFilter = effectiveFilter;
    _lastCursor = null;
    _hasLoadedAdditionalPages = false;
    _hasMoreEvents.value = false;
    _isLoadingMore.value = false;
    if (_events.value.isEmpty) {
      _isLoading.value = true;
    }
    _eventsSub?.cancel();

    _eventsSub = _eventRepository
        .watchEvents(limit: _eventPageSize, filter: effectiveFilter)
        .listen(
          (batch) {
            if (!_current(generation)) return;
            _retryCount = 0;
            final boundary = batch.boundary ?? batch.events.lastOrNull?.id;
            if (boundary != _boundary) {
              _boundary = boundary;
              _pageGeneration++;
              _isLoadingMore.value = false;
              _hasLoadedAdditionalPages = false;
            }
            final previousIds = _liveIds;
            _liveIds = batch.events.map((row) => row.id).toSet();
            final updatedEvents = _prepareEvents(batch.events);
            if (_hasLoadedAdditionalPages) {
              final mergedById = <String, Event>{
                for (final event in _events.value)
                  if (!previousIds.contains(event.id)) event.id: event,
              };
              for (final event in updatedEvents) {
                mergedById[event.id] = event;
              }
              _events.value = _sortEvents(mergedById.values);
            } else {
              _lastCursor = batch.cursor;
              _hasMoreEvents.value =
                  batch.cursor != null && batch.fetchedCount >= _eventPageSize;
              _events.value = _sortEvents(updatedEvents);
            }
            update();
            _isLoading.value = false;
          },
          onError: (Object error) {
            if (!_current(generation)) return;
            // A failed asyncMap conversion need not terminate its upstream.
            _eventsSub?.cancel();
            _eventsSub = null;
            _generation++;
            _isLoadingMore.value = false;
            _hasMoreEvents.value = false;
            _isLoading.value = false;
            AppLogger.error(
              'events stream stopped; the tab will not refresh until it is '
              'rebound',
              source: 'events/watch',
              error: error,
            );

            if (_isPermissionDenied(error)) {
              _events.value = const <Event>[];
              final hasResolvedSession =
                  Get.isRegistered<UserController>() &&
                  Get.find<UserController>().user != null;
              if (hasResolvedSession &&
                  _authSessionService.currentUser != null) {
                // Refus veritable : l'acces a ete retire, et le rebranchement
                // n'y changerait rien.
                unawaited(_handleProtectedAccessDenied());
                return;
              }
            }

            // Tout le reste est une question de *moment*, pas de droit.
            unawaited(_scheduleRebind());
          },
        );
  }

  /// Rebranche apres un echec qui porte sur l'instant, non sur le droit.
  ///
  /// Un ecouteur ouvert avant que le jeton d'identification ait atteint le
  /// canal Firestore recoit `permission-denied`, et une souscription Firestore
  /// ne delivre plus rien apres une erreur. Le handle est relache juste
  /// au-dessus pour qu'un `fetchEvents` ulterieur puisse rebrancher -- mais la
  /// seule chose qui l'appelait etait la rotation horaire du jeton
  /// (`idTokenChanges`). L'onglet Evenements restait donc vide jusqu'a une
  /// heure, sur un compte qui avait tous les droits de le lire.
  ///
  /// La production l'a montre sans ambiguite : deux refus a 0,8 s d'intervalle,
  /// 89 secondes apres la creation du compte, sur un document dont
  /// `authDisabled` vaut `false`. Ce n'etait pas un refus d'acces, c'etait une
  /// course au demarrage de session.
  ///
  /// Borne et serialise : un retrait d'acces reel ne doit pas etre reessaye
  /// indefiniment -- `_handleProtectedAccessDenied` possede deja ce cas, et
  /// cette methode n'est pas appelee pour lui. Un rebranchement plus recent
  /// invalide celui qui dort, pour qu'une tentative tardive ne reinstalle pas
  /// un flux pour une session qui a change.
  Future<void> _scheduleRebind() async {
    final serial = ++_rebindSerial;

    if (_retryCount >= _rebindAttempts) return;
    final generation = _generation;
    await Future<void>.delayed(_rebindDelay * ++_retryCount);
    if (serial != _rebindSerial) return;
    if (_authSessionService.currentUser == null) return;
    if (!_current(generation)) return;
    if (_eventsSub != null) return;
    await fetchEvents(forceRefresh: true);
  }

  /// Nombre de rebranchements apres le premier echec.
  static const int _rebindAttempts = 3;

  /// Multiplie par le numero de tentative : 2 s, 4 s, puis 6 s. Large assez
  /// pour qu'un jeton en cours de propagation arrive, court assez pour que
  /// l'onglet se remplisse avant que l'utilisateur ne le quitte.
  static const Duration _rebindDelay = Duration(seconds: 2);

  Future<void> loadMoreEvents() async {
    if (_isLoadingMore.value || !_hasMoreEvents.value) {
      return;
    }

    final cursor = _lastCursor;
    if (cursor == null) {
      _hasMoreEvents.value = false;
      return;
    }

    final generation = _generation;
    final pageGeneration = _pageGeneration;
    bool valid() => _current(generation) && pageGeneration == _pageGeneration;
    if (!valid()) return;
    _isLoadingMore.value = true;
    try {
      final page = await _eventRepository.fetchEventsPage(
        limit: _eventPageSize,
        startAfter: cursor,
        filter: _activeFilter,
      );
      if (!valid()) return;
      final mergedById = <String, Event>{
        for (final event in _events.value) event.id: event,
      };
      for (final event in _prepareEvents(page.events)) {
        mergedById[event.id] = event;
      }

      _lastCursor = page.cursor;
      _hasMoreEvents.value =
          page.cursor != null && page.fetchedCount >= _eventPageSize;
      if (page.fetchedCount > 0) {
        _hasLoadedAdditionalPages = true;
      }
      _events.value = _sortEvents(mergedById.values);
      update();
    } on FirebaseException catch (error, st) {
      if (!valid()) return;
      AppLogger.warning(
        'Firestore events pagination failed: $error',
        source: 'EventController.loadMoreEvents',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
      }
    } catch (error, st) {
      if (!valid()) return;
      AppLogger.warning(
        'Event pagination failed: $error',
        source: 'EventController.loadMoreEvents',
        error: error,
        stackTrace: st,
      );
    } finally {
      if (valid()) _isLoadingMore.value = false;
    }
  }

  Future<void> _stopEventsStream({bool clearData = false}) async {
    _generation++;
    _retryCount = 0;
    _liveIds = {};
    _boundary = null;
    final previous = _eventsSub;
    _eventsSub = null;
    _activeAuthUid = null;
    _activeEventsQueryKey = null;
    _activeFilter = const EventQueryFilter();
    _lastCursor = null;
    _hasLoadedAdditionalPages = false;
    _hasMoreEvents.value = false;
    _isLoadingMore.value = false;

    if (clearData) {
      _events.value = const <Event>[];
      _isLoading.value = false;
      update();
    }
    await previous?.cancel();
  }

  @override
  void onClose() {
    _generation++;
    _rebindSerial++;
    _authSub?.cancel();
    _eventsSub?.cancel();
    super.onClose();
  }

  String newEventId() => _eventRepository.newEventId();

  /// Attache une affiche a un evenement deja cree.
  ///
  /// Deux temps, imposes par la regle de stockage : `isOwnedEventDoc` lit le
  /// document pour savoir qui televerse, donc l'evenement doit exister avant
  /// son image. L'appelant cree d'abord, attache ensuite.
  ///
  /// Un echec ici ne remet pas l'evenement en cause -- il est publie, il est
  /// visible, il lui manque une image. La reponse le dit sans faire croire que
  /// la publication a echoue.
  Future<ActionResponse> attachFlyer({
    required String eventId,
    required String filePath,
  }) async {
    try {
      final url = await _eventRepository.uploadFlyer(
        eventId: eventId,
        filePath: filePath,
      );
      await _eventRepository.setFlyerUrl(eventId: eventId, flyerUrl: url);
      return ActionResponse(
        success: true,
        code: 'flyer_attached',
        message: 'eventFlyerAddedMessage'.tr,
        toast: ToastLevel.none,
      );
    } on FirebaseException catch (error, st) {
      AppLogger.warning(
        'Televersement affiche evenement echoue: $error',
        source: 'EventController.attachFlyer',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        return _sessionRevokedResponse();
      }
      return ActionResponse.failure(
        code: 'flyer_failed',
        message: 'eventFlyerAddFailedMessage'.tr,
      );
    } catch (e, st) {
      AppLogger.warning(
        'Televersement affiche evenement echoue: $e',
        source: 'EventController.attachFlyer',
        error: e,
        stackTrace: st,
      );
      return ActionResponse.failure(
        code: 'flyer_failed',
        message: 'eventFlyerAddFailedMessage'.tr,
      );
    }
  }

  /// Retire l'affiche : le fichier, puis le champ.
  Future<ActionResponse> removeFlyer(String eventId) async {
    try {
      await _eventRepository.deleteFlyer(eventId);
      await _eventRepository.setFlyerUrl(eventId: eventId, flyerUrl: null);
      return ActionResponse(
        success: true,
        code: 'flyer_removed',
        message: 'eventFlyerRemovedMessage'.tr,
        toast: ToastLevel.none,
      );
    } catch (e, st) {
      AppLogger.warning(
        'Suppression affiche evenement echouee: $e',
        source: 'EventController.removeFlyer',
        error: e,
        stackTrace: st,
      );
      return ActionResponse.failure(
        code: 'flyer_remove_failed',
        message: 'eventFlyerRemoveFailedMessage'.tr,
      );
    }
  }

  /// Compte un lecteur, sans jamais faire echouer l'affichage pour autant.
  ///
  /// Le pendant exact de `OffreController.incrementVues`. Un compteur qui
  /// remonterait son echec a l'utilisateur couterait plus qu'il ne rapporte :
  /// l'evenement s'affiche, le compte se perd, et le journal le dit.
  Future<void> incrementVues({
    required Event event,
    required AppUser viewer,
  }) async {
    if (viewer.uid == event.organisateur.uid) return;

    try {
      await _eventRepository.incrementViews(event: event, viewer: viewer);
    } catch (e, st) {
      AppLogger.warning(
        'Erreur incrementation vues evenement: $e',
        source: 'EventController.incrementVues',
        error: e,
        stackTrace: st,
      );
    }
  }

  Future<ActionResponse> createEvent(Event event, AppUser utilisateur) async {
    final auth = _assertPublisherAuthorized(utilisateur);
    if (auth != null) return auth;

    try {
      final payload = Event(
        id: event.id,
        titre: event.titre,
        description: event.description,
        dateDebut: event.dateDebut,
        dateFin: event.dateFin,
        organisateur: event.organisateur,
        participants: event.participants,
        privateParticipantCount: event.privateParticipantCount,
        statut: Event.normalizeStatus(event.statut),
        lieu: event.lieu,
        estPublic: event.estPublic,
        createdAt: event.createdAt,
        // Sans ces trois lignes, publier un evenement perdrait son vocabulaire
        // en silence : cette reconstruction enumere les champs un a un, donc
        // tout champ oublie ici est un champ qui n'atteint jamais Firestore.
        positionCodes: event.positionCodes,
        ageCategories: event.ageCategories,
        clubLevel: event.clubLevel,
        capaciteMax: event.capaciteMax,
        tags: event.tags,
        streamingUrl: event.streamingUrl,
        flyerUrl: event.flyerUrl,
        views: event.views,
        archivedAt: event.archivedAt,
        lastUpdated: event.lastUpdated,
      );

      await _eventRepository.createEvent(payload);
      if (_authSessionService.currentUser?.uid != utilisateur.uid) {
        return _sessionRevokedResponse();
      }

      final fanout = await _notifyPlayersOfNewEvent(payload, utilisateur);
      if (!fanout.success) {
        return ActionResponse(
          success: true,
          code: 'created_notification_failed',
          message: 'eventCreatedNotificationFailedMessage'.tr,
          toast: ToastLevel.info,
        );
      }

      return ActionResponse(
        success: true,
        code: 'created',
        message: 'eventCreatedSuccessMessage'.tr,
        toast: ToastLevel.success,
      );
    } on FirebaseException catch (error, st) {
      AppLogger.warning(
        'Event creation failed: $error',
        source: 'EventController.createEvent',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        return _sessionRevokedResponse();
      }
      return ActionResponse.failure(
        code: 'create_failed',
        message: 'eventCreateFailedMessage'.tr,
      );
    } catch (e, st) {
      AppLogger.warning(
        'Event creation failed: $e',
        source: 'EventController.createEvent',
        error: e,
        stackTrace: st,
      );
      return ActionResponse.failure(
        code: 'create_failed',
        message: 'eventCreateFailedMessage'.tr,
      );
    }
  }

  Future<ActionResponse> updateEvent(Event event, AppUser utilisateur) async {
    final auth = _assertPublisherAuthorized(utilisateur);
    if (auth != null) return auth;

    if (utilisateur.uid != event.organisateur.uid) {
      return ActionResponse.failure(
        code: 'permission-denied',
        message: 'eventUpdateOwnOnlyMessage'.tr,
        toast: ToastLevel.info,
      );
    }

    try {
      final generation = _generation;
      await _eventRepository.updateEvent(event);
      if (_current(generation)) _replaceLocalEvent(event);
      return ActionResponse(
        success: true,
        code: 'updated',
        message: 'eventUpdateSuccessMessage'.tr,
        toast: ToastLevel.success,
      );
    } on FirebaseException catch (error, st) {
      AppLogger.warning(
        'Event update failed: $error',
        source: 'EventController.updateEvent',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        return _sessionRevokedResponse();
      }
      return ActionResponse.failure(
        code: 'update_failed',
        message: 'eventUpdateFailedMessage'.tr,
      );
    } catch (e, st) {
      AppLogger.warning(
        'Event update failed: $e',
        source: 'EventController.updateEvent',
        error: e,
        stackTrace: st,
      );
      return ActionResponse.failure(
        code: 'update_failed',
        message: 'eventUpdateFailedMessage'.tr,
      );
    }
  }

  Future<ActionResponse> deleteEvent(
    String eventId,
    AppUser utilisateur,
  ) async {
    final auth = _assertPublisherAuthorized(utilisateur);
    if (auth != null) return auth;

    try {
      final generation = _generation;
      final event = await _eventRepository.fetchEventById(eventId);
      if (_authSessionService.currentUser?.uid != utilisateur.uid) {
        return _sessionRevokedResponse();
      }
      if (event == null) {
        return ActionResponse.failure(
          code: 'not-found',
          message: 'eventNotFoundMessage'.tr,
          toast: ToastLevel.info,
        );
      }

      if (event.organisateur.uid != utilisateur.uid) {
        return ActionResponse.failure(
          code: 'permission-denied',
          message: 'eventDeleteOwnOnlyMessage'.tr,
          toast: ToastLevel.info,
        );
      }

      await _eventRepository.deleteEvent(eventId);
      if (_current(generation)) _removeLocalEvent(eventId);
      return ActionResponse(
        success: true,
        code: 'deleted',
        message: 'eventDeleteSuccessMessage'.tr,
        toast: ToastLevel.success,
      );
    } on FirebaseException catch (error, st) {
      AppLogger.warning(
        'Event deletion failed: $error',
        source: 'EventController.deleteEvent',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        return _sessionRevokedResponse();
      }
      return ActionResponse.failure(
        code: 'delete_failed',
        message: 'eventDeleteFailedMessage'.tr,
      );
    } catch (e, st) {
      AppLogger.warning(
        'Event deletion failed: $e',
        source: 'EventController.deleteEvent',
        error: e,
        stackTrace: st,
      );
      return ActionResponse.failure(
        code: 'delete_failed',
        message: 'eventDeleteFailedMessage'.tr,
      );
    }
  }

  Future<Event?> selectParticipant(Event event, AppUser player, bool selected) async {
    final generation = _generation;
    final organizerUid = _authSessionService.currentUser?.uid;
    if (organizerUid == null || organizerUid != event.organisateur.uid ||
        event.participationUnavailable) {
      return null;
    }
    await _eventRepository.selectParticipant(eventId: event.id,
      organizerUid: organizerUid, player: player, selected: selected);
    if (!_current(generation)) return null;
    final updated = await _eventRepository.fetchEventById(event.id);
    if (!_current(generation) || updated == null || updated.participationUnavailable ||
        updated.organisateur.uid != organizerUid ||
        updated.participants.any((row) => row.uid == player.uid) != selected) {
      return null;
    }
    final index = _events.value.indexWhere((entry) => entry.id == updated.id);
    if (index != -1) {
      _events.value = List<Event>.of(_events.value)..[index] = updated;
      update();
    }
    return updated;
  }

  Future<ActionResponse> registerToEvent(
    String eventId,
    AppUser participant,
  ) async {
    if (participant.role != 'joueur' || participant.isMinorProfile) {
      return ActionResponse.failure(
        code: 'permission-denied',
        message: 'eventRegisterPlayersOnlyMessage'.tr,
        toast: ToastLevel.info,
      );
    }

    if (_authSessionService.currentUser?.uid != participant.uid) {
      return _sessionRevokedResponse();
    }
    final localEvent = _findLocalEvent(eventId);
    final previousParticipants = localEvent == null
        ? null
        : ParticipationSnapshot(
            localEvent.participants,
            localEvent.privateParticipantCount,
          );
    if (localEvent != null) {
      _setLocalEventParticipantState(localEvent, participant, registered: true);
    }

    try {
      await _eventRepository.registerParticipant(
        eventId: eventId,
        participant: participant,
      );
      if (_authSessionService.currentUser?.uid != participant.uid) {
        return _sessionRevokedResponse();
      }
      if (localEvent != null) {
        _setLocalEventParticipantState(
          localEvent,
          participant,
          registered: true,
        );
      }

      return ActionResponse(
        success: true,
        code: 'registered',
        message: 'eventRegisterSuccessMessage'.tr,
        toast: ToastLevel.success,
      );
    } on EventRepositoryException catch (e) {
      if (_authSessionService.currentUser?.uid != participant.uid) {
        return _sessionRevokedResponse();
      }
      if (localEvent != null) {
        if (e.code == 'already_registered') {
          _setLocalEventParticipantState(
            localEvent,
            participant,
            registered: true,
          );
        } else if (previousParticipants != null) {
          _restoreLocalEventParticipants(localEvent, previousParticipants);
        }
      }
      return ActionResponse.failure(
        code: e.code,
        message: e.message,
        toast: ToastLevel.info,
      );
    } on FirebaseException catch (error, st) {
      if (_authSessionService.currentUser?.uid != participant.uid) {
        return _sessionRevokedResponse();
      }
      if (localEvent != null && previousParticipants != null) {
        _restoreLocalEventParticipants(localEvent, previousParticipants);
      }
      AppLogger.warning(
        'Event registration failed: $error',
        source: 'EventController.registerToEvent',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        return _sessionRevokedResponse();
      }
      return ActionResponse.failure(
        code: 'registration_failed',
        message: 'eventRegisterFailedMessage'.tr,
      );
    } catch (e, st) {
      if (localEvent != null && previousParticipants != null) {
        _restoreLocalEventParticipants(localEvent, previousParticipants);
      }
      AppLogger.warning(
        'Event registration failed: $e',
        source: 'EventController.registerToEvent',
        error: e,
        stackTrace: st,
      );
      return ActionResponse.failure(
        code: 'registration_failed',
        message: 'eventRegisterFailedMessage'.tr,
      );
    }
  }

  Future<ActionResponse> unregisterFromEvent(
    String eventId,
    AppUser participant,
  ) async {
    if (participant.role != 'joueur' || participant.isMinorProfile) {
      return ActionResponse.failure(
        code: 'permission-denied',
        message: 'eventUnregisterPlayersOnlyMessage'.tr,
        toast: ToastLevel.info,
      );
    }

    if (_authSessionService.currentUser?.uid != participant.uid) {
      return _sessionRevokedResponse();
    }
    final localEvent = _findLocalEvent(eventId);
    final previousParticipants = localEvent == null
        ? null
        : ParticipationSnapshot(
            localEvent.participants,
            localEvent.privateParticipantCount,
          );
    if (localEvent != null) {
      _setLocalEventParticipantState(
        localEvent,
        participant,
        registered: false,
      );
    }

    try {
      await _eventRepository.unregisterParticipant(
        eventId: eventId,
        participant: participant,
      );
      if (_authSessionService.currentUser?.uid != participant.uid) {
        return _sessionRevokedResponse();
      }
      if (localEvent != null) {
        _setLocalEventParticipantState(
          localEvent,
          participant,
          registered: false,
        );
      }

      return ActionResponse(
        success: true,
        code: 'unregistered',
        message: 'eventUnregisterSuccessMessage'.tr,
        toast: ToastLevel.success,
      );
    } on EventRepositoryException catch (e) {
      if (_authSessionService.currentUser?.uid != participant.uid) {
        return _sessionRevokedResponse();
      }
      if (localEvent != null) {
        if (e.code == 'not_registered') {
          _setLocalEventParticipantState(
            localEvent,
            participant,
            registered: false,
          );
        } else if (previousParticipants != null) {
          _restoreLocalEventParticipants(localEvent, previousParticipants);
        }
      }
      return ActionResponse.failure(
        code: e.code,
        message: e.message,
        toast: ToastLevel.info,
      );
    } on FirebaseException catch (error, st) {
      if (_authSessionService.currentUser?.uid != participant.uid) {
        return _sessionRevokedResponse();
      }
      if (localEvent != null && previousParticipants != null) {
        _restoreLocalEventParticipants(localEvent, previousParticipants);
      }
      AppLogger.warning(
        'Event unregistration failed: $error',
        source: 'EventController.unregisterFromEvent',
        error: error,
        stackTrace: st,
      );
      if (_isPermissionDenied(error)) {
        unawaited(_handleProtectedAccessDenied());
        return _sessionRevokedResponse();
      }
      return ActionResponse.failure(
        code: 'unregistration_failed',
        message: 'eventUnregisterFailedMessage'.tr,
      );
    } catch (e, st) {
      if (localEvent != null && previousParticipants != null) {
        _restoreLocalEventParticipants(localEvent, previousParticipants);
      }
      AppLogger.warning(
        'Event unregistration failed: $e',
        source: 'EventController.unregisterFromEvent',
        error: e,
        stackTrace: st,
      );
      return ActionResponse.failure(
        code: 'unregistration_failed',
        message: 'eventUnregisterFailedMessage'.tr,
      );
    }
  }

  ActionResponse? _assertPublisherAuthorized(AppUser utilisateur) {
    if (!utilisateur.canPublishOpportunities) {
      return ActionResponse.failure(
        code: 'permission-denied',
        message: 'eventPublisherOnlyMessage'.tr,
        toast: ToastLevel.info,
      );
    }
    return null;
  }

  List<Event> _prepareEvents(Iterable<Event> fetchedEvents) {
    final now = DateTime.now();
    final currentUid = _authSessionService.currentUser?.uid;
    final updatedEvents = <Event>[];

    for (final event in fetchedEvents) {
      final normalizedStatus = Event.normalizeStatus(event.statut);
      if (event.statut != normalizedStatus) {
        event.statut = normalizedStatus;
      }

      if (event.dateFin.isBefore(now) && normalizedStatus == 'ouvert') {
        // La fermeture n'est tentee que par l'organisateur.
        //
        // `firestore.rules` ne laisse changer `statut` qu'a
        // `resource.data.organisateur.uid == request.auth.uid`. Sans ce test,
        // toute personne qui ouvrait l'onglet Evenements tentait de fermer les
        // evenements expires de *tout le monde*, se faisait refuser, et
        // recommencait a chaque snapshot -- `_prepareEvents` est appele
        // depuis le flux temps reel et depuis la pagination.
        //
        // Mesure sur adfoot-production le 6 octobre : 80 `PERMISSION_DENIED`
        // identiques en dix minutes pour un seul utilisateur, et les
        // evenements expires restaient ouverts puisque l'ecriture n'aboutissait
        // jamais. Un travail qui ne pouvait pas reussir, paye en ecritures
        // refusees a chaque session, et qui occupait a lui seul 40 % de
        // `client_logs`.
        //
        // L'affichage local, lui, reste corrige pour tout le monde : un
        // evenement dont la date est passee se lit « ferme » sur l'ecran, que
        // le serveur l'ait enregistre ou non. C'est la seule partie qui
        // concernait le lecteur.
        if (currentUid != null && event.organisateur.uid == currentUid) {
          unawaited(
            _eventRepository
                .updateEventStatus(eventId: event.id, status: 'ferme')
                .catchError((error, stack) {
                  AppLogger.warning(
                    'Auto close event status update failed: $error',
                    source: 'EventController._prepareEvents',
                    error: error,
                    stackTrace: stack,
                  );
                }),
          );
        }

        event.statut = 'ferme';
        event.lastUpdated = now;
      }

      updatedEvents.add(event);
    }

    return updatedEvents;
  }

  List<Event> _sortEvents(Iterable<Event> events) {
    return events.toList(growable: false)
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  Event? _findLocalEvent(String eventId) {
    final index = _events.value.indexWhere((event) => event.id == eventId);
    return index == -1 ? null : _events.value[index];
  }

  void _setLocalEventParticipantState(
    Event event,
    AppUser participant, {
    required bool registered,
  }) {
    if (!identical(_findLocalEvent(event.id), event)) return;
    event.privateParticipantCount = OpportunityParticipation.adjustedCount(
      event.privateParticipantCount,
      wasPresent: event.participants.any((row) => row.uid == participant.uid),
      present: registered,
    );
    event.participants.removeWhere(
      (candidate) => candidate.uid == participant.uid,
    );
    if (registered) {
      event.participants.add(participant);
    }
    _events.value = List<Event>.of(_events.value);
    update();
  }

  void _restoreLocalEventParticipants(
    Event event,
    ParticipationSnapshot previousParticipants,
  ) {
    if (!identical(_findLocalEvent(event.id), event)) return;
    event.privateParticipantCount = previousParticipants.total;
    event.participants
      ..clear()
      ..addAll(previousParticipants.players);
    _events.value = List<Event>.of(_events.value);
    update();
  }

  /// Remplace l'entree locale par l'evenement qui vient d'etre enregistre,
  /// sans reprendre les champs que le serveur possede.
  ///
  /// Le pendant exact de `OffreController._replaceLocalOffer`, meme raison :
  /// `updateEvent` n'envoie plus `participants`, `views` ni `viewedBy` -- voir
  /// `_serverOwnedEventFields` -- donc l'objet soumis porte l'etat d'avant
  /// l'ouverture du formulaire. `participants` etant `final`, il faut
  /// reconstruire plutot qu'assigner.
  void _replaceLocalEvent(Event event) {
    final existing = _events.value;
    final index = existing.indexWhere((candidate) => candidate.id == event.id);
    if (index == -1) {
      update();
      return;
    }

    final previous = existing[index];
    final merged = Event(
      id: event.id,
      titre: event.titre,
      description: event.description,
      dateDebut: event.dateDebut,
      dateFin: event.dateFin,
      organisateur: event.organisateur,
      participants: previous.participants,
        privateParticipantCount: previous.privateParticipantCount,
      statut: event.statut,
      lieu: event.lieu,
      estPublic: event.estPublic,
      createdAt: event.createdAt,
      positionCodes: event.positionCodes,
      ageCategories: event.ageCategories,
      clubLevel: event.clubLevel,
      capaciteMax: event.capaciteMax,
      tags: event.tags,
      streamingUrl: event.streamingUrl,
      flyerUrl: event.flyerUrl,
      views: previous.views,
      viewedBy: previous.viewedBy,
      archivedAt: event.archivedAt,
      lastUpdated: event.lastUpdated,
    );

    merged.participationUnavailable = previous.participationUnavailable;
    final next = List<Event>.from(existing);
    next[index] = merged;
    _events.value = _sortEvents(next);
    update();
  }

  void _removeLocalEvent(String eventId) {
    final next = _events.value
        .where((event) => event.id != eventId)
        .toList(growable: false);
    if (next.length == _events.value.length) {
      return;
    }

    _events.value = next;
    update();
  }

  Future<ActionResponse> _notifyPlayersOfNewEvent(
    Event event,
    AppUser utilisateur,
  ) {
    return PushNotificationService.sendEventFanout(
      eventId: event.id,
      // Composed in the publisher's own locale, not each recipient's --
      // same limitation as chat_controller.dart's message notification.
      title: 'eventNewNotificationTitle'.tr,
      body: 'eventNewNotificationBody'.trParams({
        'name': utilisateur.nom,
        'title': event.titre,
      }),
    );
  }
}
