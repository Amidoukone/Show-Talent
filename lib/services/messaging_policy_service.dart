import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

import 'package:adfoot/services/app_logger.dart';

/// Ce que `config/messaging` dit de la messagerie.
///
/// Miroir client des fonctions `mediatedMessagingEnabled()` et
/// `isAdfootSupportUid()` de firestore.rules. Les deux doivent lire le même
/// document : la règle est l'autorité, et ce miroir n'existe que pour éviter
/// de proposer un bouton que le serveur refusera.
class MessagingPolicy {
  const MessagingPolicy({
    this.mediatedOnly = false,
    this.supportUids = const <String>[],
  });

  /// Si la seule conversation permise est celle avec Adfoot.
  ///
  /// Demandé par les clubs partenaires, qui ne s'inscriront pas si leurs
  /// joueurs peuvent être sollicités directement.
  final bool mediatedOnly;

  /// Les comptes Adfoot, nommés par le serveur.
  ///
  /// Pas reconnus à leur rôle : ce champ est modifiable par une console ou une
  /// mauvaise fusion, et la règle Firestore ne s'y fie pas davantage.
  final List<String> supportUids;

  /// Le compte Adfoot à qui écrire, s'il y en a un.
  String? get supportUid => supportUids.isEmpty ? null : supportUids.first;

  bool isSupport(String uid) => supportUids.contains(uid);

  bool isSupportConversation(String sender, String recipient) =>
      sender.isNotEmpty && recipient.isNotEmpty && sender != recipient &&
      (isSupport(sender) || isSupport(recipient));

  /// Public contact buttons always lead to the configured support account.
  String? supportFor(String senderUid) {
    final uid = supportUid;
    if (senderUid.trim().isEmpty || uid == null || uid.trim().isEmpty ||
        uid == senderUid || uid.contains('/')) {
      return null;
    }
    return uid;
  }

  /// Si une conversation peut s'ouvrir avec [uid].
  bool canOpenConversationWith(String uid, {String? senderUid}) =>
      !mediatedOnly ||
      isSupport(uid) ||
      (senderUid != null && isSupport(senderUid));

  /// Only verified recruiters can ask Support about a protected profile.
  bool canRequestProfileContact(
    String uid, {
    String? senderUid,
    required bool targetIsMinor,
    required bool senderIsVerifiedRecruiter,
  }) => targetIsMinor ? senderIsVerifiedRecruiter : true;

  static const MessagingPolicy direct = MessagingPolicy();
  static const MessagingPolicy awaitingConfig = MessagingPolicy(mediatedOnly: true);

  factory MessagingPolicy.fromData(Map<String, dynamic> data) {
    final raw = data['supportUids'];
    return MessagingPolicy(
      mediatedOnly: data['mediatedOnly'] == true,
      supportUids: raw is List
          ? raw
                .map((entry) => entry?.toString().trim() ?? '')
                .where((entry) => entry.isNotEmpty)
                .toList(growable: false)
          : const <String>[],
    );
  }
}

/// Lit et met en cache la politique de messagerie.
///
/// Le même patron que [FeatureFlagService], et pour les mêmes raisons :
/// `config/` est lisible par tous les clients et écrit par le serveur seul,
/// donc refermer ou rouvrir la messagerie médiatisée ne demande pas de
/// publier un build.
///
/// Avant la première lecture serveur, seules les conversations existantes
/// sont consultables. Un document absent confirmé conserve le mode historique.
class MessagingPolicyService {
  MessagingPolicyService._internal();
  static final MessagingPolicyService _instance =
      MessagingPolicyService._internal();
  factory MessagingPolicyService() => _instance;

  /// Résolu à l'usage et non à la construction, comme dans les autres services
  /// de ce dossier : le singleton se crée avant que Firebase soit prêt.
  FirebaseFirestore get _firestore => FirebaseFirestore.instance;

  MessagingPolicy _cached = MessagingPolicy.awaitingConfig;
  int _generation = 0;
  Future<MessagingPolicy>? _inFlight;
  DateTime _lastFetch = DateTime.fromMillisecondsSinceEpoch(0);
  final ValueNotifier<MessagingPolicy> policyNotifier =
      ValueNotifier<MessagingPolicy>(MessagingPolicy.awaitingConfig);

  MessagingPolicy get cached => _cached;

  /// Remet le cache à zéro. Pour les tests, et pour une déconnexion.
  void reset() {
    _generation++;
    _inFlight = null;
    _cached = MessagingPolicy.awaitingConfig;
    _lastFetch = DateTime.fromMillisecondsSinceEpoch(0);
    policyNotifier.value = _cached;
  }

  Future<MessagingPolicy> fetch({
    Duration maxAge = const Duration(minutes: 5),
    FirebaseFirestore? firestore,
  }) async {
    final now = DateTime.now();
    if (now.difference(_lastFetch) < maxAge) return _cached;

    final generation = _generation;
    return _inFlight ??= _load(firestore, generation).whenComplete(() {
      if (generation == _generation) _inFlight = null;
    });
  }

  Future<MessagingPolicy> _load(FirebaseFirestore? firestore, int generation) async {
    try {
      final doc = await (firestore ?? _firestore)
          .collection('config')
          .doc('messaging')
          .get(const GetOptions(source: Source.server));
      if (generation != _generation) return _cached;
      _cached = MessagingPolicy.fromData(doc.data() ?? <String, dynamic>{});
      _lastFetch = DateTime.now();
      policyNotifier.value = _cached;
    } catch (error, stackTrace) {
      AppLogger.warning(
        'messaging policy fetch failed',
        source: 'MessagingPolicyService.fetch',
        error: error,
        stackTrace: stackTrace,
      );
    }

    return _cached;
  }
}
