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
    contestClubLink,
    respondToClubVideo,
  } = require('../../functions/lib/club_links.js');
  const {
    setClubEnrollmentRight,
    revokeClubEnrollment,
  } = require('../../functions/lib/admin_account_actions.js');
  const {updateManagedAccountProfile} =
    require('../../functions/lib/admin_account_actions.js');
  const {syncPublicProfile} =
    require('../../functions/lib/public_profile_projection.js');
  const email = require('../../functions/lib/email_delivery.js');

  const CLUB = 'integration_club_1';
  const NAKED_CLUB = 'integration_club_sans_droit';
  const PLAYER_EMAIL = 'nouveau.joueur@example.invalid';

  const future = new Date(Date.now() + 180 * 24 * 60 * 60 * 1000);
  let createdUid;

  const stubs = [
    // L'adresse est inconnue : c'est la precondition de l'enrolement, qui
    // refuse de toucher au compte d'un joueur deja inscrit.
    mock.method(auth, 'getUserByEmail', async () => {
      const error = new Error('no user');
      error.code = 'auth/user-not-found';
      throw error;
    }),
    mock.method(auth, 'createUser', async data => {
      createdUid = data.uid;
      return {...data, customClaims: null};
    }),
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
      // Un adulte declare par un club, pas encore certifie, attend desormais
      // la decision d'un administrateur avant publication : confirmClubLink
      // pose profileVerificationStatus: "pending" au lieu de laisser la
      // soumission seule suffire. Le compte reste "managed" (createdByAdmin
      // est true, voir plus haut) donc updateManagedAccountProfile l'accepte
      // par assertManagedTarget(), sans meme passer par
      // canReviewSubmittedAccount() -- c'est hasSubmittedProfileForReview()
      // qui referme la publication tant que le statut reste "pending".
      assert.equal(player.profileVerificationStatus, 'pending');
      await syncPublicProfile(createdUid);
      // Un dossier en attente de certification n'est plus un document
      // absent (voir withheldProjection() dans
      // functions/src/public_profile_projection.ts) : il porte un tombstone
      // minimal avec la raison, et ce tombstone n'a pas de champ factuel.
      const pendingProjection =
        (await db.collection('public_profiles').doc(createdUid).get());
      assert.equal(
        pendingProjection.exists,
        true,
        'un dossier en attente de certification porte un tombstone, pas une absence',
      );
      assert.equal(pendingProjection.get('profileState'), 'withheld');
      assert.equal(pendingProjection.get('profileWithholdReason'), 'pending_review');
      assert.equal(pendingProjection.get('positionCodes'), undefined);

      await updateManagedAccountProfile.run({
        auth: {uid: 'admin_operator_1', token: {admin: true}},
        data: {
          uid: createdUid,
          patch: {profileVerified: true, profileVerificationStatus: 'verified'},
        },
      });
      await syncPublicProfile(createdUid);
      const publishedProjection =
        (await db.collection('public_profiles').doc(createdUid).get());
      assert.equal(
        publishedProjection.exists,
        true,
        'la certification admin doit debloquer la publication',
      );
      assert.equal(
        publishedProjection.get('profileState'),
        'published',
        'la certification admin doit publier, pas seulement exister',
      );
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

    /* ---------------- Cascade de revocation ---------------- */

    const adminRequest = (data) => ({
      auth: {uid: 'admin_operator_1', token: {admin: true}},
      data,
    });

    // Une seule porte pour retirer le droit. Deux chemins dont l'un oublie la
    // cascade est exactement ce que cette verification empeche de reintroduire.
    await check('setClubEnrollmentRight ne retire pas le droit', 'allow', async () => {
      await assert.rejects(
        setClubEnrollmentRight.run(
          adminRequest({uid: CLUB, granted: false}),
        ),
        (error) => {
          assert.equal(error.code, 'invalid-argument');
          assert.match(error.message, /revokeClubEnrollment/);
          return true;
        },
      );
    });

    const declaredUid = 'integration_player_declared';
    const confirmedUid = 'integration_player_confirmed';
    const contestedUid = 'integration_player_contested';

    await check('la revocation traite les trois etats differemment', 'allow', async () => {
      const links = db.collection('player_club_links');
      const base = {
        clubUid: CLUB,
        clubName: 'AS Integration',
        declaredAt: new Date(),
        declaredBy: CLUB,
        declaredUnderAgreementRef: 'ACCORD-INT-001',
      };
      await links.doc('revoke_declared').set({
        ...base, id: 'revoke_declared',
        playerUid: declaredUid, status: 'declared',
      });
      await links.doc('revoke_confirmed').set({
        ...base, id: 'revoke_confirmed',
        playerUid: confirmedUid, status: 'confirmed',
      });
      await links.doc('revoke_contested').set({
        ...base, id: 'revoke_contested',
        playerUid: contestedUid, status: 'contested',
      });
      await db.collection('users').doc(confirmedUid).set({
        uid: confirmedUid, role: 'joueur', authDisabled: false,
        currentClubName: 'AS Integration',
        clubAffiliation: {linkId: 'revoke_confirmed', clubUid: CLUB, status: 'confirmed'},
      });

      const result = await revokeClubEnrollment.run(
        adminRequest({uid: CLUB, reason: 'accord non renouvele'}),
      );

      assert.equal(result.data.cancelled, 1);
      assert.equal(result.data.flaggedForReview, 1);
      assert.equal(result.data.leftContested, 1);

      // Le droit est parti : le club ne declare plus personne.
      const club = (await db.collection('users').doc(CLUB).get()).data();
      assert.equal(club.clubEnrollment ?? null, null);
      assert.equal(club.clubEnrollmentRevokedReason, 'accord non renouvele');

      // Une declaration non confirmee n'a jamais commence.
      const declared = (await links.doc('revoke_declared').get()).data();
      assert.equal(declared.status, 'ended');
      assert.equal(declared.endedReason, 'club_enrollment_revoked');

      // Une affiliation confirmee n'est pas defaite : le joueur l'a acceptee,
      // et le lui retirer serait le punir d'une paperasse qui n'est pas la
      // sienne. Elle est signalee, et la fiche cesse d'etre presentee comme
      // adossee a un club habilite.
      const confirmed = (await links.doc('revoke_confirmed').get()).data();
      assert.equal(confirmed.status, 'confirmed');
      assert.equal(confirmed.reviewRequired, true);
      assert.equal(confirmed.reviewReason, 'club_enrollment_revoked');

      const player = (await db.collection('users').doc(confirmedUid).get()).data();
      assert.equal(player.currentClubName, 'AS Integration');
      assert.equal(player.clubAffiliation.provenanceRevoked, true);

      // Une contestation attendait deja l'administration.
      const contested = (await links.doc('revoke_contested').get()).data();
      assert.equal(contested.status, 'contested');
      assert.equal(contested.reviewRequired ?? null, null);
    });

    await check('un club revoque ne declare plus personne', 'deny', () =>
      enrollClubPlayer.run({
        auth: {uid: CLUB, token: {}},
        data: {
          email: 'apres.revocation@example.invalid',
          nom: 'Apres Revocation',
          birthDate: adultBirthDate,
        },
      }));

    // Relancer doit etre sans effet : une cascade interrompue se reprend, et
    // une cascade rejouee ne doit pas recompter ni reecrire.
    await check('la revocation est idempotente', 'allow', async () => {
      const again = await revokeClubEnrollment.run(
        adminRequest({uid: CLUB, reason: 'relance'}),
      );
      assert.equal(again.data.cancelled, 1);
      assert.equal(again.data.cascadePending, false);
      assert.equal(again.data.flaggedForReview, 1);
      assert.equal(again.data.leftContested, 1);
    });

    /* ---------------- Renouvellement sans revocation ---------------- */

    // Un club reste habilite sans interruption, et l'administration lui
    // attribue une nouvelle reference d'accord (renouvellement) alors qu'une
    // declaration attend deja la confirmation du joueur. Rien d'indesirable
    // ne s'est produit : aucune revocation n'a jamais eu lieu. Comparer
    // l'ancienne et la nouvelle reference bloquerait cette confirmation pour
    // toujours, ce que ce test empeche de reintroduire.
    const RENEWAL_CLUB = 'integration_club_renouvelle';
    const RENEWAL_PLAYER = 'integration_player_renouvelle';
    await check(
      'un renouvellement sans revocation ne bloque pas une confirmation en attente',
      'allow',
      async () => {
        await db.collection('users').doc(RENEWAL_CLUB).set({
          uid: RENEWAL_CLUB,
          nom: 'AS Renouvellement',
          role: 'club',
          authDisabled: false,
          clubEnrollment: {
            grantedAt: new Date(),
            grantedBy: 'admin_operator_1',
            agreementRef: 'ACCORD-RENOUVELLEMENT-OLD',
            validUntil: future,
          },
        });
        await db.collection('users').doc(RENEWAL_PLAYER).set({
          uid: RENEWAL_PLAYER, role: 'joueur', authDisabled: false,
        });
        const linkId = 'renewal_declared_link';
        await db.collection('player_club_links').doc(linkId).set({
          clubUid: RENEWAL_CLUB, clubName: 'AS Renouvellement',
          playerUid: RENEWAL_PLAYER, status: 'declared',
          declaredAt: new Date(), declaredBy: RENEWAL_CLUB,
          declaredUnderAgreementRef: 'ACCORD-RENOUVELLEMENT-OLD',
          declaredFacts: {positionCodes: ['ST']},
        });

        // Renouvellement : le droit reste actif sans interruption, mais sa
        // reference change. setClubEnrollmentRight l'autorise sans passer
        // par revokeClubEnrollment puisque le club n'a jamais ete retire.
        await setClubEnrollmentRight.run(adminRequest({
          uid: RENEWAL_CLUB, granted: true,
          agreementRef: 'ACCORD-RENOUVELLEMENT-NEW',
          validUntil: future.toISOString(),
        }));

        await confirmClubLink.run({
          auth: {uid: RENEWAL_PLAYER, token: {}},
          data: {linkId},
        });

        const link = (
          await db.collection('player_club_links').doc(linkId).get()
        ).data();
        assert.equal(link.status, 'confirmed');
      },
    );

    /* ---------------- Proprietaire du geste, pas seulement du droit ---------------- */

    // Les deux callables ci-dessous n'agissent que pour le joueur concerne.
    // Sans ce test, une regression de la verification d'uid ne serait
    // detectee par aucune suite existante.
    const THIRD_PARTY = 'integration_third_party';
    await db.collection('users').doc(THIRD_PARTY).set({
      uid: THIRD_PARTY, role: 'joueur', authDisabled: false,
    });

    await check(
      'un tiers ne conteste pas le rattachement d\'un autre joueur',
      'allow',
      async () => {
        const otherPlayerUid = 'integration_player_contest_owner';
        await db.collection('users').doc(otherPlayerUid).set({
          uid: otherPlayerUid, role: 'joueur', authDisabled: false,
        });
        const linkId = 'contest_ownership_link';
        await db.collection('player_club_links').doc(linkId).set({
          clubUid: CLUB, clubName: 'AS Integration',
          playerUid: otherPlayerUid, status: 'declared',
          declaredAt: new Date(), declaredBy: CLUB,
          declaredFacts: {},
        });

        await assert.rejects(
          contestClubLink.run({
            auth: {uid: THIRD_PARTY, token: {}},
            data: {linkId, reason: 'Pas mon rattachement'},
          }),
          (error) => {
            assert.equal(error.code, 'permission-denied');
            return true;
          },
        );

        const link = (
          await db.collection('player_club_links').doc(linkId).get()
        ).data();
        assert.equal(link.status, 'declared');
      },
    );

    await check(
      'un tiers ne repond pas au consentement video d\'un autre joueur',
      'allow',
      async () => {
        const otherPlayerUid = 'integration_player_video_owner';
        await db.collection('users').doc(otherPlayerUid).set({
          uid: otherPlayerUid, role: 'joueur', authDisabled: false,
        });
        const videoId = 'contest_ownership_video';
        await db.collection('videos').doc(videoId).set({
          uid: otherPlayerUid, playerUid: otherPlayerUid,
          playerConsentRequired: true, status: 'under_review',
        });

        await assert.rejects(
          respondToClubVideo.run({
            auth: {uid: THIRD_PARTY, token: {}},
            data: {videoId, accepted: true},
          }),
          (error) => {
            assert.equal(error.code, 'permission-denied');
            return true;
          },
        );

        const video = (await db.collection('videos').doc(videoId).get()).data();
        assert.equal(video.playerConsentDecision ?? null, null);
      },
    );
  } finally {
    for (const stub of stubs) stub.mock.restore();
  }
}
