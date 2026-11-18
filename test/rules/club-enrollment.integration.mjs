import assert from 'node:assert/strict';
import {createRequire} from 'node:module';
import {mock} from 'node:test';

const require = createRequire(import.meta.url);

/**
 * Enrolement par un club, de bout en bout, contre l'emulateur.
 *
 * Les tests unitaires couvrent la canonisation des faits et la lecture de
 * l'habilitation. Ce qu'ils ne peuvent pas couvrir est le chemin complet :
 * l'habilitation opposee a un club qui ne l'a pas, la creation du compte par
 * le meme coeur que l'administration, la confirmation qui fait entrer les
 * faits dans le profil, et la cloture unilaterale par le joueur.
 *
 * C'est aussi le seul endroit qui verifie que l'extraction du coeur de
 * provisionnement n'a rien casse pour l'enrolement : les deux appelants
 * passent desormais par la meme fonction.
 */
export async function checkClubEnrollment(check) {
  if (!process.env.FIRESTORE_EMULATOR_HOST) {
    throw new Error('Emulator required');
  }

  const {db, auth} = require('../../functions/lib/firebase.js');
  const {
    enrollClubPlayer,
    confirmClubLink,
    endClubLink,
  } = require('../../functions/lib/club_links.js');
  const email = require('../../functions/lib/email_delivery.js');

  const CLUB = 'integration_club_1';
  const NAKED_CLUB = 'integration_club_sans_droit';
  const PLAYER_EMAIL = 'nouveau.joueur@example.invalid';

  const future = new Date(Date.now() + 180 * 24 * 60 * 60 * 1000);
  const createdUid = 'integration_player_created';

  const stubs = [
    // L'adresse est inconnue : c'est la precondition de l'enrolement, qui
    // refuse de toucher au compte d'un joueur deja inscrit.
    mock.method(auth, 'getUserByEmail', async () => {
      const error = new Error('no user');
      error.code = 'auth/user-not-found';
      throw error;
    }),
    mock.method(auth, 'createUser', async () => ({
      uid: createdUid,
      email: PLAYER_EMAIL,
      displayName: 'Nouveau Joueur',
      emailVerified: false,
      disabled: false,
      customClaims: null,
    })),
    mock.method(auth, 'getUser', async () => ({
      uid: createdUid,
      email: PLAYER_EMAIL,
      displayName: 'Nouveau Joueur',
      emailVerified: true,
      disabled: false,
      customClaims: null,
    })),
    mock.method(auth, 'updateUser', async () => ({
      uid: createdUid,
      email: PLAYER_EMAIL,
      displayName: 'Nouveau Joueur',
      emailVerified: true,
      disabled: false,
      customClaims: null,
    })),
    mock.method(
      auth,
      'generatePasswordResetLink',
      async () => 'https://example.invalid/reset',
    ),
    mock.method(
      email,
      'sendAccountInviteEmail',
      async () => ({sent: false, reason: 'test'}),
    ),
  ];

  const adultBirthDate = new Date('1999-05-20T00:00:00Z').toISOString();

  try {
    await db.collection('users').doc(CLUB).set({
      uid: CLUB,
      nom: 'AS Integration',
      nomClub: 'AS Integration',
      role: 'club',
      authDisabled: false,
      clubEnrollment: {
        grantedAt: new Date(),
        grantedBy: 'admin_operator_1',
        agreementRef: 'ACCORD-INT-001',
        validUntil: future,
      },
    });
    await db.collection('users').doc(NAKED_CLUB).set({
      uid: NAKED_CLUB,
      nom: 'Club sans accord',
      role: 'club',
      authDisabled: false,
    });

    const enrollRequest = (callerUid) => ({
      auth: {uid: callerUid, token: {}},
      data: {
        email: PLAYER_EMAIL,
        nom: 'Nouveau Joueur',
        birthDate: adultBirthDate,
        declaredFacts: {positionCodes: ['ST'], nationalities: ['ML']},
      },
    });

    // L'habilitation est la porte, et le role ne l'ouvre pas.
    await check('un club sans habilitation ne declare personne', 'deny', () =>
      enrollClubPlayer.run(enrollRequest(NAKED_CLUB)));

    let linkId = null;
    await check('un club habilite declare un joueur', 'allow', async () => {
      const result = await enrollClubPlayer.run(enrollRequest(CLUB));
      linkId = result.data.linkId;
      assert.equal(result.data.uid, createdUid);
      assert.equal(result.data.status, 'declared');

      const link = await db.collection('player_club_links').doc(linkId).get();
      assert.equal(link.data().clubUid, CLUB);
      assert.equal(link.data().playerUid, createdUid);
      // La reference de l'accord suit la declaration : c'est elle qui rendra
      // la cascade de revocation possible.
      assert.equal(link.data().declaredUnderAgreementRef, 'ACCORD-INT-001');

      // Le compte est cree par le meme coeur que l'administration, donc il
      // porte la meme provenance, avec le club comme acteur.
      const player = await db.collection('users').doc(createdUid).get();
      assert.equal(player.data().role, 'joueur');
      assert.equal(player.data().createdByAdmin, true);
      assert.deepEqual(player.data().provisionedBy, {
        uid: CLUB,
        kind: 'club',
      });

      // Rien n'est publie a ce stade : le joueur n'a pas confirme.
      assert.equal(player.data().profileSubmittedAt ?? null, null);
      assert.equal(
        (await db.collection('public_profiles').doc(createdUid).get()).exists,
        false,
      );
    });

    // Le club ne confirme pas a la place du joueur.
    await check('le club confirme a la place du joueur', 'deny', () =>
      confirmClubLink.run({auth: {uid: CLUB, token: {}}, data: {linkId}}));

    await check('le joueur confirme et corrige', 'allow', async () => {
      await confirmClubLink.run({
        auth: {uid: createdUid, token: {}},
        data: {linkId, corrections: {positionCodes: ['AM']}},
      });

      const player = (await db.collection('users').doc(createdUid).get()).data();
      // La correction du joueur prime sur la declaration du club.
      assert.deepEqual(player.positionCodes, ['AM']);
      assert.deepEqual(player.nationalities, ['ML']);
      // Le nom du club vient du club declarant, jamais de sa declaration.
      assert.equal(player.currentClubName, 'AS Integration');
      assert.equal(player.clubAffiliation.clubUid, CLUB);
      // Confirmer vaut soumission : sans cela la fiche ne se publierait
      // jamais, la projection refusant un profil non soumis.
      assert.ok(player.profileSubmittedAt != null);
    });

    await check('le joueur clot seul son rattachement', 'allow', async () => {
      await endClubLink.run({
        auth: {uid: createdUid, token: {}},
        data: {linkId},
      });

      const link = (
        await db.collection('player_club_links').doc(linkId).get()
      ).data();
      assert.equal(link.status, 'ended');

      const player = (await db.collection('users').doc(createdUid).get()).data();
      // Le club courant disparait, les faits sportifs restent au joueur : son
      // poste ne change pas parce qu'il a quitte un club.
      assert.equal(player.currentClubName ?? null, null);
      assert.equal(player.clubAffiliation ?? null, null);
      assert.deepEqual(player.positionCodes, ['AM']);
    });

    // Attendu en 'allow' avec l'erreur verifiee a la main, et non en 'deny' :
    // assertFails n'accepte qu'un refus de permission, alors qu'un
    // rattachement clos est une precondition non remplie. Confondre les deux
    // ferait passer ce test pour la mauvaise raison.
    await check('un rattachement clos ne se reconfirme pas', 'allow', async () => {
      await assert.rejects(
        confirmClubLink.run({
          auth: {uid: createdUid, token: {}},
          data: {linkId},
        }),
        (error) => {
          assert.equal(error.code, 'failed-precondition');
          return true;
        },
      );
    });
  } finally {
    for (const stub of stubs) stub.mock.restore();
  }
}
