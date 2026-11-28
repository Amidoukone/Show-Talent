import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const {
  ENROLLER_ROLE,
  MAX_ENROLLMENT_VALIDITY_MS,
  readClubEnrollmentRight,
} = require('../../functions/lib/club_enrollment.js');

const NOW = new Date('2026-11-18T12:00:00Z');

function futureTimestamp(days) {
  return new Date(NOW.getTime() + days * 24 * 60 * 60 * 1000);
}

/// L'habilitation est l'etat qui autorise un club a declarer des joueurs. Tout
/// le lot L4 passe par cette lecture, donc elle doit se tromper dans le sens
/// sur : un document a moitie ecrit ne vaut pas autorisation.
test('un club sans habilitation n autorise rien', () => {
  for (const userData of [null, undefined, {}, {role: 'club'}]) {
    const state = readClubEnrollmentRight(userData, NOW);
    assert.equal(state.granted, false);
    assert.equal(state.active, false);
    assert.equal(state.expired, false);
    assert.equal(state.agreementRef, null);
    assert.equal(state.validUntil, null);
  }
});

test('une habilitation en cours autorise, et porte sa reference', () => {
  const validUntil = futureTimestamp(180);
  const state = readClubEnrollmentRight({
    role: 'club',
    clubEnrollment: {
      grantedAt: NOW,
      grantedBy: 'admin-1',
      agreementRef: 'ACCORD-2026-011',
      validUntil,
    },
  }, NOW);

  assert.equal(state.granted, true);
  assert.equal(state.active, true);
  assert.equal(state.expired, false);
  assert.equal(state.agreementRef, 'ACCORD-2026-011');
  assert.equal(state.validUntil.getTime(), validUntil.getTime());
});

test('une habilitation echue est accordee mais inactive', () => {
  // La distinction compte : « pas habilite » demande un accord signe,
  // « expire » demande un renouvellement. Les confondre fait perdre du temps
  // a l'administration comme au club.
  const state = readClubEnrollmentRight({
    role: 'club',
    clubEnrollment: {
      agreementRef: 'ACCORD-2025-003',
      validUntil: new Date(NOW.getTime() - 1000),
    },
  }, NOW);

  assert.equal(state.granted, true);
  assert.equal(state.expired, true);
  assert.equal(state.active, false);
  assert.equal(state.agreementRef, 'ACCORD-2025-003');
});

test('une habilitation sans terme lisible ne vaut pas autorisation', () => {
  // Un droit sans date est un droit que personne ne revisite, et un document a
  // moitie ecrit ne doit pas se lire comme un oui.
  for (const validUntil of [null, undefined, '', 'bientot', {}, NaN]) {
    const state = readClubEnrollmentRight({
      role: 'club',
      clubEnrollment: {agreementRef: 'ACCORD-X', validUntil},
    }, NOW);
    assert.equal(state.granted, true);
    assert.equal(state.active, false, `autorise a tort avec ${String(validUntil)}`);
  }
});

test('les horodatages Firestore comme les dates sont acceptes', () => {
  // Le portail lit des Timestamp, les tests ecrivent des Date, un import peut
  // poser une chaine ISO. Les trois doivent donner le meme verdict.
  const validUntil = futureTimestamp(30);
  const shapes = [
    validUntil,
    {toDate: () => validUntil},
    validUntil.toISOString(),
    validUntil.getTime(),
  ];

  for (const shape of shapes) {
    const state = readClubEnrollmentRight({
      role: 'club',
      clubEnrollment: {agreementRef: 'ACCORD-Y', validUntil: shape},
    }, NOW);
    assert.equal(state.active, true, `forme refusee : ${typeof shape}`);
    assert.equal(state.validUntil.getTime(), validUntil.getTime());
  }
});

test('une reference d accord vide ne compte pas comme une reference', () => {
  const state = readClubEnrollmentRight({
    role: 'club',
    clubEnrollment: {agreementRef: '', validUntil: futureTimestamp(10)},
  }, NOW);

  assert.equal(state.active, true);
  assert.equal(state.agreementRef, null);
});

test('l habilitation ne concerne que le role club, et plafonne a cinq ans', () => {
  assert.equal(ENROLLER_ROLE, 'club');
  assert.equal(MAX_ENROLLMENT_VALIDITY_MS, 5 * 365 * 24 * 60 * 60 * 1000);
});

test('l abonnement et l habilitation ne se lisent pas l un pour l autre', () => {
  // Les deux habilitations sont separees par decision : l'enrolement ne
  // s'achete pas. Un club abonne mais non habilite ne declare personne, et un
  // club habilite sans abonnement declare son effectif.
  const abonneSansHabilitation = readClubEnrollmentRight({
    role: 'club',
    membership: {tier: 'external', validUntil: futureTimestamp(365)},
  }, NOW);
  assert.equal(abonneSansHabilitation.active, false);

  const habiliteSansAbonnement = readClubEnrollmentRight({
    role: 'club',
    clubEnrollment: {agreementRef: 'ACCORD-Z', validUntil: futureTimestamp(365)},
  }, NOW);
  assert.equal(habiliteSansAbonnement.active, true);
});
