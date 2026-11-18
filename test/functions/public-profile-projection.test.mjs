import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import test from 'node:test';

const require = createRequire(import.meta.url);
const {
  buildPublicProfileProjection,
  publicProfileChanged,
  requiresMinorProtection,
} = require('../../functions/lib/public_profile_projection.js');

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
  const neuf = {nom: 'Joueur neuf', role: 'joueur', profilePublic: true};
  assert.equal(buildPublicProfileProjection('new-1', neuf, false), null);

  // Demander la visibilite ne l'accorde pas. profilePublic reste une
  // preference ecrite par l'ecran de reglages, et la soumission est la porte.
  assert.equal(
    buildPublicProfileProjection('new-2', {...neuf, allowMessages: true}, false),
    null,
  );

  // Un dossier refuse a ete decide, et decide contre.
  assert.equal(
    buildPublicProfileProjection(
      'new-3', {...neuf, profileVerificationStatus: 'rejected'}, false,
    ),
    null,
  );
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
  assert.ok(buildPublicProfileProjection(
    'ok-4', {...base, profileVerificationStatus: 'pending'}, false,
  ));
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
