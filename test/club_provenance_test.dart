import 'dart:io';

import 'package:adfoot/models/club_link.dart';
import 'package:adfoot/models/user.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

String _read(String path) => File(path).readAsStringSync();

/// La provenance d'une déclaration, publiée et affichée.
///
/// C'est la moitié du garde-fou qui rend la délégation aux clubs tenable :
/// une déclaration fausse doit être attribuable publiquement, sinon il ne
/// reste que la confirmation du joueur. `clubAffiliation` était écrit par
/// `confirmClubLink` sur le document interne, publié nulle part, et lu par
/// personne, ni le mobile ni le portail.
void main() {
  group('la fiche porte le club declarant', () {
    test('la projection publique recopie l affiliation', () {
      final projection = _read('functions/src/public_profile_projection.ts');
      final start = projection.indexOf('const PUBLIC_PROFILE_FIELDS');
      final end = projection.indexOf('] as const;', start);
      expect(projection.substring(start, end), contains('"clubAffiliation"'));
    });

    test('la branche mineur ne la recopie pas', () {
      // Sa fiche est reduite aux faits sportifs, et nommer son club y
      // ajouterait une donnee de localisation.
      final projection = _read('functions/src/public_profile_projection.ts');
      final start = projection.indexOf('const minorProjection');
      final end = projection.indexOf('return minorProjection;', start);
      expect(
        projection.substring(start, end),
        isNot(contains('clubAffiliation')),
      );
    });

    test('le modele lit la provenance et son retrait', () {
      final affiliation = ClubAffiliation.fromMap(<String, dynamic>{
        'clubUid': 'club-1',
        'clubName': 'AS Bamako',
        'linkId': 'link-1',
        'confirmedAt': Timestamp.fromDate(DateTime.utc(2026, 11, 10)),
      });

      expect(affiliation, isNotNull);
      expect(affiliation!.clubName, 'AS Bamako');
      expect(affiliation.provenanceRevoked, isFalse);

      final revoked = ClubAffiliation.fromMap(<String, dynamic>{
        'clubUid': 'club-1',
        'clubName': 'AS Bamako',
        'provenanceRevoked': true,
        'provenanceRevokedAt': Timestamp.fromDate(DateTime.utc(2026, 11, 18)),
      });
      expect(revoked!.provenanceRevoked, isTrue);
      expect(revoked.clubName, 'AS Bamako', reason: 'le nom reste vrai');
    });

    test('une affiliation sans club ne vaut rien', () {
      expect(ClubAffiliation.fromMap(null), isNull);
      expect(ClubAffiliation.fromMap(<String, dynamic>{}), isNull);
      expect(
        ClubAffiliation.fromMap(<String, dynamic>{'clubName': 'AS Bamako'}),
        isNull,
      );
    });

    test('le profil la lit sans la rendre ecrivable', () {
      final user = AppUser.fromMap(<String, dynamic>{
        'uid': 'joueur-1',
        'nom': 'Moussa Diarra',
        'email': 'moussa@example.com',
        'role': 'joueur',
        'clubAffiliation': <String, dynamic>{
          'clubUid': 'club-1',
          'clubName': 'AS Bamako',
        },
      });

      expect(user.clubAffiliation?.clubName, 'AS Bamako');
      expect(user.toMap().containsKey('clubAffiliation'), isFalse);
      expect(user.toEmbeddedMap().containsKey('clubAffiliation'), isFalse);

      // Et les regles ne laissent pas son titulaire l ecrire.
      final rules = _read('firestore.rules');
      final start = rules.indexOf('function canUpdateOwnProfile()');
      final end = rules.indexOf(']', start);
      expect(rules.substring(start, end), isNot(contains('"clubAffiliation"')));
    });

    test('la fiche affiche le club declarant, et son reexamen', () {
      final screen = _read('lib/screens/profile_screen.dart');
      expect(screen, contains('user.clubAffiliation'));
      expect(screen, contains('profileDeclaredByClubLabel'));
      expect(screen, contains('profileDeclaredByClubRevoked'));
    });
  });
}
