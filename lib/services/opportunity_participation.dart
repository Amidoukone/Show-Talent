import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';

import '../config/app_environment.dart';
import '../models/user.dart';
import 'callable_auth_guard.dart';

/// État à rétablir ensemble si une inscription ou un retrait échoue.
class ParticipationSnapshot {
  ParticipationSnapshot(List<AppUser> visible, this.total)
    : players = List<AppUser>.of(visible);

  final List<AppUser> players;
  final int? total;
}

class OpportunityParticipation {
  static const _batchSize = 50;

  /// Le joueur ne voit que sa propre ligne. Seul son changement d'état
  /// modifie le total, même si la confirmation répète l'opération locale.
  static int? adjustedCount(
    int? total, {
    required bool wasPresent,
    required bool present,
  }) {
    if (total == null || wasPresent == present) return total;
    return present ? total + 1 : (total > 0 ? total - 1 : 0);
  }

  static List<AppUser>? _parseRoster(dynamic rows) {
    if (rows is! List) return null;
    final seen = <String>{};
    final players = <AppUser>[];
    for (final row in rows) {
      if (row is! Map) return null;
      final uid = row['uid'];
      if (uid is! String ||
          uid.isEmpty ||
          uid.trim() != uid ||
          uid.contains('/') ||
          !seen.add(uid)) {
        return null;
      }
      final name = row['nom'];
      final photo = row['photoProfil'];
      if ((name != null && name is! String) ||
          (photo != null && photo is! String)) {
        return null;
      }
      players.add(
        AppUser.fromEmbeddedMap({
          'uid': uid,
          'nom': ?name,
          'role': 'joueur',
          'photoProfil': ?photo,
        }),
      );
    }
    return players;
  }

  static Future<dynamic> _call(
    String kind,
    List<String> ids,
    String action, {
    String? participantUid,
  }) async {
    final functions = FirebaseFunctions.instanceFor(
      region: AppEnvironmentConfig.functionsRegion,
    );
    final response = await CallableAuthGuard.call(
      functions.httpsCallable('opportunityParticipation'),
      {
        'kind': kind,
        'ids': ids,
        'action': action,
        if (action == 'read') 'allowPartial': true,
        'participantUid': ?participantUid,
      },
    );
    return response.data;
  }

  static Future<Map<String, List<AppUser>>> read(
    String kind,
    Iterable<DocumentSnapshot<Map<String, dynamic>>> documents, {
    Future<dynamic> Function(String, List<String>, String) call = _call,
  }) async {
    final result = <String, List<AppUser>>{};
    final pending = <String>{};
    for (final doc in documents) {
      final data = doc.data();
      if (data?['privateParticipation'] != true) continue;
      if (data?['participantCount'] == 0) {
        pending.remove(doc.id);
        result[doc.id] = [];
      } else {
        pending.add(doc.id);
      }
    }
    final ids = pending.toList(growable: false);
    for (var start = 0; start < ids.length; start += _batchSize) {
      final batch = ids.sublist(
        start,
        (start + _batchSize).clamp(0, ids.length),
      );
      final data = await call(kind, batch, 'read') as Map;
      for (final id in batch) {
        // Absent means unavailable. An empty list is a successful scoped read.
        final players = _parseRoster(data[id]);
        if (players != null) result[id] = players;
      }
    }
    return result;
  }

  static Future<void> selectPlayer(
    String kind,
    String id,
    String action,
    String uid,
  ) async {
    await _call(kind, [id], action, participantUid: uid);
  }

  static Future<void> update(
    DocumentReference<Map<String, dynamic>> ref, {
    required String action,
    bool knownPrivate = false,
    required void Function(Transaction, DocumentSnapshot<Map<String, dynamic>>)
    writeLegacy,
    Future<void> Function(String, String, String) writePrivate = _writePrivate,
  }) async {
    if (!knownPrivate) {
      final migrated = await ref.firestore.runTransaction<bool>((
        transaction,
      ) async {
        final snapshot = await transaction.get(ref);
        if (snapshot.data()?['privateParticipation'] == true) return true;
        writeLegacy(transaction, snapshot);
        return false;
      });
      if (!migrated) return;
    }
    // A transaction may retry. Dispatch the callable only after it completes.
    await writePrivate(ref.parent.id, ref.id, action);
  }

  static Future<void> _writePrivate(
    String kind,
    String id,
    String action,
  ) async {
    await _call(kind, [id], action);
  }
}
