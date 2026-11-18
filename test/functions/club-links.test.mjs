import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const {
  LINK_STATUS,
  sanitizeDeclaredFacts,
} = require('../../functions/lib/club_links.js');

/// Ce que le club declare entre dans une zone de quarantaine, mais il entre
/// quand meme dans la base. Le canoniser ici est la seule barriere entre une
/// saisie rapide faite par un benevole de club et le profil d'un joueur.
test('seuls les faits connus du vocabulaire sont retenus', () => {
  const facts = sanitizeDeclaredFacts({
    positionCodes: ['ST', 'AM'],
    nationalities: ['ml', 'ci'],
    strongFoot: 'RIGHT',
    currentClubLevel: 'amateur',
    heightCm: 178.4,
    weightKg: 71.6,
  });

  assert.deepEqual(facts.positionCodes, ['ST', 'AM']);
  assert.deepEqual(facts.nationalities, ['ML', 'CI']);
  assert.equal(facts.strongFoot, 'right');
  assert.equal(facts.currentClubLevel, 'amateur');
  assert.equal(facts.heightCm, 178);
  assert.equal(facts.weightKg, 72);
});

test('un fait inconnu ou hors bornes est ecarte sans perdre le reste', () => {
  // Refuser la declaration entiere pour un champ illisible ferait perdre au
  // club les quinze autres qui etaient bons. Il corrige un champ, pas tout.
  const facts = sanitizeDeclaredFacts({
    positionCodes: ['ST', 'POSTE-INVENTE'],
    nationalities: ['Mali', 'ML'],
    strongFoot: 'des deux',
    heightCm: 15,
    weightKg: 900,
    poidsDeForme: 70,
  });

  assert.deepEqual(facts.positionCodes, ['ST']);
  assert.deepEqual(facts.nationalities, ['ML']);
  assert.equal('strongFoot' in facts, false);
  assert.equal('heightCm' in facts, false);
  assert.equal('weightKg' in facts, false);
  assert.equal('poidsDeForme' in facts, false);
});

test('le club ne declare pas le nom du club', () => {
  // Il est deduit du club declarant a la confirmation. Le laisser declarer
  // librement permettrait a un club de rattacher un joueur a un autre club
  // que lui, ce qui est precisement le litige que ce lot doit eviter.
  const facts = sanitizeDeclaredFacts({
    currentClubName: 'Un autre club',
    clubAffiliation: {clubUid: 'autre-club'},
    positionCodes: ['GK'],
  });

  assert.equal('currentClubName' in facts, false);
  assert.equal('clubAffiliation' in facts, false);
  assert.deepEqual(facts.positionCodes, ['GK']);
});

test('aucun champ sensible ne passe par la declaration', () => {
  // La porte la plus tentante : glisser une verification, un role ou une
  // visibilite dans une charge utile par ailleurs legitime.
  const facts = sanitizeDeclaredFacts({
    positionCodes: ['CM'],
    role: 'admin',
    profileVerified: true,
    profileVerificationStatus: 'verified',
    profilePublic: true,
    profileSubmittedAt: new Date(),
    membership: {tier: 'adfoot'},
    clubEnrollment: {agreementRef: 'X'},
    isMinorProfile: false,
    minorProfileApproved: true,
  });

  assert.deepEqual(Object.keys(facts), ['positionCodes']);
});

test('une charge utile vide ou absurde donne une declaration vide', () => {
  for (const raw of [null, undefined, 42, 'texte', [], {}]) {
    assert.deepEqual(sanitizeDeclaredFacts(raw), {});
  }
});

test('les quatre etats du rattachement sont nommes', () => {
  assert.deepEqual(Object.values(LINK_STATUS), [
    'declared',
    'confirmed',
    'contested',
    'ended',
  ]);
});
