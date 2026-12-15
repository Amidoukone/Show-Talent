import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:get/get.dart';

import 'package:adfoot/config/app_environment.dart';
import 'package:adfoot/models/action_response.dart';
import 'package:adfoot/models/club_link.dart';
import 'package:adfoot/services/app_logger.dart';
import 'package:adfoot/services/callable_auth_guard.dart';

/// Lecture des rattachements, et les trois gestes du joueur.
///
/// Lecture directe sur Firestore, ecriture par callable exclusivement : les
/// regles refusent toute ecriture cliente sur `player_club_links`, et les
/// transitions autorisees ne sont connues que du serveur. Un joueur qui
/// pourrait ecrire ici pourrait se declarer confirme, et un club aussi.
class ClubLinkRepository {
  ClubLinkRepository({
    FirebaseFirestore? firestore,
    FirebaseFunctions? functions,
  }) : _firestore = firestore ?? FirebaseFirestore.instance,
       _injectedFunctions = functions;

  final FirebaseFirestore _firestore;
  final FirebaseFunctions? _injectedFunctions;

  /// Resolu au premier appel, et pas a la construction.
  ///
  /// Les lectures de ce depot n'ont besoin que de Firestore, et un test qui
  /// verifie une banniere ne doit pas avoir a fournir une instance de
  /// Functions pour y arriver. Resoudre a la construction rendait la lecture
  /// intestable sans Firebase, ce qui est une contrainte inventee.
  ///
  /// La region vient de la configuration et non d'une constante locale : les
  /// callables sont epingles a europe-west1 par le contrat inter-depots, et
  /// une seconde source de verite s'en ecarterait un jour sans que rien ne le
  /// signale.
  FirebaseFunctions get _functions =>
      _injectedFunctions ??
      FirebaseFunctions.instanceFor(
        region: AppEnvironmentConfig.functionsRegion,
      );

  CollectionReference<Map<String, dynamic>> get _links =>
      _firestore.collection('player_club_links');

  /// Les rattachements qui attendent une reponse de [playerUid].
  ///
  /// `declared` et `contested` : le premier est une declaration a laquelle le
  /// joueur n'a pas encore repondu, le second un litige qu'il a ouvert et
  /// qu'il peut encore confirmer s'il change d'avis. Les deux l'attendent, et
  /// les deux doivent se voir.
  ///
  /// Un flux et non une lecture ponctuelle : la declaration arrive pendant que
  /// le joueur utilise l'application, sans qu'il ait fait quoi que ce soit, et
  /// une banniere qui n'apparait qu'au prochain demarrage se remarque mal.
  Stream<List<ClubLink>> watchPendingLinks(String playerUid) {
    if (playerUid.isEmpty) {
      return Stream<List<ClubLink>>.value(const <ClubLink>[]);
    }

    return _links
        .where('playerUid', isEqualTo: playerUid)
        .where('status', whereIn: const <String>['declared', 'contested'])
        .snapshots()
        .map((snapshot) {
          return snapshot.docs
              .map((doc) => ClubLink.fromMap(doc.data(), fallbackId: doc.id))
              .toList(growable: false);
        })
        .handleError((Object error, StackTrace stackTrace) {
          // Log the failure and forward it to the visible retry state.
          AppLogger.warning(
            'pending club links stream error',
            source: 'ClubLinkRepository.watchPendingLinks',
            error: error,
            stackTrace: stackTrace,
          );
          Error.throwWithStackTrace(error, stackTrace);
        });
  }

  /// Le rattachement actif de [playerUid], s'il en a un.
  Stream<ClubLink?> watchActiveLink(String playerUid) {
    if (playerUid.isEmpty) return Stream<ClubLink?>.value(null);

    return _links
        .where('playerUid', isEqualTo: playerUid)
        .where('status', isEqualTo: 'confirmed')
        .limit(1)
        .snapshots()
        .map((snapshot) {
          if (snapshot.docs.isEmpty) return null;
          final doc = snapshot.docs.first;
          return ClubLink.fromMap(doc.data(), fallbackId: doc.id);
        })
        .handleError((Object error, StackTrace stackTrace) {
          AppLogger.warning(
            'active club link stream error',
            source: 'ClubLinkRepository.watchActiveLink',
            error: error,
            stackTrace: stackTrace,
          );
          Error.throwWithStackTrace(error, stackTrace);
        });
  }

  /// L'effectif declare par [clubUid], du plus recent au plus ancien.
  ///
  /// Tous les etats, y compris les departs : l'historique d'un club est ce qui
  /// lui permet de repondre a « ou est passe untel », et le masquer
  /// l'obligerait a tenir sa propre liste a cote.
  Stream<List<ClubLink>> watchClubSquad(String clubUid) {
    if (clubUid.isEmpty) {
      return Stream<List<ClubLink>>.value(const <ClubLink>[]);
    }

    return _links
        .where('clubUid', isEqualTo: clubUid)
        .orderBy('declaredAt', descending: true)
        .snapshots()
        .map((snapshot) {
          return snapshot.docs
              .map((doc) => ClubLink.fromMap(doc.data(), fallbackId: doc.id))
              .toList(growable: false);
        })
        .handleError((Object error, StackTrace stackTrace) {
          AppLogger.warning(
            'club squad stream error',
            source: 'ClubLinkRepository.watchClubSquad',
            error: error,
            stackTrace: stackTrace,
          );
          Error.throwWithStackTrace(error, stackTrace);
        });
  }

  /// La projection peut arriver après la confirmation du rattachement.
  Stream<String?> watchConfirmedPlayerName(String playerUid, {String? linkId}) {
    if (playerUid.isEmpty) return Stream.value(null);
    return _firestore.collection('public_profiles').doc(playerUid)
        .snapshots().asyncMap((doc) async {
      final data = doc.data();
      if (data?['profileState'] != 'withheld') {
        final name = data?['nom'];
        if (name is String && name.trim().isNotEmpty) return name.trim();
      }
      if (linkId == null || linkId.isEmpty) return null;
      try {
        final result = await CallableAuthGuard.callDataWithHttpFallback<Map<String, dynamic>>(
          _functions.httpsCallable('confirmedSquadName'),
          'confirmedSquadName',
          {'linkId': linkId},
        );
        return result['nom'] as String?;
      } catch (error) {
        AppLogger.warning('Squad lookup failed (${error.runtimeType})',
            source: 'club/squad_name');
        return null;
      }
    }).distinct();
  }

  /// Declare un joueur qui n'a pas encore de compte.
  ///
  /// Le compte nait, la fiche est declaree, l'invitation part. Le joueur n'a
  /// plus qu'a confirmer, et c'est sa confirmation qui publie la fiche.
  ///
  /// Une adresse deja connue est refusee par le serveur, qui renvoie vers une
  /// proposition de rattachement : sans ce refus, declarer un joueur deja
  /// inscrit renommerait son compte et lui enverrait un e-mail de
  /// reinitialisation.
  Future<ActionResponse> enrollPlayer({
    required String email,
    required String displayName,
    required DateTime birthDate,
    String? phone,
    Map<String, dynamic> declaredFacts = const <String, dynamic>{},
  }) {
    return _call('enrollClubPlayer', <String, dynamic>{
      'email': email.trim().toLowerCase(),
      'nom': displayName.trim(),
      'birthDate': DateTime.utc(
        birthDate.year,
        birthDate.month,
        birthDate.day,
      ).toIso8601String(),
      if (phone != null && phone.trim().isNotEmpty) 'phone': phone.trim(),
      if (declaredFacts.isNotEmpty) 'declaredFacts': declaredFacts,
    });
  }

  /// Propose un rattachement a un joueur qui a deja un compte.
  ///
  /// La seconde des deux entrees prevues, et la plus courante en production :
  /// les comptes existants ont tous ete crees par l'administration, donc un
  /// club qui declare son effectif tombe surtout sur des joueurs deja
  /// inscrits. [enrollPlayer] refuse leur adresse par securite, et c'est ce
  /// chemin-ci qui prend le relais : rien n'est cree sinon le rattachement, et
  /// le compte du joueur n'est pas touche.
  ///
  /// Aucun fait ne rejoint sa fiche a cette etape. Comme pour une declaration
  /// par e-mail, ce que le club saisit attend la relecture de l'interesse.
  Future<ActionResponse> proposePlayer({
    required String playerUid,
    Map<String, dynamic> declaredFacts = const <String, dynamic>{},
  }) {
    return _call('proposeClubLink', <String, dynamic>{
      'playerUid': playerUid.trim(),
      if (declaredFacts.isNotEmpty) 'declaredFacts': declaredFacts,
    });
  }

  /// Les videos qu'un club a deposees sur [playerUid] et qui attendent sa
  /// reponse.
  ///
  /// Une video deposee par un club ne vaut pas consentement du joueur : elle
  /// reste en attente, et la moderation refuse de l'approuver sans sa reponse.
  Stream<List<Map<String, dynamic>>> watchVideosAwaitingConsent(
    String playerUid,
  ) {
    if (playerUid.isEmpty) {
      return Stream<List<Map<String, dynamic>>>.value(
        const <Map<String, dynamic>>[],
      );
    }

    return _firestore
        .collection('videos')
        .where('playerUid', isEqualTo: playerUid)
        .where('playerConsentRequired', isEqualTo: true)
        .snapshots()
        .map((snapshot) {
          const excludedStatuses = <String>{'hidden', 'removed', 'rejected'};
          final videos = snapshot.docs
              .where((doc) {
                final data = doc.data();
                if (data['playerConsentDecision'] != null) return false;
                final status = (data['status']?.toString() ?? '')
                    .trim()
                    .toLowerCase();
                final moderationStatus =
                    (data['moderationStatus']?.toString() ?? '')
                        .trim()
                        .toLowerCase();
                return !excludedStatuses.contains(status) &&
                    moderationStatus != 'rejected';
              })
              .map((doc) => <String, dynamic>{...doc.data(), 'id': doc.id})
              .toList(growable: false);
          bool ready(Map<String, dynamic> video) =>
              video['optimized'] == true && video['finalizedAt'] != null;
          videos.sort((a, b) {
            final readiness = (ready(b) ? 1 : 0) - (ready(a) ? 1 : 0);
            return readiness != 0
                ? readiness
                : a['id'].toString().compareTo(b['id'].toString());
          });
          return videos;
        })
        .handleError((Object error, StackTrace stackTrace) {
          AppLogger.warning(
            'videos awaiting consent stream error',
            source: 'ClubLinkRepository.watchVideosAwaitingConsent',
            error: error,
            stackTrace: stackTrace,
          );
          Error.throwWithStackTrace(error, stackTrace);
        });
  }

  /// Le joueur accepte ou refuse la publication d'une video de son club.
  ///
  /// Accepter ne publie pas : cela debloque la moderation, qui reste la
  /// decision d'Adfoot. Refuser ne supprime pas la video, ce qui donnerait un
  /// moyen d'effacer une piece d'un litige en cours.
  Future<ActionResponse> respondToClubVideo({
    required String videoId,
    required bool accepted,
  }) {
    return _call('respondToClubVideo', <String, dynamic>{
      'videoId': videoId,
      'accepted': accepted,
    });
  }

  /// Confirme un rattachement, avec les corrections du joueur.
  ///
  /// [corrections] ne porte que ce que le joueur a change : le serveur les
  /// fusionne sur la declaration du club, donc un champ omis veut dire « je
  /// garde ce que le club a ecrit » et non « efface-le ».
  ///
  /// Confirmer vaut soumission du dossier cote serveur, et c'est ce qui publie
  /// la fiche. Le joueur n'a pas un second geste a faire.
  Future<ActionResponse> confirm({
    required String linkId,
    Map<String, dynamic> corrections = const <String, dynamic>{},
  }) {
    return _call('confirmClubLink', <String, dynamic>{
      'linkId': linkId,
      if (corrections.isNotEmpty) 'corrections': corrections,
    });
  }

  /// Conteste un rattachement.
  ///
  /// L'etat public ne bouge pas : une contestation gele, elle ne depublie
  /// pas. Adfoot examine ensuite.
  Future<ActionResponse> contest({required String linkId, String? reason}) {
    final normalized = reason?.trim();
    return _call('contestClubLink', <String, dynamic>{
      'linkId': linkId,
      if (normalized != null && normalized.isNotEmpty) 'reason': normalized,
    });
  }

  /// Met fin a un rattachement.
  ///
  /// Le joueur le fait seul, sans l'accord de son club. L'affiliation passe en
  /// historique avec ses dates, elle n'est pas effacee : le parcours d'un
  /// joueur est precisement ce qu'un recruteur vient lire.
  Future<ActionResponse> end({required String linkId}) {
    return _call('endClubLink', <String, dynamic>{'linkId': linkId});
  }

  Future<ActionResponse> _call(
    String name,
    Map<String, dynamic> payload,
  ) async {
    try {
      final callable = _functions.httpsCallable(
        name,
        options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
      );

      final raw =
          await CallableAuthGuard.callDataWithHttpFallback<
            Map<String, dynamic>
          >(callable, name, payload);

      return ActionResponse.fromMap(raw, toastOverride: ToastLevel.none);
    } catch (error, stackTrace) {
      AppLogger.warning(
        'club action failed: $name',
        source: 'ClubLinkRepository',
        error: error,
        stackTrace: stackTrace,
      );
      return ActionResponse.failure(
        code: error is FirebaseFunctionsException ? error.code : 'unavailable',
        message:
            error is FirebaseFunctionsException &&
                error.message?.isNotEmpty == true
            ? error.message!
            : 'genericActionImpossible'.tr,
        retriable:
            error is! FirebaseFunctionsException ||
            const [
              'unavailable',
              'deadline-exceeded',
              'internal',
            ].contains(error.code),
      );
    }
  }
}
