import 'package:adfoot/models/event.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/events/event_repository.dart';
import 'package:adfoot/services/opportunity_participation.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

AppUser _user(String uid, String role) {
  return AppUser(
    uid: uid,
    nom: 'User $uid',
    email: '$uid@example.com',
    role: role,
    photoProfil: '',
    estActif: true,
    emailVerified: true,
    followers: 0,
    followings: 0,
    dateInscription: DateTime(2026, 1, 1),
    dernierLogin: DateTime(2026, 1, 1),
    followersList: const [],
    followingsList: const [],
  );
}

Event _event({
  String id = 'event-1',
  String status = 'ouvert',
  AppUser? organizer,
  List<AppUser> participants = const [],
  int? capacity,
  List<String>? tags,
  List<FootballPosition> positions = const <FootballPosition>[],
  DateTime? createdAt,
}) {
  return Event(
    id: id,
    titre: 'Camp detection',
    description: 'Tests techniques et evaluation joueurs.',
    dateDebut: DateTime(2026, 7, 1),
    dateFin: DateTime(2026, 7, 2),
    organisateur: organizer ?? _user('club-1', 'club'),
    participants: participants,
    statut: status,
    lieu: 'Abidjan',
    estPublic: true,
    createdAt: createdAt ?? DateTime(2026, 6, 1),
    positionCodes: positions,
    capaciteMax: capacity,
    tags: tags,
  );
}

void main() {
  group('EventRepository', () {
    test('selection preserves existing rows, enforces capacity and removes only the chosen player', () async {
      final db = FakeFirebaseFirestore();
      final repository = EventRepository(firestore: db);
      await repository.createEvent(_event(capacity: 2));
      final ref = db.doc('events/event-1');
      final old = {'uid': 'other', 'custom': true};
      await ref.update({
        'estPublic': false, 'dateFin': DateTime.now().add(const Duration(days: 2)),
        'participants': [old],
      });
      Future<void> select(AppUser player, {bool add = true, String owner = 'club-1'}) =>
          repository.selectParticipant(eventId: ref.id, organizerUid: owner,
            player: player, selected: add);
      final player = _user('selected', 'joueur');
      await expectLater(select(player, owner: 'another'), throwsStateError);
      await expectLater(select(_user('minor', 'joueur')..isMinorProfile = true), throwsStateError);
      await select(player);
      await select(player);
      final rows = (await ref.get()).get('participants') as List;
      expect(rows, hasLength(2));
      expect(rows.first, old);
      expect(rows.last, {'uid':'selected','role':'joueur','nom':player.nom,'photoProfil':''});
      await expectLater(select(_user('extra', 'joueur')), throwsStateError);
      await select(player, add: false);
      expect((await ref.get()).get('participants'), [old]);
      await ref.update({'estPublic': true});
      await expectLater(select(player), throwsStateError);
    });

    test('first registration preserves the original rows from inscrits', () async {
      final firestore = FakeFirebaseFirestore();
      final repository = EventRepository(firestore: firestore);
      await repository.createEvent(_event());
      final ref = firestore.doc('events/event-1');
      final original = {'uid': 'older', 'historicalField': 'preserved'};
      await ref.update({'participants': FieldValue.delete(), 'inscrits': [original]});
      final player = _user('current', 'joueur');
      await repository.registerParticipant(eventId: ref.id, participant: player);
      expect((await ref.get()).data()!['participants'], [original, player.toEmbeddedMap()]);
      await repository.unregisterParticipant(eventId: ref.id, participant: player);
      expect((await ref.get()).data()!['participants'], [original]);
    });

    test('a migrated empty event ignores historical names in detail and feed', () async {
      final firestore = FakeFirebaseFirestore();
      final repository = EventRepository(firestore: firestore);
      await repository.createEvent(_event());
      await firestore.doc('events/event-1').update({
        'privateParticipation': true,
        'participantCount': 0,
        'participants': [_user('withdrawn', 'joueur').toEmbeddedMap()],
      });

      final detail = await repository.fetchEventById('event-1');
      final page = await repository.fetchEventsPage();
      expect(detail!.participants, isEmpty);
      expect(page.events.single.participants, isEmpty);
    });

    test('a conversion between display and action routes the write once', () async {
      final firestore = FakeFirebaseFirestore();
      final ref = firestore.collection('events').doc('event-1');
      await ref.set({'participants': []});
      final displayed = await ref.get();
      await ref.update({'privateParticipation': true, 'participants': FieldValue.delete()});
      final calls = <List<String>>[];

      await OpportunityParticipation.update(
        ref,
        action: 'join',
        knownPrivate: displayed.data()?['privateParticipation'] == true,
        writeLegacy: (_, snapshot) => fail('unexpected legacy write for ${snapshot.id}'),
        writePrivate: (kind, id, action) async => calls.add([kind, id, action]),
      );

      expect(calls, [['events', 'event-1', 'join']]);
      expect((await ref.get()).data()!.containsKey('participants'), isFalse);
    });

    test(
      'registerParticipant updates only participants and lastUpdated data',
      () async {
        final firestore = FakeFirebaseFirestore();
        final repository = EventRepository(firestore: firestore);
        final player = _user('player-1', 'joueur');

        await repository.createEvent(_event(capacity: 2));
        await repository.registerParticipant(
          eventId: 'event-1',
          participant: player,
        );

        final data = (await firestore.collection('events').doc('event-1').get())
            .data()!;
        final participants = List<Map<String, dynamic>>.from(
          (data['participants'] as List).map(
            (entry) => Map<String, dynamic>.from(entry as Map),
          ),
        );

        expect(participants.map((entry) => entry['uid']), ['player-1']);
        expect(data['statut'], 'ouvert');
        expect(data['lastUpdated'], isA<Timestamp>());
      },
    );

    test('registerParticipant rejects duplicates and full events', () async {
      final firestore = FakeFirebaseFirestore();
      final repository = EventRepository(firestore: firestore);
      final player = _user('player-1', 'joueur');

      await repository.createEvent(_event(capacity: 1));
      await repository.registerParticipant(
        eventId: 'event-1',
        participant: player,
      );

      expect(
        () => repository.registerParticipant(
          eventId: 'event-1',
          participant: player,
        ),
        throwsA(
          isA<EventRepositoryException>().having(
            (error) => error.code,
            'code',
            'already_registered',
          ),
        ),
      );

      expect(
        () => repository.registerParticipant(
          eventId: 'event-1',
          participant: _user('player-2', 'joueur'),
        ),
        throwsA(
          isA<EventRepositoryException>().having(
            (error) => error.code,
            'code',
            'capacity_reached',
          ),
        ),
      );
    });

    test(
      'watchEvents tolerates a mistyped optional field instead of dropping '
      'the document',
      () async {
        // Event.fromMap now falls back to safe defaults for mistyped
        // optional fields (see AppUser._fromMap hardening) instead of
        // throwing, so a document like this is no longer silently excluded
        // from the feed -- it used to vanish with no trace, which is worse
        // than showing it with a defaulted field.
        final firestore = FakeFirebaseFirestore();
        final repository = EventRepository(firestore: firestore);

        await repository.createEvent(_event(id: 'valid'));
        await firestore.collection('events').doc('quirky').set({
          'id': 'quirky',
          'titre': 'Event with an invalid public flag',
          'description': 'Payload with an invalid public flag.',
          'dateDebut': Timestamp.fromDate(DateTime(2026, 7, 1)),
          'dateFin': Timestamp.fromDate(DateTime(2026, 7, 2)),
          'createdAt': Timestamp.fromDate(DateTime(2026, 6, 2)),
          'organisateur': _user('club-2', 'club').toEmbeddedMap(),
          'participants': const <Map<String, dynamic>>[],
          'statut': 'ouvert',
          'lieu': 'Dakar',
          'estPublic': 'yes',
        });

        final batch = await repository.watchEvents(limit: 10).first;

        expect(
          batch.events.map((event) => event.id).toSet(),
          {'valid', 'quirky'},
        );
        expect(
          batch.events.firstWhere((event) => event.id == 'quirky').estPublic,
          isTrue,
        );
        expect(batch.fetchedCount, 2);
        expect(batch.cursor, isNotNull);
      },
    );

    // La regle `canMutateEventViews` epingle exactement trois champs et un
    // delta de un. Ces trois cas sont ce qu'elle accepte, du cote client.
    group('incrementViews', () {
      test('counts a reader once, and touches only what the rule allows',
          () async {
        final firestore = FakeFirebaseFirestore();
        final repository = EventRepository(firestore: firestore);
        final player = _user('player-1', 'joueur');

        await repository.createEvent(_event());
        await repository.incrementViews(event: _event(), viewer: player);
        await repository.incrementViews(event: _event(), viewer: player);

        final data = (await firestore.collection('events').doc('event-1').get())
            .data()!;

        expect(data['views'], 1, reason: 'le second passage ne recompte pas');
        expect(data['viewedBy'], ['player-1']);
        expect(data['lastUpdated'], isA<Timestamp>());
        expect(data['statut'], 'ouvert');
        expect(data['titre'], 'Camp detection');
      });

      test('never counts the organiser in their own event', () async {
        final firestore = FakeFirebaseFirestore();
        final repository = EventRepository(firestore: firestore);
        final organizer = _user('club-1', 'club');

        await repository.createEvent(_event(organizer: organizer));
        await repository.incrementViews(event: _event(), viewer: organizer);

        final data = (await firestore.collection('events').doc('event-1').get())
            .data()!;

        expect(data['views'], isNull);
        expect(data['viewedBy'], isNull);
      });

      test('two readers count twice', () async {
        final firestore = FakeFirebaseFirestore();
        final repository = EventRepository(firestore: firestore);

        await repository.createEvent(_event());
        await repository.incrementViews(
          event: _event(),
          viewer: _user('player-1', 'joueur'),
        );
        await repository.incrementViews(
          event: _event(),
          viewer: _user('player-2', 'joueur'),
        );

        final data = (await firestore.collection('events').doc('event-1').get())
            .data()!;

        expect(data['views'], 2);
        expect(data['viewedBy'], ['player-1', 'player-2']);
      });
    });

    // Le pendant exact du test des offres. Deux chemins mènent ici : le
    // formulaire d'edition, qui tient son `Event` depuis l'ouverture, et le
    // menu de statut de la liste, qui en reconstruit un complet a chaque appui.
    test(
      'updateEvent keeps registrations written while the form was open',
      () async {
        final firestore = FakeFirebaseFirestore();
        final repository = EventRepository(firestore: firestore);
        final player = _user('player-1', 'joueur');
        final viewer = _user('player-2', 'joueur');

        await repository.createEvent(_event(capacity: 30));

        // L'ecran d'edition s'ouvre ici, sur un evenement sans inscrit.
        final staleEvent = _event(capacity: 30);

        await repository.registerParticipant(
          eventId: 'event-1',
          participant: player,
        );
        await repository.incrementViews(event: _event(), viewer: viewer);

        await repository.updateEvent(staleEvent);

        final data = (await firestore.collection('events').doc('event-1').get())
            .data()!;
        final participants = (data['participants'] as List)
            .map((entry) => Map<String, dynamic>.from(entry as Map)['uid'])
            .toList();

        expect(participants, ['player-1']);
        expect(data['views'], 1);
        expect(data['viewedBy'], ['player-2']);
      },
    );

    group('updateEvent clears what the form emptied', () {
      // `toMap` n'ecrit ses champs optionnels que s'ils sont non nuls, donc un
      // champ vide sortait de la charge utile et `update()` gardait l'ancienne
      // valeur. L'organisateur voyait les tags disparaitre de l'ecran -- l'etat
      // local est remplace apres succes -- et les retrouvait au rechargement.
      test('emptied tags and capacity reach Firestore', () async {
        final firestore = FakeFirebaseFirestore();
        final repository = EventRepository(firestore: firestore);

        await repository.createEvent(
          _event(capacity: 30, tags: const ['u19', 'detection']),
        );
        await repository.updateEvent(_event());

        final data = (await firestore.collection('events').doc('event-1').get())
            .data()!;

        expect(data.containsKey('tags'), isFalse);
        expect(data.containsKey('capaciteMax'), isFalse);
      });

      test('tags and capacity still round-trip when they are set', () async {
        final firestore = FakeFirebaseFirestore();
        final repository = EventRepository(firestore: firestore);

        await repository.createEvent(_event());
        await repository.updateEvent(
          _event(capacity: 24, tags: const ['u17']),
        );

        final data = (await firestore.collection('events').doc('event-1').get())
            .data()!;

        expect(data['tags'], ['u17']);
        expect(data['capaciteMax'], 24);
      });
    });

    // Le poste part au serveur, seul. C'est la contrainte de Firestore -- un
    // seul champ tableau par index composite -- et non un choix de produit.
    group('le fil filtre par poste au serveur', () {
      test('ne rend que les evenements qui visent un poste demande', () async {
        final firestore = FakeFirebaseFirestore();
        final repository = EventRepository(firestore: firestore);

        await repository.createEvent(_event(
          id: 'lateraux',
          positions: const [FootballPosition.leftBack],
          createdAt: DateTime(2026, 6, 3),
        ));
        await repository.createEvent(_event(
          id: 'attaquants',
          positions: const [FootballPosition.striker],
          createdAt: DateTime(2026, 6, 2),
        ));
        await repository.createEvent(_event(
          id: 'sans-poste',
          createdAt: DateTime(2026, 6, 1),
        ));

        final batch = await repository
            .watchEvents(
              filter: const EventQueryFilter(
                positions: [FootballPosition.leftBack],
              ),
            )
            .first;

        expect(batch.events.map((event) => event.id), ['lateraux']);
      });

      test('un fil sans filtre rend tout, y compris les anciens', () async {
        final firestore = FakeFirebaseFirestore();
        final repository = EventRepository(firestore: firestore);

        await repository.createEvent(_event(
          id: 'code',
          positions: const [FootballPosition.leftBack],
          createdAt: DateTime(2026, 6, 2),
        ));
        await repository.createEvent(_event(
          id: 'ancien',
          createdAt: DateTime(2026, 6, 1),
        ));

        final batch = await repository.watchEvents().first;

        expect(batch.events.map((event) => event.id).toSet(), {
          'code',
          'ancien',
        });
      });

      test('la cle de cache ignore l ordre de selection', () {
        const lbCb = EventQueryFilter(
          positions: [FootballPosition.leftBack, FootballPosition.centreBack],
        );
        const cbLb = EventQueryFilter(
          positions: [FootballPosition.centreBack, FootballPosition.leftBack],
        );
        const none = EventQueryFilter();

        expect(lbCb.cacheKey, cbLb.cacheKey);
        expect(lbCb.cacheKey, isNot(none.cacheKey));
      });

      test('les codes envoyes sont plafonnes par array-contains-any', () {
        final filter = EventQueryFilter(
          positions: List<FootballPosition>.from(FootballPosition.values)
            ..addAll(FootballPosition.values),
        );

        expect(
          filter.positionCodesForQuery,
          hasLength(FootballPosition.maxPerQuery),
        );
      });
    });
  });
}
