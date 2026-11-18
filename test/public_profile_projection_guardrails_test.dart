import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the public projection excludes account secrets and social arrays', () {
    final source = File(
      'functions/src/public_profile_projection.ts',
    ).readAsStringSync();
    final fieldsStart = source.indexOf('const DIRECTORY_FIELDS');
    final fieldsEnd = source.indexOf('] as const;', source.indexOf('const PUBLIC_PROFILE_FIELDS'));
    final allowLists = source.substring(fieldsStart, fieldsEnd);

    for (final forbidden in <String>[
      'fcmToken',
      'email',
      'phone',
      'birthDate',
      'authDisabledReason',
      'followersList',
      'followingsList',
      'acceptedTermsAt',
      'membership',
    ]) {
      expect(allowLists, isNot(contains('"$forbidden"')), reason: forbidden);
    }
  });

  test('full user documents are owner or admin only', () {
    final rules = File('firestore.rules').readAsStringSync();
    final usersStart = rules.indexOf('match /users/{userId}');
    final publicStart = rules.indexOf('match /public_profiles/{userId}');
    final usersRule = rules.substring(usersStart, publicStart);

    expect(
      usersRule,
      contains('allow read: if isOwner(userId) || isAdminOperator();'),
    );
    expect(rules.substring(publicStart), contains('allow write: if false;'));
  });

  // La publication tient a un seul champ, et ce champ vit a trois endroits qui
  // doivent rester d'accord : la regle qui seule autorise son ecriture, la
  // projection qui en fait une condition de publication, et la methode client
  // qui le pose. Si l'un des trois part, la porte cesse d'etre une porte sans
  // qu'aucun test fonctionnel ne s'en plaigne : la projection continuerait de
  // fonctionner, simplement plus personne ne pourrait la declencher, ou bien
  // n'importe qui pourrait.
  test('publication depends on a submitted dossier, in all three places', () {
    final rules = File('firestore.rules').readAsStringSync();
    final projection = File(
      'functions/src/public_profile_projection.ts',
    ).readAsStringSync();
    final repository = File(
      'lib/services/users/user_repository.dart',
    ).readAsStringSync();

    // La regle : porte etroite, horodatage serveur, presence exigee
    // explicitement plutot que deduite d'une comparaison sur un champ absent.
    expect(rules, contains('function canSubmitOwnProfileForReview()'));
    expect(
      rules,
      contains('changesOnly(["profileSubmittedAt"])'),
      reason: 'la soumission ne doit jamais transporter un autre champ',
    );
    expect(rules, contains('"profileSubmittedAt" in request.resource.data'));
    expect(
      rules,
      contains('request.resource.data.profileSubmittedAt == request.time'),
    );
    expect(
      rules,
      contains('canSubmitOwnProfileForReview() ||'),
      reason: 'la fonction doit etre branchee sur la mise a jour de users/',
    );

    // Les preferences de confidentialite restent au proprietaire : les lui
    // retirer serait une regression deguisee en durcissement, et elles
    // n'accordent plus aucune publication.
    final usersStart = rules.indexOf('function canUpdateOwnProfile()');
    final ownerWritable = rules.substring(
      usersStart,
      rules.indexOf('ownerCvUrlChangeIsSafe()', usersStart),
    );
    expect(ownerWritable, contains('"profilePublic"'));
    expect(ownerWritable, contains('"allowMessages"'));
    expect(
      ownerWritable,
      isNot(contains('"profileSubmittedAt"')),
      reason: 'la soumission a sa propre porte, hors de ce chemin',
    );

    // La projection : le refus precede toute construction, et la branche
    // mineur garde sa propre porte, plus forte.
    expect(projection, contains('function hasSubmittedProfileForReview('));
    expect(projection, contains('if (!hasSubmittedProfileForReview(source)) return null;'));
    expect(
      projection.indexOf('hasSubmittedProfileForReview(source)) return null;'),
      lessThan(projection.indexOf('for (const field of DIRECTORY_FIELDS)')),
      reason: 'rien ne doit etre construit avant le refus',
    );

    // Le client : le seul geste qui declenche la publication.
    expect(repository, contains('submitProfileForReview('));
    expect(repository, contains("'profileSubmittedAt': FieldValue.serverTimestamp()"));
  });
}
