import 'package:adfoot/services/opportunity_participation.dart';
import 'dart:io';

import 'package:adfoot/models/event.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/app_logger.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:get/get.dart';

class EventRepositoryException implements Exception {
  const EventRepositoryException({required this.code, required this.message});

  final String code;
  final String message;
}

class EventFeedCursor {
  const EventFeedCursor._(this.snapshot);

  final DocumentSnapshot<Map<String, dynamic>> snapshot;
}

class EventFeedPage {
  const EventFeedPage({
    required this.events,
    required this.cursor,
    required this.fetchedCount,
  });

  final List<Event> events;
  final EventFeedCursor? cursor;
  final int fetchedCount;
}

class EventLiveBatch {
  final Object? boundary;
  const EventLiveBatch({
    this.boundary,
    required this.events,
    required this.cursor,
    required this.fetchedCount,
  });

  final List<Event> events;
  final EventFeedCursor? cursor;
  final int fetchedCount;
}

class EventQueryFilter {
  const EventQueryFilter({
    this.status,
    this.endingAfter,
    this.positions = const <FootballPosition>[],
  });

  final String? status;
  final DateTime? endingAfter;

  /// Postes vises. Vide signifie « tous ».
  ///
  /// Le seul critere footballistique servi par le serveur, et c'est la meme
  /// contrainte que pour l'offre, pas un choix de produit : un index composite
  /// Firestore n'accepte qu'un seul champ tableau, et `ageCategories` en est un
  /// second. Le poste est aussi le bon des deux -- le plus selectif, et celui
  /// qu'un joueur pose en premier.
  final List<FootballPosition> positions;

  bool get hasDateFilter => endingAfter != null;

  /// Les codes envoyes a Firestore, plafonnes par `array-contains-any`.
  List<String> get positionCodesForQuery => positions
      .take(FootballPosition.maxPerQuery)
      .map((position) => position.code)
      .toList();

  String get cacheKey {
    final normalizedStatus = status == null
        ? 'all'
        : Event.normalizeStatus(status!).trim();
    final dateKey = endingAfter?.millisecondsSinceEpoch.toString() ?? 'all';
    // Trie, sinon deux selections identiques faites dans un ordre different
    // relanceraient le flux pour rien.
    final positionKey = positions.isEmpty
        ? 'all'
        : (positions.map((position) => position.code).toList()..sort()).join(
            ',',
          );
    return '$normalizedStatus:$dateKey:$positionKey';
  }
}

class EventRepository {
  static const int defaultPageSize = 40;

  EventRepository({FirebaseFirestore? firestore, FirebaseStorage? storage})
    : _firestore = firestore ?? FirebaseFirestore.instance,
      _injectedStorage = storage;

  final FirebaseFirestore _firestore;

  // Resolu a l'usage : `FirebaseStorage.instance` lance quand aucune app
  // Firebase n'est demarree, et les tests construisent ce depot avec un
  // Firestore factice sans jamais toucher au stockage.
  final FirebaseStorage? _injectedStorage;

  FirebaseStorage get _storage => _injectedStorage ?? FirebaseStorage.instance;

  CollectionReference<Map<String, dynamic>> get _eventsCollection =>
      _firestore.collection('events');

  String newEventId() => _eventsCollection.doc().id;

  Stream<EventLiveBatch> watchEvents({
    int limit = defaultPageSize,
    EventQueryFilter filter = const EventQueryFilter(),
  }) {
    return _buildQuery(filter).limit(limit).snapshots().asyncMap((snapshot) async {
      final last = snapshot.docs.lastOrNull;
      return EventLiveBatch(
        boundary: last == null ? null : (
          last.id, last.data()['createdAt'],
          filter.endingAfter == null ? null : last.data()['dateFin'],
        ),
        events: await _eventsFromDocs(snapshot.docs),
        cursor: snapshot.docs.isEmpty
            ? null
            : EventFeedCursor._(snapshot.docs.last),
        fetchedCount: snapshot.docs.length,
      );
    });
  }

  Future<EventFeedPage> fetchEventsPage({
    int limit = defaultPageSize,
    EventFeedCursor? startAfter,
    EventQueryFilter filter = const EventQueryFilter(),
  }) async {
    Query<Map<String, dynamic>> query = _buildQuery(filter).limit(limit);

    if (startAfter != null) {
      query = query.startAfterDocument(startAfter.snapshot);
    }

    final snapshot = await query.get();
    return EventFeedPage(
      events: await _eventsFromDocs(snapshot.docs),
      cursor: snapshot.docs.isEmpty
          ? startAfter
          : EventFeedCursor._(snapshot.docs.last),
      fetchedCount: snapshot.docs.length,
    );
  }

  Future<void> createEvent(Event event) {
    final payload = event.toMap();
    payload['statut'] = Event.normalizeStatus(event.statut);
    payload['lastUpdated'] = FieldValue.serverTimestamp();
    return _eventsCollection.doc(event.id).set(payload);
  }

  /// Compte un lecteur, une fois.
  ///
  /// Transpose mot pour mot ce que fait `OfferRepository.incrementViews`, y
  /// compris sa semantique : l'appelant compte une impression dans la liste,
  /// pas une ouverture de fiche. Les deux nombres doivent vouloir dire la
  /// meme chose, sans quoi comparer une offre et un evenement ne veut rien
  /// dire.
  ///
  /// L'organisateur ne compte pas dans son propre evenement, et la liste
  /// `viewedBy` fait office de dedoublonnage -- relue dans la transaction
  /// plutot que depuis l'objet recu, qui peut dater.
  Future<void> incrementViews({
    required Event event,
    required AppUser viewer,
  }) async {
    if (viewer.uid == event.organisateur.uid) return;

    final docRef = _eventsCollection.doc(event.id);
    return OpportunityParticipation.update(
      docRef,
      action: 'view',
      knownPrivate: event.privateParticipantCount != null,
      writeLegacy: (txn, snap) {
        final data = snap.data();
        if (data == null) return;

        final rawOrganiser = data['organisateur'];
        final organiserMap = rawOrganiser is Map
            ? Map<String, dynamic>.from(rawOrganiser)
            : null;
        final organiserId = organiserMap?['uid']?.toString();

        final viewedByRaw = data['viewedBy'];
        final viewedBy = viewedByRaw is List
            ? viewedByRaw.map((entry) => entry.toString()).toList()
            : <String>[];

        if (viewer.uid == organiserId || viewedBy.contains(viewer.uid)) {
          return;
        }

        txn.update(docRef, {
          'views': FieldValue.increment(1),
          'viewedBy': FieldValue.arrayUnion([viewer.uid]),
          'lastUpdated': FieldValue.serverTimestamp(),
        });
      },
    );
  }

  /// Les champs qu'une mise a jour ne doit jamais reecrire.
  ///
  /// Le pendant exact de `_serverOwnedOfferFields`, meme raison et meme forme.
  /// `participants` bouge par `registerParticipant` et `unregisterParticipant`,
  /// `views` et `viewedBy` par `incrementViews`, tous en transaction et sous
  /// une regle qui verifie le mouvement exact ; aucun formulaire ne les edite.
  ///
  /// Les renvoyer depuis un `Event` reconstruit faisait perdre l'inscription
  /// arrivee pendant que le formulaire etait ouvert -- ou, depuis le menu de
  /// statut de la liste, pendant le temps d'un appui. Le joueur voyait son
  /// inscription confirmee et disparaissait de la liste de l'organisateur,
  /// sans erreur nulle part, l'ecriture etant parfaitement legale.
  static const List<String> _serverOwnedEventFields = <String>[
    'participants',
    'views',
    'viewedBy',
  ];

  Future<void> updateEvent(Event event) {
    final payload = event.toMap();
    final status = Event.normalizeStatus(event.statut);
    payload['statut'] = status;
    payload['lastUpdated'] = FieldValue.serverTimestamp();
    if (status == 'archive') {
      payload['archivedAt'] = FieldValue.serverTimestamp();
    } else {
      payload['archivedAt'] = FieldValue.delete();
    }
    if (event.streamingUrl == null) {
      payload['streamingUrl'] = FieldValue.delete();
    }
    if (event.flyerUrl == null) {
      payload['flyerUrl'] = FieldValue.delete();
    }
    // Meme raison que les deux champs ci-dessus, et le meme oubli : `toMap`
    // ecrit ses champs optionnels sous condition (`if (tags != null)`), donc
    // une valeur effacee devient une cle *absente* de la charge utile et
    // `update()` laisse l'ancienne en place. Vider les tags ou la capacite
    // depuis le formulaire ne partait jamais : l'ecran les effacait -- l'etat
    // local est remplace apres succes -- et ils revenaient au rechargement
    // suivant, sans qu'aucune erreur ne soit levee nulle part.
    if (event.tags == null) {
      payload['tags'] = FieldValue.delete();
    }
    if (event.capaciteMax == null) {
      payload['capaciteMax'] = FieldValue.delete();
    }
    for (final field in _serverOwnedEventFields) {
      payload.remove(field);
    }
    return _eventsCollection.doc(event.id).update(payload);
  }

  /// Televerse l'affiche d'un evenement et renvoie son URL.
  ///
  /// Appelable seulement une fois le document cree : `isOwnedEventDoc` le lit
  /// pour verifier qui televerse, et un document absent fait echouer la regle.
  /// C'est aussi ce qui donne au fichier un nom stable -- l'identifiant de
  /// l'evenement -- donc remplacer une affiche ecrase l'ancienne au lieu
  /// d'accumuler des orphelines.
  Future<String> uploadFlyer({
    required String eventId,
    required String filePath,
  }) async {
    final ref = _storage.ref('eventFlyers/$eventId');
    await ref.putFile(
      File(filePath),
      SettableMetadata(contentType: 'image/jpeg'),
    );
    return ref.getDownloadURL();
  }

  /// Ecrit l'URL de l'affiche, et rien d'autre.
  Future<void> setFlyerUrl({
    required String eventId,
    required String? flyerUrl,
  }) {
    return _eventsCollection.doc(eventId).update({
      'flyerUrl': flyerUrl ?? FieldValue.delete(),
      'lastUpdated': FieldValue.serverTimestamp(),
    });
  }

  /// Supprime l'affiche du stockage.
  ///
  /// Un fichier absent est le cas courant -- la plupart des evenements n'ont
  /// pas d'affiche -- et ce n'est pas une erreur. Toute autre erreur est
  /// relancee plutot qu'avalee : [deleteEvent] s'arrete alors avant
  /// d'effacer le document, pour ne jamais perdre la seule reference a un
  /// fichier qui, lui, est toujours dans le stockage. `EventController`
  /// rattrape deja cette exception et la restitue a l'ecran sous forme
  /// d'echec, l'organisateur peut donc reessayer.
  Future<void> deleteFlyer(String eventId) async {
    try {
      await _storage.ref('eventFlyers/$eventId').delete();
    } on FirebaseException catch (error) {
      if (error.code == 'object-not-found') return;
      rethrow;
    }
  }

  /// Supprime l'affiche de l'evenement, puis l'evenement lui-meme.
  ///
  /// Dans cet ordre : la regle de stockage lit le document pour autoriser la
  /// suppression du fichier, donc l'inverse marcherait par accident tant que
  /// le document existe encore, et pas apres. L'affiche est donc retiree
  /// avant, et le document ensuite -- et seulement si elle a reussi.
  Future<void> deleteEvent(String eventId) async {
    await deleteFlyer(eventId);
    await _eventsCollection.doc(eventId).delete();
  }

  Future<Event?> fetchEventById(String eventId) async {
    final doc = await _eventsCollection.doc(eventId).get();
    if (!doc.exists) {
      return null;
    }

    final event = Event.fromDoc(doc);
    final scoped = await OpportunityParticipation.read('events', [doc]);
    event.participationUnavailable = event.privateParticipantCount != null && !scoped.containsKey(doc.id);
    event.participants.addAll(scoped[doc.id] ?? []);
    return event;
  }

  Future<void> selectParticipant({
    required String eventId,
    required String organizerUid,
    required AppUser player,
    required bool selected,
  }) {
    final ref = _eventsCollection.doc(eventId);
    return OpportunityParticipation.update(
      ref,
      action: selected ? 'select' : 'unselect',
      writePrivate: (kind, id, action) =>
          OpportunityParticipation.selectPlayer(kind, id, action, player.uid),
      writeLegacy: (tx, snapshot) {
        final data = snapshot.data();
        if (data == null) throw StateError('Event unavailable');
        final event = Event.fromDoc(snapshot);
        if (event.organisateur.uid != organizerUid || event.estPublic ||
            !event.isOpenForRegistration || player.uid.isEmpty ||
            player.uid == organizerUid) {
          throw StateError('Selection unavailable');
        }
        final rows = Event.participantRows(data);
        final present = rows.any((row) => row['uid'] == player.uid);
        if (present == selected) return;
        if (selected) {
          if (player.role != 'joueur' || player.isMinorProfile || event.isExpired ||
              (event.capaciteMax != null && rows.length >= event.capaciteMax!)) {
            throw StateError('Registration unavailable');
          }
          rows.add({'uid': player.uid, 'nom': player.nom, 'role': 'joueur',
            'photoProfil': player.photoProfil});
        } else {
          rows.removeWhere((row) => row['uid'] == player.uid);
        }
        tx.update(ref, {'participants': rows, 'lastUpdated': FieldValue.serverTimestamp()});
      },
    );
  }

  Future<void> updateEventStatus({
    required String eventId,
    required String status,
  }) {
    final normalizedStatus = Event.normalizeStatus(status);
    return _eventsCollection.doc(eventId).update(<String, dynamic>{
      'statut': normalizedStatus,
      'lastUpdated': FieldValue.serverTimestamp(),
      if (normalizedStatus == 'archive')
        'archivedAt': FieldValue.serverTimestamp()
      else
        'archivedAt': FieldValue.delete(),
    });
  }

  Future<void> registerParticipant({
    required String eventId,
    required AppUser participant,
  }) async {
    final docRef = _eventsCollection.doc(eventId);
    return OpportunityParticipation.update(
      docRef,
      action: 'join',
      writeLegacy: (txn, snap) {
        if (!snap.exists) {
          throw EventRepositoryException(
            code: 'not-found',
            message: 'eventNotFoundMessage'.tr,
          );
        }

        final event = Event.fromDoc(snap);
        final status = Event.normalizeStatus(event.statut);
        if (status == 'ferme' || status == 'archive') {
          throw EventRepositoryException(
            code: 'event_closed',
            message: 'eventNotOpenMessage'.tr,
          );
        }

        // L'organisateur choisit lui-meme les participants : le formulaire le
        // promet (eventFormOpenRegistrationSubtitle), et jusqu'ici seul
        // l'ecran suivait cette promesse -- ni cette transaction ni la regle
        // Firestore ne lisaient estPublic, si bien qu'un joueur pouvait
        // s'auto-inscrire en appelant directement le repository.
        if (!event.estPublic) {
          throw EventRepositoryException(
            code: 'selection_only',
            message: 'eventSelectionOnlyMessage'.tr,
          );
        }

        final alreadyRegistered = event.participants.any(
          (p) => p.uid == participant.uid,
        );
        if (alreadyRegistered) {
          throw EventRepositoryException(
            code: 'already_registered',
            message: 'eventAlreadyRegisteredMessage'.tr,
          );
        }

        if (event.capaciteMax != null &&
            event.participants.length >= event.capaciteMax!) {
          throw EventRepositoryException(
            code: 'capacity_reached',
            message: 'eventCapacityFullMessage'.tr,
          );
        }

        // The stored maps are carried over verbatim, never re-serialised
        // through AppUser. Two reasons, and the second is the one that bites:
        //
        // - a round trip through the model rewrites every *other* participant's
        //   embedded copy on each registration, so one person joining can
        //   silently change what is recorded about everybody already in;
        // - the Firestore rule now requires the new list to contain the old one
        //   unchanged (`hasAll`), which is what stops a participant from
        //   removing rivals. A lossy round trip — a legacy entry missing a field
        //   the model defaults, a null the model drops — produces maps that no
        //   longer compare equal, and the rule would reject a perfectly
        //   legitimate registration.
        //
        // This mirrors what OfferRepository already does with `candidats`.
        final participants = <Map<String, dynamic>>[
          ...Event.participantRows(snap.data()!),
          participant.toEmbeddedMap(),
        ];

        txn.update(docRef, {
          'participants': participants,
          'lastUpdated': FieldValue.serverTimestamp(),
        });
      },
    );
  }

  Future<void> unregisterParticipant({
    required String eventId,
    required AppUser participant,
  }) async {
    final docRef = _eventsCollection.doc(eventId);
    return OpportunityParticipation.update(
      docRef,
      action: 'leave',
      writeLegacy: (txn, snap) {
        if (!snap.exists) {
          throw EventRepositoryException(
            code: 'not-found',
            message: 'eventNotFoundMessage'.tr,
          );
        }

        final event = Event.fromDoc(snap);
        final status = Event.normalizeStatus(event.statut);
        if (status == 'ferme' || status == 'archive') {
          throw EventRepositoryException(
            code: 'event_closed',
            message: 'eventNoLongerOpenMessage'.tr,
          );
        }

        final isRegistered = event.participants.any(
          (p) => p.uid == participant.uid,
        );
        if (!isRegistered) {
          throw EventRepositoryException(
            code: 'not_registered',
            message: 'eventNotRegisteredMessage'.tr,
          );
        }

        // Verbatim again, for the reasons on registerParticipant: the withdrawal
        // rule requires the old list to contain the new one unchanged, so the
        // entries that stay must be exactly the bytes that were stored.
        final participants = Event.participantRows(snap.data()!)
            .where((entry) => entry['uid']?.toString() != participant.uid)
            .toList(growable: false);

        txn.update(docRef, {
          'participants': participants,
          'lastUpdated': FieldValue.serverTimestamp(),
        });
      },
    );
  }


  /// Construit la requete du fil.
  ///
  /// Un seul index composite couvre le filtre par poste :
  /// `positionCodes CONTAINS` + `createdAt DESC`, le miroir exact de celui des
  /// offres. Le combiner avec `status` ou `endingAfter` produirait d'autres
  /// formes, chacune demandant son propre index -- et une forme sans index ne
  /// leve pas : Firestore repond `failed-precondition`, le depot l'attrape
  /// comme n'importe quel echec, et l'ecran parait simplement vide. C'est
  /// pourquoi l'appelant ne combine pas : le statut, la visibilite et
  /// l'echeance se filtrent sur la page deja chargee.
  Query<Map<String, dynamic>> _buildQuery(EventQueryFilter filter) {
    Query<Map<String, dynamic>> query = _eventsCollection;

    if (filter.positions.isNotEmpty) {
      query = query.where(
        'positionCodes',
        arrayContainsAny: filter.positionCodesForQuery,
      );
    }

    final rawStatus = filter.status?.trim();
    if (rawStatus != null && rawStatus.isNotEmpty) {
      query = query.where(
        'statut',
        isEqualTo: Event.normalizeStatus(rawStatus),
      );
    }

    if (filter.endingAfter != null) {
      query = query.where(
        'dateFin',
        isGreaterThanOrEqualTo: Timestamp.fromDate(filter.endingAfter!),
      );
      query = query.orderBy('dateFin').orderBy('createdAt', descending: true);
    } else {
      query = query.orderBy('createdAt', descending: true);
    }

    return query;
  }

  static Future<List<Event>> _eventsFromDocs(
    Iterable<QueryDocumentSnapshot<Map<String, dynamic>>> docs,
  ) async {
    final scoped = await OpportunityParticipation.read('events', docs);
    final fetched = <Event>[];

    for (final doc in docs) {
      try {
        final event = Event.fromDoc(doc);
        event.participationUnavailable = event.privateParticipantCount != null && !scoped.containsKey(doc.id);
        event.participants.addAll(scoped[doc.id] ?? []);
        fetched.add(event);
      } catch (error, stackTrace) {
        // Meme defaut que pour une offre, et meme correction : l'evenement
        // disparait de l'onglet sans que rien ne le dise. L'organisateur voit
        // sa detection absente, les joueurs ne la voient jamais, et
        // `AppLogger.debug` s'arrete a `developer.log` -- donc a un debogueur
        // que personne n'a attache sur un vrai telephone.
        //
        // `warning` plutot que `error` parce que l'instantane se redelivre a
        // chaque changement : l'echantillonnage donne le taux sans
        // noyer la collection si un document reste durablement casse.
        AppLogger.warning(
          'event dropped from the list; its document did not parse',
          source: 'events/parse',
          error: error,
          stackTrace: stackTrace,
          metadata: <String, dynamic>{'eventId': doc.id},
        );
      }
    }

    return fetched;
  }
}
