import 'dart:convert';
import 'dart:io';

import 'package:adfoot/models/video.dart';
import 'package:flutter_test/flutter_test.dart';

String _read(String path) => File(path).readAsStringSync();

/// Les index déclarés pour la collection `videos`.
List<String> _videoIndexes() {
  final declared =
      jsonDecode(_read('firestore.indexes.json')) as Map<String, dynamic>;
  final indexes = (declared['indexes'] as List).cast<Map<String, dynamic>>();
  return indexes
      .where((index) => index['collectionGroup'] == 'videos')
      .map(
        // Jointes en une chaine : l egalite de deux listes Dart est une
        // egalite d identite, donc `contains` sur une liste de listes ne
        // trouve jamais une liste construite a cote.
        (index) => (index['fields'] as List)
            .cast<Map<String, dynamic>>()
            .map(
              (field) =>
                  '${field['fieldPath']}:'
                  '${field['order'] ?? field['arrayConfig']}',
            )
            .join(' + '),
      )
      .toList();
}

/// La fiche d'un joueur porte les vidéos que son club a publiées sur lui.
///
/// Elles existaient, dans le flux public et dans la recherche, avec l'audience
/// dérivée du joueur. Mais la requête du profil portait sur l'auteur du dépôt,
/// et une vidéo de club a le club pour auteur : le lot L5 déposait donc des
/// vidéos pour enrichir un dossier qu'elles n'atteignaient jamais.
void main() {
  group('la requete du profil ramene les deux cas', () {
    final repository = _read('lib/services/users/profile_repository.dart');

    test('la disjonction nomme l auteur et le joueur montre', () {
      expect(repository, contains('Filter.or('));
      expect(repository, contains("Filter('uid', isEqualTo: uid)"));
      expect(repository, contains("Filter('playerUid', isEqualTo: uid)"));
    });

    // Trouve par une revue de code le 2026-11-25 : la branche mineure
    // n'ajoutait pas ce filtre, alors que `allow list` sur /videos l'exige
    // des que la regle teste `publicFeedVisible` -- une requete qui ne le
    // contraint pas est refusee en bloc par Firestore, independamment de ce
    // que les documents portent reellement. Sans lui, la grille video d'un
    // mineur approuve ne se chargeait jamais pour personne d'autre que lui.
    test(
      'le filtre publicFeedVisible s applique aussi a la branche mineure',
      () {
        final start = repository.indexOf('isMinorProfile\'] == true');
        expect(start, isNonNegative);
        final branch = repository.substring(
          start,
          repository.indexOf("query = query.orderBy('updatedAt'", start),
        );
        expect(
          branch,
          contains("query.where('publicFeedVisible', isEqualTo: true)"),
        );
      },
    );

    test('les quatre index que la disjonction demande sont declares', () {
      // C'est le vrai risque de cette requete : l emulateur repond sans index,
      // donc seule cette verification attrape une combinaison manquante avant
      // la production, ou elle se traduirait par une fiche sans videos.
      final indexes = _videoIndexes();

      for (final needed in <String>[
        'uid:ASCENDING + updatedAt:DESCENDING',
        'playerUid:ASCENDING + updatedAt:DESCENDING',
        'status:ASCENDING + uid:ASCENDING + updatedAt:DESCENDING',
        'status:ASCENDING + playerUid:ASCENDING + updatedAt:DESCENDING',
      ]) {
        expect(indexes, contains(needed), reason: 'index manquant : $needed');
      }
    });
  });

  group('la provenance de la video se lit', () {
    test('le modele porte le joueur montre, quand il y en a un', () {
      final clubVideo = Video.fromMap(<String, dynamic>{
        'id': 'v1',
        'uid': 'club-1',
        'playerUid': 'joueur-1',
        'videoUrl': 'https://example.invalid/v.mp4',
      });
      expect(clubVideo.uid, 'club-1');
      expect(clubVideo.playerUid, 'joueur-1');
      expect(Video.fromMap(clubVideo.toMap()).playerUid, 'joueur-1');

      // Une video publiee par le joueur lui-meme, ou anterieure au depot par
      // les clubs, n en porte pas.
      final ownVideo = Video.fromMap(<String, dynamic>{
        'id': 'v2',
        'uid': 'joueur-1',
        'videoUrl': 'https://example.invalid/v2.mp4',
      });
      expect(ownVideo.playerUid, isNull);
    });

    test('la vignette dit quand le club a publie', () {
      final widgets = _read('lib/screens/profile_screen_widgets.dart');
      final screen = _read('lib/screens/profile_screen.dart');

      expect(widgets, contains('final bool depositedByClub;'));
      expect(widgets, contains('profileVideoFromClubLabel'));
      // La fiche compare l auteur au titulaire : la requete ne ramene que ces
      // deux cas, donc l ecart suffit a designer un depot de club.
      expect(screen, contains('depositedByClub: video.uid != widget.uid'));
    });
  });
}
