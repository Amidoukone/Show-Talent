import assert from 'node:assert/strict';
import {createRequire} from 'node:module';

const require = createRequire(import.meta.url);

/**
 * Joueurs geres, de bout en bout, contre l'emulateur.
 *
 * Couvre ce qu'aucun test unitaire ne peut couvrir : le plafond contractuel
 * oppose reellement a une declaration, la quarantaine qui tient jusqu'a la
 * decision d'un administrateur, et l'accord parental exige pour un mineur
 * gere -- exactement comme pour tout autre mineur enrole par un club,
 * jamais une case cochee dans la declaration elle-meme.
 */
export async function checkManagedPlayers(check) {
  if (!process.env.FIRESTORE_EMULATOR_HOST) {
    throw new Error('Emulator required');
  }

  const {db} = require('../../functions/lib/firebase.js');
  const {
    declareManagedPlayer,
    submitManagedPlayerDeclaration,
    reviewManagedPlayerDeclaration,
    archiveManagedPlayer,
  } = require('../../functions/lib/managed_players.js');

  const CLUB = 'integration_academy_1';
  const OTHER_CLUB = 'integration_academy_2';
  const future = new Date(Date.now() + 180 * 24 * 60 * 60 * 1000);
  const adultBirthDate = new Date('1999-05-20T00:00:00Z').toISOString();
  const minorBirthDate = new Date('2012-05-20T00:00:00Z').toISOString();

  await db.collection('users').doc(CLUB).set({
    uid: CLUB, nom: 'Academie Integration', nomClub: 'Academie Integration',
    role: 'club', authDisabled: false,
    clubEnrollment: {
      grantedAt: new Date(), grantedBy: 'admin_operator_1',
      agreementRef: 'ACCORD-ACADEMIE-001', validUntil: future,
      managedPlayerLimit: 1,
    },
  });
  await db.collection('users').doc(OTHER_CLUB).set({
    uid: OTHER_CLUB, nom: 'Academie plafond mineur', role: 'club',
    authDisabled: false,
    clubEnrollment: {
      grantedAt: new Date(), grantedBy: 'admin_operator_1',
      agreementRef: 'ACCORD-ACADEMIE-002', validUntil: future,
      managedPlayerLimit: 5,
    },
  });

  const declareRequest = (callerUid, birthDate, facts) => ({
    auth: {uid: callerUid, token: {}},
    data: {
      nom: 'Jeune Talent', birthDate,
      declaredFacts: facts ?? {positionCodes: ['ST'], nationalities: ['ML']},
    },
  });

  // Une academie sans plafond contractuel ne declare personne, meme
  // habilitee a enroler par ailleurs.
  await check('une structure sans plafond ne declare aucun joueur gere', 'deny', async () => {
    await db.collection('users').doc('integration_academy_no_limit').set({
      uid: 'integration_academy_no_limit', nom: 'Academie sans plafond',
      role: 'club', authDisabled: false,
      clubEnrollment: {
        grantedAt: new Date(), grantedBy: 'admin_operator_1',
        agreementRef: 'ACCORD-SANS-PLAFOND', validUntil: future,
      },
    });
    await declareManagedPlayer.run(
      declareRequest('integration_academy_no_limit', adultBirthDate));
  });

  let adultUid;
  let adultDeclarationId;
  await check('une structure habilitee declare un joueur gere adulte', 'allow', async () => {
    const result = await declareManagedPlayer.run(declareRequest(CLUB, adultBirthDate));
    adultUid = result.data.managedPlayerUid;
    adultDeclarationId = result.data.declarationId;
    assert.equal(result.data.status, 'pending_review');

    const player = await db.collection('users').doc(adultUid).get();
    assert.equal(player.get('isManagedProfile'), true);
    assert.equal(player.get('managedByClubUid'), CLUB);
    assert.equal(player.get('createdByAdmin'), true);
    assert.equal(player.get('isMinorProfile'), false);
    assert.equal(player.get('profileSubmittedAt') ?? null, null);
    assert.equal(player.get('futureAuthClaimUid'), null);

    const declaration = await db.collection('managed_player_declarations')
      .doc(adultDeclarationId).get();
    assert.equal(declaration.get('status'), 'pending_review');
    assert.deepEqual(declaration.get('declaredFacts').positionCodes, ['ST']);
  });

  // 'allow' avec l'erreur verifiee a la main : assertFails n'accepte qu'un
  // refus de permission Firestore, alors qu'un plafond atteint est une
  // precondition (resource-exhausted). Meme choix que club-enrollment.
  await check('le plafond atteint refuse une seconde declaration', 'allow', () =>
    assert.rejects(
      declareManagedPlayer.run(declareRequest(CLUB, adultBirthDate)),
      (error) => {
        assert.equal(error.code, 'resource-exhausted');
        return true;
      },
    ));

  await check('un administrateur refuse une declaration', 'allow', async () => {
    await reviewManagedPlayerDeclaration.run({
      auth: {uid: 'admin_operator_1', token: {admin: true}},
      data: {
        declarationId: adultDeclarationId, decision: 'reject',
        rejectionReason: 'Dossier incomplet',
      },
    });
    const declaration = await db.collection('managed_player_declarations')
      .doc(adultDeclarationId).get();
    assert.equal(declaration.get('status'), 'rejected');
    const player = await db.collection('users').doc(adultUid).get();
    assert.equal(player.get('profileVerificationStatus'), 'rejected');
  });

  await check('la structure corrige apres un refus', 'allow', async () => {
    const result = await submitManagedPlayerDeclaration.run({
      auth: {uid: CLUB, token: {}},
      data: {
        playerUid: adultUid,
        declaredFacts: {positionCodes: ['AM'], nationalities: ['ML']},
      },
    });
    adultDeclarationId = result.data.declarationId;
    assert.equal(result.data.status, 'pending_review');
  });

  await check(
    'une structure tierce ne corrige pas un joueur qu elle ne gere pas',
    'deny',
    () => submitManagedPlayerDeclaration.run({
      auth: {uid: OTHER_CLUB, token: {}},
      data: {playerUid: adultUid, declaredFacts: {positionCodes: ['GK']}},
    }),
  );

  await check(
    'un administrateur approuve la correction : le joueur devient decouvrable',
    'allow',
    async () => {
      await reviewManagedPlayerDeclaration.run({
        auth: {uid: 'admin_operator_1', token: {admin: true}},
        data: {declarationId: adultDeclarationId, decision: 'approve'},
      });
      const player = await db.collection('users').doc(adultUid).get();
      assert.deepEqual(player.get('positionCodes'), ['AM']);
      assert.equal(player.get('profileSubmissionRequired'), false);
      assert.ok(player.get('profileSubmittedAt') != null);
      assert.equal(player.get('profileVerificationStatus'), 'unverified');
    },
  );

  // Reproduit le bug trouve a la relecture : sans readProfileAccess /
  // writeProfileAccess dans archiveManagedPlayer, une video deja publiee
  // restait visible indefiniment, rien d'autre ne la retouchant jamais une
  // fois le profil de son sujet desactive.
  await db.collection('videos').doc('integration-managed-video-1').set({
    uid: adultUid, playerUid: adultUid, status: 'ready',
    publicFeedVisible: true,
  });

  await check('la structure libere la place en mettant fin a la gestion', 'allow', async () => {
    await archiveManagedPlayer.run({
      auth: {uid: CLUB, token: {}},
      data: {playerUid: adultUid},
    });
    const player = await db.collection('users').doc(adultUid).get();
    assert.equal(player.get('managedPlayerArchived'), true);
    assert.equal(player.get('authDisabled'), true);
    assert.equal(player.get('estActif'), false);

    const video = await db.collection('videos')
      .doc('integration-managed-video-1').get();
    assert.equal(
      video.get('publicFeedVisible'),
      false,
      'une video du joueur archive doit sortir du fil public',
    );
  });

  await check('le plafond libere accepte une nouvelle declaration', 'allow', () =>
    declareManagedPlayer.run(declareRequest(CLUB, adultBirthDate)));

  let minorUid;
  let minorDeclarationId;
  await check('une structure declare un joueur gere mineur', 'allow', async () => {
    const result = await declareManagedPlayer.run(
      declareRequest(OTHER_CLUB, minorBirthDate, {positionCodes: ['GK']}));
    minorUid = result.data.managedPlayerUid;
    minorDeclarationId = result.data.declarationId;
    const player = await db.collection('users').doc(minorUid).get();
    assert.equal(player.get('isMinorProfile'), true);
    assert.equal(player.get('minorProfileApproved'), false);
    assert.equal(player.get('authDisabled'), true);
  });

  await check('approuver un mineur gere sans accord parental est refuse', 'allow', () =>
    assert.rejects(
      reviewManagedPlayerDeclaration.run({
        auth: {uid: 'admin_operator_1', token: {admin: true}},
        data: {declarationId: minorDeclarationId, decision: 'approve'},
      }),
      (error) => {
        assert.equal(error.code, 'failed-precondition');
        return true;
      },
    ));

  await check(
    'approuver un mineur gere avec un accord parental valide le rend decouvrable',
    'allow',
    async () => {
      await reviewManagedPlayerDeclaration.run({
        auth: {uid: 'admin_operator_1', token: {admin: true}},
        data: {
          declarationId: minorDeclarationId, decision: 'approve',
          guardianConsent: {
            guardianName: 'Parent Test', relationship: 'parent',
            method: 'written_confirmation', evidenceReference: 'DOC-123',
            mediaAllowed: true, confirmed: true,
          },
        },
      });
      const player = await db.collection('users').doc(minorUid).get();
      assert.equal(player.get('minorProfileApproved'), true);
      assert.equal(player.get('minorMediaConsentApproved'), true);
      assert.equal(player.get('authDisabled'), false);
      assert.equal(player.get('estActif'), true);
      assert.ok(player.get('profileSubmittedAt') != null);

      const consent = await db.collection('users').doc(minorUid)
        .collection('private').doc('guardianConsent').get();
      assert.equal(consent.get('status'), 'admin_recorded');
      assert.equal(consent.get('recordedByAdminUid'), 'admin_operator_1');
    },
  );
}
