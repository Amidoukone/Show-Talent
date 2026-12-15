import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import test from 'node:test';

const require = createRequire(import.meta.url);
const {
  buildPublicProfileProjection,
  projectionIsCurrent,
  publicProfileChanged,
  requiresMinorProtection,
  shouldGrandfatherSubmission,
} = require('../../functions/lib/public_profile_projection.js');

test('projection comparison accepts only a server timestamp as extra metadata', () => {
  const {Timestamp} = createRequire(require.resolve('../../functions/lib/firebase.js'))('firebase-admin/firestore');
  const expected = {uid: 'p', profileState: 'published', stats: {goals: 2}};
  const stored = {...expected, updatedAt: Timestamp.now()};
  assert.equal(projectionIsCurrent(stored, expected), true);
  assert.equal(projectionIsCurrent({...stored, email: 'private'}, expected), false);
  assert.equal(projectionIsCurrent({...stored, stats: {goals: 3}}, expected), false);
  assert.equal(projectionIsCurrent({...stored, updatedAt: 'invalid'}, expected), false);
  assert.equal(projectionIsCurrent(undefined, null), true);
  assert.equal(projectionIsCurrent(undefined, expected), false);
  assert.equal(projectionIsCurrent(stored, null), false);
});

test('a historical migration cannot submit a managed or archived player', () => {
  for (const flags of [{isManagedProfile: true}, {managedPlayerArchived: true}]) {
    assert.equal(shouldGrandfatherSubmission(flags, new Date()), false);
    assert.equal(buildPublicProfileProjection('p', {...flags, profileVerified: true}), null);
  }
});

test('erasure takes precedence over prior publication and approval', () => {
  for (const minor of [false, true]) {
    const player = {role: 'joueur', nom: 'Test', profilePublic: true,
      profileVerified: true, minorProfileApproved: minor, profileSubmittedAt: new Date()};
    assert.equal(buildPublicProfileProjection('p', player, minor).profileState, 'published');
    assert.equal(buildPublicProfileProjection('p', {...player, accountErasurePending: true}, minor), null);
  }
});

test('minor birth dates cannot produce any public directory projection', () => {
  const profile = {
    nom: 'Joueur mineur', role: 'joueur', profilePublic: true,
    allowMessages: true, city: 'Bamako', photoProfil: 'photo.jpg',
  };
  const birthdayToday = new Date();
  birthdayToday.setUTCFullYear(birthdayToday.getUTCFullYear() - 17);

  assert.equal(requiresMinorProtection(birthdayToday), true);
  assert.equal(buildPublicProfileProjection('minor-1', profile, true), null);
  assert.equal(requiresMinorProtection('not-a-date'), true);
  assert.equal(requiresMinorProtection(undefined), false);
});

test('approved minor projection is football-only and cannot be messaged', () => {
  const profile = buildPublicProfileProjection('minor-2', {
    nom: 'Joueur mineur', role: 'joueur', profilePublic: true,
    minorProfileApproved: true, isSearchable: true,
    allowMessages: true, photoProfil: 'private-photo.jpg',
    positionCodes: ['ST'], nationalities: ['ML'], birthYear: 2010,
    city: 'Bamako', bio: 'bio privee', cvUrl: 'gs://private/cv.pdf',
    passportPhotoUrl: 'gs://private/passport.jpg',
    videosPubliees: ['video-1'],
  }, true);

  assert.equal(profile.isMinorProfile, true);
  assert.equal(profile.allowMessages, false);
  assert.equal(profile.isSearchable, true);
  assert.deepEqual(profile.positionCodes, ['ST']);
  for (const field of [
    'photoProfil', 'city', 'bio', 'cvUrl', 'passportPhotoUrl', 'videosPubliees',
  ]) assert.equal(field in profile, false, `${field} leaked`);
});

test('adult birth date remains eligible for the existing projection', () => {
  const birthday = new Date();
  birthday.setUTCFullYear(birthday.getUTCFullYear() - 18);
  assert.equal(requiresMinorProtection(birthday), false);
  assert.ok(buildPublicProfileProjection('adult-1', {
    nom: 'Joueur adulte', role: 'joueur', profileSubmittedAt: new Date(),
  }, false));
});

test('aucune projection avant soumission du dossier', () => {
  // Le cas que ce controle existe pour fermer : un compte cree, actif, jamais
  // soumis. Il etait projete par defaut, donc liste dans l'annuaire de
  // contact des sa creation. Inoffensif tant qu'un administrateur decidait de
  // chaque compte ; intenable des que des clubs enrolent leurs joueurs.
  //
  // Un profil adulte non publiable n'est plus un document absent : c'est un
  // tombstone qui porte la raison explicite (ni plus, ni moins), pour que le
  // tiers qui consulte le profil recoive un message clair plutot qu'un
  // "introuvable" generique. Voir withheldProjection() dans
  // public_profile_projection.ts.
  const neuf = {nom: 'Joueur neuf', role: 'joueur', profilePublic: true};
  const new1 = buildPublicProfileProjection('new-1', neuf, false);
  assert.equal(new1.profileState, 'withheld');
  assert.equal(new1.profileWithholdReason, 'not_submitted');

  // Demander la visibilite ne l'accorde pas. profilePublic reste une
  // preference ecrite par l'ecran de reglages, et la soumission est la porte.
  const new2 = buildPublicProfileProjection(
    'new-2', {...neuf, allowMessages: true}, false,
  );
  assert.equal(new2.profileState, 'withheld');
  assert.equal(new2.profileWithholdReason, 'not_submitted');

  // Un dossier refuse a ete decide, et decide contre.
  const new3 = buildPublicProfileProjection(
    'new-3', {...neuf, profileVerificationStatus: 'rejected'}, false,
  );
  assert.equal(new3.profileState, 'withheld');
  assert.equal(new3.profileWithholdReason, 'rejected');
});

test('trois etats valent soumission, et le troisieme est une transition', () => {
  const base = {nom: 'Joueur', role: 'joueur'};

  // Le chemin normal.
  assert.ok(buildPublicProfileProjection(
    'ok-1', {...base, profileSubmittedAt: new Date()}, false,
  ));

  // L'administration a tranche, ce qui vaut mieux qu'une soumission.
  assert.ok(buildPublicProfileProjection(
    'ok-2', {...base, profileVerified: true}, false,
  ));
  assert.ok(buildPublicProfileProjection(
    'ok-3', {...base, profileVerificationStatus: 'verified'}, false,
  ));

  // Tolerance de transition : l'etat dans lequel tombe un profil verifie que
  // son proprietaire vient de modifier. Ces comptes avaient soumis avant que
  // le champ existe, et les depublier au deploiement serait gratuit.
  const ok4 = buildPublicProfileProjection(
    'ok-4', {...base, profileVerificationStatus: 'pending'}, false,
  );
  assert.equal(ok4.profileState, 'withheld');
  assert.equal(ok4.profileWithholdReason, 'pending_review');

  const managed = buildPublicProfileProjection('managed', {
    ...base, profileSubmissionRequired: true, profileSubmittedAt: new Date(),
  });
  assert.equal(managed.profileState, 'withheld');
  assert.equal(managed.profileWithholdReason, 'not_submitted');
});

test('soumettre un dossier reveille la synchronisation', () => {
  // Sans cela la soumission n'aurait aucun effet visible : le declencheur ne
  // se reveille que lorsque publicProfileChanged repond vrai.
  const avant = {nom: 'Awa', role: 'joueur'};
  const apres = {...avant, profileSubmittedAt: new Date()};
  assert.equal(publicProfileChanged('player-9', avant, apres), true);
});

test('search index retains complete football terms after a long name and bio', () => {
  const profile = buildPublicProfileProjection('player-1', {
    nom: 'Alexandre Jean Baptiste Moussa Camara',
    role: 'joueur',
    position: 'Milieu offensif',
    city: 'Ouagadougou',
    country: 'Burkina Faso',
    currentClubName: 'Étoile Sportive de Ouagadougou',
    positionCodes: ['AM', 'CM', 'RW'],
    nationalities: ['BF', 'CI'],
    bio: Array.from({length: 50}, (_, i) => `performance${i}`).join(' '),
    isSearchable: true,
    profileSubmittedAt: new Date(),
  });

  assert.ok(profile);
  assert.ok(profile.searchPrefixes.length <= 200);
  for (const term of ['ouagadougou', 'milieu', 'ci']) {
    assert.ok(profile.searchPrefixes.includes(term), `Missing ${term}`);
  }
});

test('chat presence does not rewrite the public profile', () => {
  // Le dossier est soumis : sans cela les deux projections seraient nulles et
  // ce test comparerait deux absences, ce qui ne dit rien de la presence.
  const before = {
    nom: 'Awa', role: 'joueur', activeAt: 1, profileSubmittedAt: new Date(),
  };
  const after = {...before, activeAt: 2, activeConversationId: 'chat-1'};
  assert.equal(publicProfileChanged('player-1', before, after), false);
  assert.equal(publicProfileChanged('player-1', before, {...after, city: 'Bamako'}), true);
  assert.equal(publicProfileChanged('player-1', before, null), true);
});


const asTimestamp = (iso) => ({toDate: () => new Date(iso)});

test('une fiche publiee avant la porte le reste', () => {
  // Le cas de production : l application tourne, les comptes ont ete crees par
  // l administration, et aucun ne porte `profileSubmittedAt` puisque le champ
  // n existait pas. Sans ce rattrapage, le deploiement les depublie tous d un
  // coup -- hors annuaire, inconsultables, injoignables.
  const startedAt = new Date('2026-11-19T12:00:00Z');

  assert.equal(shouldGrandfatherSubmission({
    nom: 'Compte existant',
    role: 'joueur',
    dateInscription: asTimestamp('2026-10-01T09:00:00Z'),
  }, startedAt), true);

  // Un compte sans date d inscription lisible est ancien par construction :
  // les deux chemins de creation l ecrivent depuis toujours.
  assert.equal(shouldGrandfatherSubmission({role: 'club'}, startedAt), true);
});

test('le rattrapage ne redate pas une soumission reelle', () => {
  const startedAt = new Date('2026-11-19T12:00:00Z');
  assert.equal(shouldGrandfatherSubmission({
    profileSubmittedAt: asTimestamp('2026-11-18T08:00:00Z'),
  }, startedAt), false);
});

test('un dossier refuse reste dehors, il a ete decide contre', () => {
  const startedAt = new Date('2026-11-19T12:00:00Z');
  assert.equal(shouldGrandfatherSubmission({
    profileVerificationStatus: 'rejected',
    dateInscription: asTimestamp('2026-10-01T09:00:00Z'),
  }, startedAt), false);
});

test('la porte se referme derriere le rattrapage', () => {
  // Un joueur declare par un club apres ce passage attend sa confirmation :
  // c est tout l objet du lot, et le rattrapage ne doit pas le court-circuiter.
  const startedAt = new Date('2026-11-19T12:00:00Z');
  assert.equal(shouldGrandfatherSubmission({
    role: 'joueur',
    dateInscription: asTimestamp('2026-11-20T10:00:00Z'),
  }, startedAt), false);
});

test('rattraper la soumission republie exactement ce qui etait publie', () => {
  // Et rien de plus : un compte desactive ou inactif reste invisible, la
  // soumission etant evaluee apres ces deux controles.
  const base = {
    nom: 'Compte existant', role: 'joueur', profilePublic: true,
    dateInscription: asTimestamp('2026-10-01T09:00:00Z'),
  };

  const neverSubmitted = buildPublicProfileProjection('u1', base);
  assert.equal(neverSubmitted.profileState, 'withheld');
  assert.equal(neverSubmitted.profileWithholdReason, 'not_submitted');

  assert.ok(buildPublicProfileProjection('u1', {
    ...base, profileSubmittedAt: asTimestamp('2026-10-01T09:00:00Z'),
  }));

  const disabled = buildPublicProfileProjection('u1', {
    ...base,
    profileSubmittedAt: asTimestamp('2026-10-01T09:00:00Z'),
    authDisabled: true,
  });
  assert.equal(disabled.profileState, 'withheld');
  assert.equal(disabled.profileWithholdReason, 'account_disabled');

  const inactive = buildPublicProfileProjection('u1', {
    ...base,
    profileSubmittedAt: asTimestamp('2026-10-01T09:00:00Z'),
    estActif: false,
  });
  assert.equal(inactive.profileState, 'withheld');
  assert.equal(inactive.profileWithholdReason, 'account_disabled');
});


test('la provenance du club declarant est publiee, et son retrait aussi', () => {
  // Une declaration fausse doit etre attribuable publiquement : sans ce
  // champ, la fiche portait le nom du club sans dire qui l avait declare.
  const base = {
    nom: 'Moussa Diarra', role: 'joueur', profilePublic: true,
    profileSubmittedAt: new Date('2026-11-10T10:00:00Z'),
    currentClubName: 'AS Bamako',
    clubAffiliation: {
      linkId: 'link-1', clubUid: 'club-1', clubName: 'AS Bamako',
      status: 'confirmed',
    },
  };

  const publie = buildPublicProfileProjection('joueur-1', base);
  assert.equal(publie.clubAffiliation.clubUid, 'club-1');

  // Le retrait de l habilitation du club doit atteindre la fiche, donc
  // changer la projection, donc reveiller la synchronisation.
  const revoque = {
    ...base,
    clubAffiliation: {...base.clubAffiliation, provenanceRevoked: true},
  };
  assert.equal(
    buildPublicProfileProjection('joueur-1', revoque)
      .clubAffiliation.provenanceRevoked,
    true,
  );
  assert.equal(publicProfileChanged('joueur-1', base, revoque), true);

  // La fiche d un mineur reste reduite aux faits sportifs.
  const mineur = buildPublicProfileProjection('mineur-1', {
    nom: 'Jeune joueur', role: 'joueur', profilePublic: true,
    minorProfileApproved: true,
    clubAffiliation: base.clubAffiliation,
  }, true);
  assert.equal('clubAffiliation' in mineur, false);
});

test('emailVerified est projete sur le profil public adulte', () => {
  const verified = buildPublicProfileProjection('adult-v', {
    nom: 'Awa Traore', role: 'joueur', profilePublic: true,
    profileSubmittedAt: new Date(), emailVerified: true, profileVerified: true,
  }, false);
  assert.equal(verified.emailVerified, true);

  const unverified = buildPublicProfileProjection('adult-u', {
    nom: 'Awa Traore', role: 'joueur', profilePublic: true,
    profileSubmittedAt: new Date(), emailVerified: false, profileVerified: true,
  }, false);
  assert.equal(unverified.emailVerified, false);
});

test('un changement de raison de retrait seul reveille la synchronisation', () => {
  // pending -> rejected ne change aucun champ factuel, seulement le verdict.
  // Avant le tombstone, les deux etats produisaient la meme absence de
  // document et publicProfileChanged ne s'en apercevait pas forcement ; le
  // tombstone rend ce changement visible par construction, puisque
  // profileWithholdReason fait partie de l'objet compare.
  const base = {nom: 'Joueur', role: 'joueur'};
  const pending = {...base, profileVerificationStatus: 'pending'};
  const rejected = {...base, profileVerificationStatus: 'rejected'};
  assert.equal(publicProfileChanged('reason-switch', pending, rejected), true);

  const pendingProjection = buildPublicProfileProjection(
    'reason-switch', pending, false,
  );
  const rejectedProjection = buildPublicProfileProjection(
    'reason-switch', rejected, false,
  );
  assert.equal(pendingProjection.profileWithholdReason, 'pending_review');
  assert.equal(rejectedProjection.profileWithholdReason, 'rejected');
});

test('un profil publie porte profileState "published"', () => {
  const published = buildPublicProfileProjection('published-1', {
    nom: 'Joueur', role: 'joueur', profileSubmittedAt: new Date(),
  }, false);
  assert.equal(published.profileState, 'published');
});

test('publicProfileChanged detecte les modifications d un mineur approuve non soumis', () => {
  const before = {
    nom: 'Jeune Attaquant',
    role: 'joueur',
    isMinorProfile: true,
    minorProfileApproved: true,
    minorMediaConsentApproved: false,
    profilePublic: true,
    profileSubmissionRequired: true,
    positionCodes: ['ST'],
    currentClubLevel: 'academy',
  };
  const after = {
    ...before,
    positionCodes: ['ST', 'RW'],
    currentClubLevel: 'regional',
  };
  assert.equal(publicProfileChanged('minor-approved', before, after), true);
  const projected = buildPublicProfileProjection('minor-approved', after, true);
  assert.equal(projected.currentClubLevel, 'regional');
  assert.equal(projected.minorMediaConsentApproved, false);
});
