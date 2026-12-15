import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:get/get.dart';

import 'package:adfoot/config/app_environment.dart';
import 'package:adfoot/models/action_response.dart';
import 'package:adfoot/models/managed_player_declaration.dart';
import 'package:adfoot/services/app_logger.dart';
import 'package:adfoot/services/callable_auth_guard.dart';

/// Declaration et suivi des joueurs geres par une structure (club, academie,
/// centre de formation) -- sans compte propre pour eux.
///
/// Lecture directe sur Firestore, ecriture par callable exclusivement :
/// les regles refusent toute ecriture cliente sur
/// `managed_player_declarations`, et les transitions ne sont connues que du
/// serveur (voir `functions/src/managed_players.ts`). La revue
/// (`reviewManagedPlayerDeclaration`) est strictement reservee a
/// l'administration et n'est donc pas exposee ici.
class ManagedPlayerRepository {
  ManagedPlayerRepository({
    FirebaseFirestore? firestore,
    FirebaseFunctions? functions,
  }) : _firestore = firestore ?? FirebaseFirestore.instance,
       _injectedFunctions = functions;

  final FirebaseFirestore _firestore;
  final FirebaseFunctions? _injectedFunctions;

  /// Meme choix de resolution tardive que [ClubLinkRepository], et pour la
  /// meme raison : une lecture ne doit pas exiger une instance de Functions.
  FirebaseFunctions get _functions =>
      _injectedFunctions ??
      FirebaseFunctions.instanceFor(
        region: AppEnvironmentConfig.functionsRegion,
      );

  CollectionReference<Map<String, dynamic>> get _declarations =>
      _firestore.collection('managed_player_declarations');

  /// Les declarations de [clubUid], du plus recent au plus ancien.
  ///
  /// Une par joueur gere pour sa toute premiere declaration, puis une de
  /// plus a chaque correction (`submitManagedPlayerDeclaration` cree
  /// toujours un nouveau document, jamais une reecriture). L'ecran club
  /// regroupe par [ManagedPlayerDeclaration.managedPlayerUid] pour n'en
  /// montrer que la plus recente par joueur.
  Stream<List<ManagedPlayerDeclaration>> watchDeclarations(String clubUid) {
    if (clubUid.isEmpty) {
      return Stream<List<ManagedPlayerDeclaration>>.value(
        const <ManagedPlayerDeclaration>[],
      );
    }

    return _declarations
        .where('clubUid', isEqualTo: clubUid)
        .orderBy('declaredAt', descending: true)
        .snapshots()
        .map((snapshot) {
          return snapshot.docs
              .map(
                (doc) => ManagedPlayerDeclaration.fromMap(
                  doc.data(),
                  fallbackId: doc.id,
                ),
              )
              .toList(growable: false);
        })
        .handleError((Object error, StackTrace stackTrace) {
          AppLogger.warning(
            'managed player declarations stream error',
            source: 'ManagedPlayerRepository.watchDeclarations',
            error: error,
            stackTrace: stackTrace,
          );
          Error.throwWithStackTrace(error, stackTrace);
        });
  }

  /// Declare un nouveau joueur gere.
  ///
  /// [birthDate] determine le statut mineur des l'instant de la creation :
  /// sa publication attend ensuite la decision d'un administrateur, qui
  /// enregistre au besoin l'accord parental exactement comme pour tout
  /// autre joueur mineur enrole par un club.
  Future<ActionResponse> declarePlayer({
    required String requestId,
    required String nom,
    required DateTime birthDate,
    Map<String, dynamic> declaredFacts = const <String, dynamic>{},
  }) {
    return _call('declareManagedPlayer', <String, dynamic>{
      'requestId': requestId,
      'nom': nom.trim(),
      'birthDate': DateTime.utc(
        birthDate.year,
        birthDate.month,
        birthDate.day,
      ).toIso8601String(),
      if (declaredFacts.isNotEmpty) 'declaredFacts': declaredFacts,
    });
  }

  /// Corrige les faits sportifs d'un joueur gere.
  ///
  /// Jamais une reecriture directe : une nouvelle declaration en attente
  /// d'examen, exactement comme pour le rattachement d'un joueur a compte.
  Future<ActionResponse> submitCorrection({
    required String requestId,
    required String playerUid,
    required Map<String, dynamic> declaredFacts,
    String? replacesDeclarationId,
  }) {
    return _call('submitManagedPlayerDeclaration', <String, dynamic>{
      'requestId': requestId,
      'playerUid': playerUid.trim(),
      'replacesDeclarationId': ?replacesDeclarationId,
      'declaredFacts': declaredFacts,
    });
  }

  /// Met fin a la gestion d'un joueur par la structure.
  ///
  /// Le document reste, en historique, mais le joueur disparait de la
  /// recherche et des favoris exactement comme un compte desactive -- et
  /// libere la place qu'il occupait sur le plafond contractuel.
  Future<ActionResponse> archivePlayer({required String playerUid}) {
    return _call('archiveManagedPlayer', <String, dynamic>{
      'playerUid': playerUid.trim(),
    });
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
        'managed player action failed: $name',
        source: 'ManagedPlayerRepository',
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
