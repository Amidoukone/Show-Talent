import 'package:adfoot/services/videos/upload_video_repository.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

/// Recette staging, 2026-11-25 : un depot club jamais finalise (reseau
/// coupe avant `finalizeUpload`) est reste sur `videos/{id}` avec
/// `status: "processing"` pour toujours -- visible sur la fiche du joueur
/// comme une video illisible "en cours de traitement", et occupant son
/// unique jeton d'upload en cours (MAX_CONCURRENT_VIDEO_UPLOADS=1 en
/// recette), bloquant tout nouveau depot pour lui, par le joueur comme par
/// son club. `deleteAbandonedSession` est le nettoyage cote client qui
/// manquait : `deletePartialUpload` ne retirait que les objets Storage.
void main() {
  test(
    'une session jamais finalisee et restee "processing" est supprimee',
    () async {
      final firestore = FakeFirebaseFirestore();
      final repository = UploadVideoRepository(firestore: firestore);
      await firestore.collection('videos').doc('abandoned-1').set({
        'uid': 'club-1',
        'playerUid': 'player-1',
        'status': 'processing',
        'optimized': false,
      });

      await repository.deleteAbandonedSession('abandoned-1');

      final doc = await firestore.collection('videos').doc('abandoned-1').get();
      expect(doc.exists, isFalse);
    },
  );

  test(
    'une session deja finalisee cote serveur est laissee intacte',
    () async {
      // Un client lent peut atteindre le nettoyage apres que le serveur a
      // deja ecrit `finalizedAt`, meme si le document est encore sur
      // "processing" (l'optimiseur n'a pas encore tourne). Supprimer ici
      // effacerait une video pourtant acceptee.
      final firestore = FakeFirebaseFirestore();
      final repository = UploadVideoRepository(firestore: firestore);
      await firestore.collection('videos').doc('finalized-1').set({
        'uid': 'player-1',
        'status': 'processing',
        'optimized': false,
        'finalizedAt': DateTime.utc(2026, 11, 25).toIso8601String(),
      });

      await repository.deleteAbandonedSession('finalized-1');

      final doc = await firestore.collection('videos').doc('finalized-1').get();
      expect(doc.exists, isTrue);
    },
  );

  test('une video publiee n est jamais supprimee', () async {
    final firestore = FakeFirebaseFirestore();
    final repository = UploadVideoRepository(firestore: firestore);
    await firestore.collection('videos').doc('ready-1').set({
      'uid': 'player-1',
      'status': 'ready',
      'optimized': true,
    });

    await repository.deleteAbandonedSession('ready-1');

    final doc = await firestore.collection('videos').doc('ready-1').get();
    expect(doc.exists, isTrue);
  });

  test('un identifiant inconnu ou vide ne leve jamais', () async {
    final firestore = FakeFirebaseFirestore();
    final repository = UploadVideoRepository(firestore: firestore);

    await expectLater(repository.deleteAbandonedSession(''), completes);
    await expectLater(
      repository.deleteAbandonedSession('does-not-exist'),
      completes,
    );
  });
}
