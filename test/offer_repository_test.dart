import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/offre.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/services/offers/offer_repository.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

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

Offre _offer({
  String id = 'offer-1',
  String status = 'ouverte',
  AppUser? recruiter,
  List<AppUser> candidates = const [],
  DateTime? endDate,
  String? attachmentUrl,
  List<FootballPosition> positions = const <FootballPosition>[],
  DateTime? createdAt,
}) {
  return Offre(
    id: id,
    titre: 'Recherche milieu',
    description: 'Profil technique et disponible.',
    dateDebut: DateTime(2026, 1, 1),
    dateFin: endDate ?? DateTime(2026, 12, 31),
    recruteur: recruiter ?? _user('club-1', 'club'),
    candidats: candidates,
    statut: status,
    dateCreation: createdAt ?? DateTime(2026, 1, 1),
    pieceJointeUrl: attachmentUrl,
    positionCodes: positions,
  );
}

void main() {
  group('OfferRepository', () {
    test('first application preserves the original rows from applications', () async {
      final firestore = FakeFirebaseFirestore();
      final repository = OfferRepository(firestore: firestore);
      final offer = _offer();
      await repository.publishOffer(offer);
      final ref = firestore.doc('offres/offer-1');
      final original = {'uid': 'older', 'historicalField': 'preserved'};
      await ref.update({'candidats': FieldValue.delete(), 'applications': [original]});
      final player = _user('current', 'joueur');
      await repository.applyToOffer(player: player, offer: offer);
      expect((await ref.get()).data()!['candidats'], [original, player.toEmbeddedMap()]);
      await repository.withdrawFromOffer(player: player, offer: offer);
      expect((await ref.get()).data()!['candidats'], [original]);
    });

    test('publishOffer normalizes status and omits empty attachment', () async {
      final firestore = FakeFirebaseFirestore();
      final repository = OfferRepository(firestore: firestore);

      await repository.publishOffer(_offer(status: 'ferm\u00e9e'));

      final data =
          (await firestore.collection('offres').doc('offer-1').get()).data()!;
      expect(data['statut'], 'fermee');
      expect(data.containsKey('pieceJointeUrl'), isFalse);
    });

    // Le filtre par poste est le seul servi par la requete. Ce qui suit le
    // verifie contre un Firestore, pas contre la source : un `where` ecrit
    // sur le mauvais champ, ou un filtre applique quand la liste est vide,
    // ne se voit pas dans une assertion de chaine.
    group('le filtre par poste', () {
      Future<OfferRepository> seed(FakeFirebaseFirestore firestore) async {
        final repository = OfferRepository(firestore: firestore);
        await repository.publishOffer(
          _offer(
            id: 'lb',
            positions: const [FootballPosition.leftBack],
            createdAt: DateTime(2026, 3, 1),
          ),
        );
        await repository.publishOffer(
          _offer(
            id: 'cb',
            positions: const [FootballPosition.centreBack],
            createdAt: DateTime(2026, 2, 1),
          ),
        );
        await repository.publishOffer(
          _offer(id: 'sans-poste', createdAt: DateTime(2026, 1, 15)),
        );
        return repository;
      }

      test('ne rapporte que les offres portant un des postes demandes',
          () async {
        final firestore = FakeFirebaseFirestore();
        final repository = await seed(firestore);

        final page = await repository.fetchOffersPage(
          filter: const OfferQueryFilter(
            positions: [FootballPosition.leftBack],
          ),
        );

        expect(page.offers.map((offer) => offer.id), ['lb']);
      });

      test('accepte plusieurs postes, comme « un CB ou un LB »', () async {
        final firestore = FakeFirebaseFirestore();
        final repository = await seed(firestore);

        final page = await repository.fetchOffersPage(
          filter: const OfferQueryFilter(
            positions: [FootballPosition.centreBack, FootballPosition.leftBack],
          ),
        );

        // Toujours du plus recent au plus ancien : le filtre change ce qui
        // remonte, pas l'ordre.
        expect(page.offers.map((offer) => offer.id), ['lb', 'cb']);
      });

      // Une offre d'avant la migration du vocabulaire n'a pas de
      // `positionCodes`. Elle doit rester visible sans filtre -- sans quoi
      // ajouter le filtre ferait disparaitre du fil les offres existantes.
      test('sans poste demande, rien n’est ecarte', () async {
        final firestore = FakeFirebaseFirestore();
        final repository = await seed(firestore);

        final page = await repository.fetchOffersPage();

        expect(page.offers.map((offer) => offer.id), [
          'lb',
          'cb',
          'sans-poste',
        ]);
      });

      test('la cle de cache distingue les postes, sans dependre de l’ordre',
          () {
        const lbCb = OfferQueryFilter(
          positions: [FootballPosition.leftBack, FootballPosition.centreBack],
        );
        const cbLb = OfferQueryFilter(
          positions: [FootballPosition.centreBack, FootballPosition.leftBack],
        );
        const none = OfferQueryFilter();

        // Sinon le controleur relancerait le flux pour une selection
        // identique, et rien ne le dirait.
        expect(lbCb.cacheKey, cbLb.cacheKey);
        expect(lbCb.cacheKey, isNot(none.cacheKey));
      });

      // `array-contains-any` refuse plus de dix valeurs : au-dela, la requete
      // echoue et l'ecran parait simplement vide.
      test('la requete ne demande jamais plus de dix postes', () {
        final filter = OfferQueryFilter(
          positions: List<FootballPosition>.filled(
            12,
            FootballPosition.leftBack,
          ),
        );

        expect(
          filter.positionCodesForQuery.length,
          FootballPosition.maxPerQuery,
        );
      });
    });

    test('updateOffer removes attachment when cleared', () async {
      final firestore = FakeFirebaseFirestore();
      final repository = OfferRepository(firestore: firestore);

      await repository.publishOffer(
        _offer(attachmentUrl: 'https://example.com/cv.pdf'),
      );
      await repository.updateOffer(_offer());

      final data =
          (await firestore.collection('offres').doc('offer-1').get()).data()!;
      expect(data.containsKey('pieceJointeUrl'), isFalse);
    });

    // Le formulaire lit son offre une seule fois, dans `initState`, et la garde
    // figee jusqu'a l'enregistrement. Tout ce qui arrive pendant qu'il est
    // ouvert doit survivre a la sauvegarde : la candidature est deja promise a
    // son auteur, et le compteur de vues est garde honnete par `viewedBy`, que
    // vider suffirait a faire recompter les memes lecteurs.
    test(
      'updateOffer keeps candidates and views written while the form was open',
      () async {
        final firestore = FakeFirebaseFirestore();
        final repository = OfferRepository(firestore: firestore);
        final player = _user('player-1', 'joueur');
        final viewer = _user('player-2', 'joueur');

        await repository.publishOffer(_offer());

        // L'ecran d'edition s'ouvre ici : il tient une offre sans candidat et
        // sans vue.
        final staleOffer = _offer();

        await repository.applyToOffer(player: player, offer: _offer());
        await repository.incrementViews(offer: _offer(), viewer: viewer);

        await repository.updateOffer(staleOffer);

        final data =
            (await firestore.collection('offres').doc('offer-1').get()).data()!;
        final candidates = (data['candidats'] as List)
            .map((entry) => Map<String, dynamic>.from(entry as Map)['uid'])
            .toList();

        expect(candidates, ['player-1']);
        expect(data['vues'], 1);
        expect(data['viewedBy'], ['player-2']);
      },
    );

    test('applyToOffer adds one candidate and rejects duplicates', () async {
      final firestore = FakeFirebaseFirestore();
      final repository = OfferRepository(firestore: firestore);
      final player = _user('player-1', 'joueur');

      await repository.publishOffer(_offer());
      await repository.applyToOffer(player: player, offer: _offer());

      final data =
          (await firestore.collection('offres').doc('offer-1').get()).data()!;
      final candidates = List<Map<String, dynamic>>.from(
        (data['candidats'] as List).map(
          (entry) => Map<String, dynamic>.from(entry as Map),
        ),
      );
      expect(candidates.map((entry) => entry['uid']), ['player-1']);

      expect(
        () => repository.applyToOffer(player: player, offer: _offer()),
        throwsA(
          isA<OfferRepositoryException>()
              .having((error) => error.code, 'code', 'already_applied'),
        ),
      );
    });

    test('withdrawFromOffer removes an existing candidate', () async {
      final firestore = FakeFirebaseFirestore();
      final repository = OfferRepository(firestore: firestore);
      final player = _user('player-1', 'joueur');

      await repository.publishOffer(_offer(candidates: [player]));
      await repository.withdrawFromOffer(player: player, offer: _offer());

      final data =
          (await firestore.collection('offres').doc('offer-1').get()).data()!;
      expect(data['candidats'], isEmpty);
    });

    test(
      'withdrawFromOffer on a closed offer uses withdraw-specific copy, '
      'not the apply-flow message',
      () async {
        final firestore = FakeFirebaseFirestore();
        final repository = OfferRepository(firestore: firestore);
        final player = _user('player-1', 'joueur');

        await repository.publishOffer(
          _offer(status: 'fermee', candidates: [player]),
        );

        await expectLater(
          repository.withdrawFromOffer(
            player: player,
            offer: _offer(status: 'fermee'),
          ),
          throwsA(
            isA<OfferRepositoryException>()
                .having((error) => error.code, 'code', 'offer_closed')
                .having(
                  (error) => error.message,
                  'message',
                  'offreClosedWithdrawMessage'.tr,
                ),
          ),
        );
      },
    );

    test('incrementViews skips recruiter and deduplicates viewers', () async {
      final firestore = FakeFirebaseFirestore();
      final repository = OfferRepository(firestore: firestore);
      final recruiter = _user('club-1', 'club');
      final viewer = _user('player-1', 'joueur');

      await repository.publishOffer(_offer(recruiter: recruiter));
      await repository.incrementViews(
          offer: _offer(recruiter: recruiter), viewer: recruiter);
      await repository.incrementViews(
          offer: _offer(recruiter: recruiter), viewer: viewer);
      await repository.incrementViews(
          offer: _offer(recruiter: recruiter), viewer: viewer);

      final data =
          (await firestore.collection('offres').doc('offer-1').get()).data()!;
      expect(data['vues'], 1);
      expect(data['viewedBy'], ['player-1']);
    });

    test('watchOffers emits sorted normalized offers', () async {
      final firestore = FakeFirebaseFirestore();
      final repository = OfferRepository(firestore: firestore);

      await firestore.collection('offres').doc('older').set({
        ..._offer(id: 'older', status: 'archiv\u00e9e').toMap(),
        'dateCreation': Timestamp.fromDate(DateTime(2026, 1, 1)),
      });
      await firestore.collection('offres').doc('newer').set({
        ..._offer(id: 'newer', status: 'ouverte').toMap(),
        'dateCreation': Timestamp.fromDate(DateTime(2026, 2, 1)),
      });

      final offers = (await repository.watchOffers().first).offers;

      expect(offers.map((offer) => offer.id), ['newer', 'older']);
      expect(offers.last.statut, 'archivee');
    });

    test('watchOffers and fetchOffersPage use bounded ordered queries',
        () async {
      final firestore = FakeFirebaseFirestore();
      final repository = OfferRepository(firestore: firestore);

      for (var index = 0; index < 3; index += 1) {
        final createdAt = DateTime(2026, 1, index + 1);
        await firestore.collection('offres').doc('offer-$index').set({
          ..._offer(id: 'offer-$index').toMap(),
          'dateCreation': Timestamp.fromDate(createdAt),
        });
      }

      final firstBatch = await repository.watchOffers(limit: 2).first;
      expect(
          firstBatch.offers.map((offer) => offer.id), ['offer-2', 'offer-1']);
      expect(firstBatch.fetchedCount, 2);
      expect(firstBatch.cursor, isNotNull);

      final fullPage = await repository.fetchOffersPage(limit: 20);
      expect(fullPage.offers.map((offer) => offer.id),
          ['offer-2', 'offer-1', 'offer-0']);
      expect(fullPage.fetchedCount, 3);
    });

    // adfoot-production, 2 au 3 novembre 2026 : 184 ecritures refusees en
    // boucle, une par instantane, parce que n'importe quel spectateur d'une
    // offre expiree tentait de la fermer. firestore.rules ne l'autorise qu'au
    // recruteur proprietaire ; ce qui suit verifie le comportement, pas
    // seulement l'absence d'exception.
    group('fermeture automatique des offres expirees', () {
      test('le proprietaire ferme reellement son offre expiree', () async {
        final firestore = FakeFirebaseFirestore();
        final owner = _user('club-1', 'club');
        final repository = OfferRepository(
          firestore: firestore,
          auth: MockFirebaseAuth(
            signedIn: true,
            mockUser: MockUser(uid: owner.uid, email: '${owner.uid}@x.com'),
          ),
        );
        await firestore.collection('offres').doc('offer-1').set(
              _offer(
                recruiter: owner,
                status: 'ouverte',
                endDate: DateTime(2020, 1, 1),
              ).toMap(),
            );

        final offers = (await repository.watchOffers().first).offers;

        expect(offers.single.statut, 'fermee');
        final stored =
            (await firestore.collection('offres').doc('offer-1').get())
                .data()!;
        expect(stored['statut'], 'fermee');
      });

      test(
          'un spectateur ne tente pas d’ecrire sur l’offre expiree '
          'de quelqu’un d’autre', () async {
        final firestore = FakeFirebaseFirestore();
        final owner = _user('club-1', 'club');
        final repository = OfferRepository(
          firestore: firestore,
          auth: MockFirebaseAuth(
            signedIn: true,
            mockUser: MockUser(uid: 'player-1', email: 'player-1@x.com'),
          ),
        );
        await firestore.collection('offres').doc('offer-1').set(
              _offer(
                recruiter: owner,
                status: 'ouverte',
                endDate: DateTime(2020, 1, 1),
              ).toMap(),
            );

        final offers = (await repository.watchOffers().first).offers;

        // L'affichage se corrige pour tout le monde...
        expect(offers.single.statut, 'fermee');
        // ...mais rien n'a ete ecrit : c'est ce qui prouve que l'ecriture
        // n'a meme pas ete tentee, pas seulement qu'elle aurait echoue (ce
        // fake Firestore n'applique pas firestore.rules).
        final stored =
            (await firestore.collection('offres').doc('offer-1').get())
                .data()!;
        expect(stored['statut'], 'ouverte');
      });
    });
  });
}
