import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import test from 'node:test';

const require = createRequire(import.meta.url);
const {
  APPROVED_PROOF_RETENTION_MS,
  REJECTED_PROOF_RETENTION_MS,
  PROOF_STATUS,
  contractProofObjectPath,
  proofPurgeDate,
  publishedContractStatus,
  readContractStatusProof,
  validateContractProofSubmission,
  validateContractProofVerdict,
} = require('../../functions/lib/contract_status_proof.js');
const {
  buildPublicProfileProjection,
  publicProfileChanged,
} = require('../../functions/lib/public_profile_projection.js');

const PLAYER = 'joueur-1';
const BUCKET = 'adfoot.appspot.com';
const PROOF_URL =
  `gs://${BUCKET}/identityDocuments/${PLAYER}/contractProofs/contract_17.pdf`;

/** Un dossier soumis, donc projetable, et public. */
function submittedPlayer(extra = {}) {
  return {
    nom: 'Moussa Diarra',
    role: 'joueur',
    profilePublic: true,
    profileSubmittedAt: new Date('2026-11-01T10:00:00Z'),
    positionCodes: ['ST'],
    ...extra,
  };
}

test('sans piece approuvee, la fiche n affiche aucun statut contractuel', () => {
  // Le cas que ce lot existe pour fermer : « libre » ecrit par le joueur
  // lui-meme, lu par un club comme une information verifiee, et personne
  // n'avait rien verifie.
  const projection = buildPublicProfileProjection(PLAYER, submittedPlayer({
    contractStatus: 'free',
  }));

  assert.equal('contractStatus' in projection, false);
  assert.equal('contractEndDate' in projection, false);
});

test('rien n est publie non plus quand la piece attend ou est ecartee', () => {
  for (const status of [PROOF_STATUS.pending, PROOF_STATUS.rejected]) {
    const projection = buildPublicProfileProjection(PLAYER, submittedPlayer({
      contractStatus: 'free',
      contractStatusProof: { status, fileUrl: PROOF_URL },
    }));
    assert.equal('contractStatus' in projection, false, status);
  }
});

test('aucune etiquette prudente ne remplace le statut absent', () => {
  // Pas de « non verifie », pas de chaine vide : un champ absent ne ment pas,
  // la ou une mention de prudence devaloriserait le joueur.
  const projection = buildPublicProfileProjection(PLAYER, submittedPlayer({
    contractStatus: 'free',
  }));

  for (const value of Object.values(projection)) {
    assert.notEqual(value, 'unverified');
  }
  assert.equal(projection.contractStatus, undefined);
});

test('une piece approuvee republie le statut qu elle couvre', () => {
  const projection = buildPublicProfileProjection(PLAYER, submittedPlayer({
    contractStatus: 'free',
    contractStatusProof: {
      status: PROOF_STATUS.approved,
      fileUrl: PROOF_URL,
      approvedContractStatus: 'free',
      reviewedAt: new Date('2026-11-18T09:00:00Z'),
    },
  }));

  assert.equal(projection.contractStatus, 'free');
  assert.equal('contractEndDate' in projection, false);
});

test('le statut publie est celui que l examen a couvert, pas un autre', () => {
  // Sans cette comparaison, un joueur ferait approuver une lettre de
  // liberation puis ecrirait ce qu'il veut dans le champ : l'approbation
  // servirait de caution a une declaration que personne n'a lue.
  const projection = buildPublicProfileProjection(PLAYER, submittedPlayer({
    contractStatus: 'under_contract',
    contractEndDate: new Date('2027-06-30T00:00:00Z'),
    contractStatusProof: {
      status: PROOF_STATUS.approved,
      fileUrl: PROOF_URL,
      approvedContractStatus: 'free',
    },
  }));

  assert.equal('contractStatus' in projection, false);
});

test('une fin de contrat repoussee apres l examen n est pas publiee', () => {
  const approved = {
    status: PROOF_STATUS.approved,
    fileUrl: PROOF_URL,
    approvedContractStatus: 'under_contract',
    approvedContractEndDate: new Date('2027-06-30T00:00:00Z'),
  };

  const fidele = buildPublicProfileProjection(PLAYER, submittedPlayer({
    contractStatus: 'under_contract',
    contractEndDate: new Date('2027-06-30T00:00:00Z'),
    contractStatusProof: approved,
  }));
  assert.equal(fidele.contractStatus, 'under_contract');

  // Meme jour calendaire UTC malgre un horaire different.
  const memeJour = buildPublicProfileProjection(PLAYER, submittedPlayer({
    contractStatus: 'under_contract',
    contractEndDate: new Date('2027-06-30T14:30:00Z'),
    contractStatusProof: approved,
  }));
  assert.equal(memeJour.contractStatus, 'under_contract');

  const repoussee = buildPublicProfileProjection(PLAYER, submittedPlayer({
    contractStatus: 'under_contract',
    contractEndDate: new Date('2029-06-30T00:00:00Z'),
    contractStatusProof: approved,
  }));
  assert.equal('contractStatus' in repoussee, false);
  assert.equal('contractEndDate' in repoussee, false);
});

test('un statut qui attend une date sans date approuvee ne sort pas', () => {
  const projection = buildPublicProfileProjection(PLAYER, submittedPlayer({
    contractStatus: 'on_loan',
    contractEndDate: new Date('2027-06-30T00:00:00Z'),
    contractStatusProof: {
      status: PROOF_STATUS.approved,
      fileUrl: PROOF_URL,
      approvedContractStatus: 'on_loan',
    },
  }));

  assert.equal('contractStatus' in projection, false);
});

test('un profil masque ne publie pas son statut approuve', () => {
  const projection = buildPublicProfileProjection(PLAYER, submittedPlayer({
    profilePublic: false,
    contractStatus: 'free',
    contractStatusProof: {
      status: PROOF_STATUS.approved,
      fileUrl: PROOF_URL,
      approvedContractStatus: 'free',
    },
  }));

  assert.equal('contractStatus' in projection, false);
});

test('la fiche de mineur approuvee ne porte jamais de statut contractuel', () => {
  const projection = buildPublicProfileProjection('mineur-1', {
    nom: 'Jeune joueur',
    role: 'joueur',
    profilePublic: true,
    minorProfileApproved: true,
    contractStatus: 'free',
    contractStatusProof: {
      status: PROOF_STATUS.approved,
      fileUrl: PROOF_URL,
      approvedContractStatus: 'free',
    },
  }, true);

  assert.equal('contractStatus' in projection, false);
});

test('l examen reveille la synchronisation de la projection', () => {
  // Le verdict d'examen ne touche aucun autre champ. Si le declencheur ne le
  // comparait pas, la fiche resterait sans statut jusqu'a la prochaine
  // ecriture du joueur, et l'administration conclurait a une panne.
  const avant = submittedPlayer({
    contractStatus: 'free',
    contractStatusProof: { status: PROOF_STATUS.pending, fileUrl: PROOF_URL },
  });
  const apres = submittedPlayer({
    contractStatus: 'free',
    contractStatusProof: {
      status: PROOF_STATUS.approved,
      fileUrl: PROOF_URL,
      approvedContractStatus: 'free',
    },
  });

  assert.equal(publicProfileChanged(PLAYER, avant, apres), true);
  assert.equal(publicProfileChanged(PLAYER, apres, avant), true);
});

test('un retrait d approbation depublie le statut', () => {
  const approuve = submittedPlayer({
    contractStatus: 'free',
    contractStatusProof: {
      status: PROOF_STATUS.approved,
      fileUrl: PROOF_URL,
      approvedContractStatus: 'free',
    },
  });
  const retire = submittedPlayer({
    contractStatus: 'free',
    contractStatusProof: {
      status: PROOF_STATUS.rejected,
      fileUrl: PROOF_URL,
      reviewNote: 'piece contredite par le club',
    },
  });

  assert.equal(
    buildPublicProfileProjection(PLAYER, approuve).contractStatus,
    'free',
  );
  assert.equal(
    'contractStatus' in buildPublicProfileProjection(PLAYER, retire),
    false,
  );
  assert.equal(publicProfileChanged(PLAYER, approuve, retire), true);
});

test('l etat de la piece se lit sans rien decider', () => {
  const vide = readContractStatusProof({});
  assert.equal(vide.submitted, false);
  assert.equal(vide.approved, false);

  const lue = readContractStatusProof({
    contractStatusProof: {
      status: PROOF_STATUS.approved,
      fileUrl: PROOF_URL,
      approvedContractStatus: 'FREE',
      reviewedAt: new Date('2026-11-18T09:00:00Z'),
    },
  });
  assert.equal(lue.submitted, true);
  assert.equal(lue.approved, true);
  assert.equal(lue.approvedContractStatus, 'free');
  assert.equal(lue.reviewedAt.toISOString(), '2026-11-18T09:00:00.000Z');

  // Une map a moitie ecrite ne vaut pas autorisation.
  assert.equal(
    publishedContractStatus({
      contractStatus: 'free',
      contractStatusProof: { status: PROOF_STATUS.approved },
    }),
    null,
  );
});

test('le depot n accepte que le dossier prive du deposant', () => {
  assert.deepEqual(
    validateContractProofSubmission(PLAYER, { fileUrl: PROOF_URL }),
    { fileUrl: PROOF_URL },
  );

  const refuses = [
    undefined,
    { fileUrl: '' },
    { fileUrl: `gs://${BUCKET}/identityDocuments/autre/contractProofs/contract_1.pdf` },
    { fileUrl: `gs://${BUCKET}/identityDocuments/${PLAYER}/passport_17.jpg` },
    { fileUrl: `gs://${BUCKET}/identityDocuments/${PLAYER}/contractProofs/contrat.exe` },
    {
      fileUrl:
        'https://firebasestorage.googleapis.com/v0/b/' + BUCKET +
        '/o/identityDocuments%2F' + PLAYER +
        '%2FcontractProofs%2Fcontract_17.pdf?alt=media&token=abc',
    },
  ];
  for (const payload of refuses) {
    assert.throws(
      () => validateContractProofSubmission(PLAYER, payload),
      /piece/i,
      JSON.stringify(payload ?? null),
    );
  }
});

test('le chemin de l objet est decide par le serveur', () => {
  assert.equal(
    contractProofObjectPath(PROOF_URL, PLAYER, BUCKET),
    `identityDocuments/${PLAYER}/contractProofs/contract_17.pdf`,
  );
  assert.equal(contractProofObjectPath(PROOF_URL, 'autre', BUCKET), null);
  assert.equal(contractProofObjectPath(PROOF_URL, PLAYER, 'autre'), null);
  assert.equal(contractProofObjectPath('pas une url', PLAYER, BUCKET), null);
});

test('approuver demande de dire quel statut la piece justifie', () => {
  assert.deepEqual(
    validateContractProofVerdict({
      status: 'approved',
      contractStatus: 'free',
      note: ' lettre de liberation du 12 octobre ',
    }),
    {
      status: 'approved',
      contractStatus: 'free',
      note: 'lettre de liberation du 12 octobre',
    },
  );

  assert.deepEqual(
    validateContractProofVerdict({ status: 'rejected' }),
    { status: 'rejected', contractStatus: null, note: null },
  );

  assert.throws(
    () => validateContractProofVerdict({ status: 'approved' }),
    /statut/i,
  );
  assert.throws(
    () => validateContractProofVerdict({
      status: 'approved',
      contractStatus: 'libre',
    }),
    /statut/i,
  );
  assert.throws(
    () => validateContractProofVerdict({ status: 'peut-etre' }),
    /approved/,
  );
  assert.throws(
    () => validateContractProofVerdict({
      status: 'rejected',
      note: 'x'.repeat(401),
    }),
    /caracteres/,
  );
});

test('la conservation suit le sort fait a la piece', () => {
  const examen = new Date('2026-11-19T12:00:00Z');

  assert.equal(
    proofPurgeDate(PROOF_STATUS.approved, examen).getTime() -
      examen.getTime(),
    APPROVED_PROOF_RETENTION_MS,
  );
  assert.equal(
    proofPurgeDate(PROOF_STATUS.rejected, examen).getTime() -
      examen.getTime(),
    REJECTED_PROOF_RETENTION_MS,
  );
  // Une piece remplacee avant tout examen suit le terme court.
  assert.equal(
    proofPurgeDate(PROOF_STATUS.pending, examen).getTime() -
      examen.getTime(),
    REJECTED_PROOF_RETENTION_MS,
  );

  // Les deux termes decides le 2026-11-19, avant le premier depot.
  assert.equal(APPROVED_PROOF_RETENTION_MS / (24 * 60 * 60 * 1000), 730);
  assert.equal(REJECTED_PROOF_RETENTION_MS / (24 * 60 * 60 * 1000), 90);
});

test('une edition avant backfill sur un compte historique reveille publicProfileChanged', () => {
  const before = {
    nom: 'Ancien joueur',
    role: 'joueur',
    profilePublic: true,
    bio: 'Ancienne bio',
  };
  const after = {
    ...before,
    bio: 'Nouvelle bio',
  };
  assert.equal(publicProfileChanged(PLAYER, before, after), true);
});
