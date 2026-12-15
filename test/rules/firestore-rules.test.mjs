/**
 * Authorization tests for firestore.rules, run against the real rules engine.
 *
 * The Dart guardrails assert on the *text* of firestore.rules; this asserts on
 * its behaviour. Both are needed: the candidate-list and message rules
 * hardened here are the kind whose wording looks right and whose evaluation
 * does not.
 *
 * Run:  npm run rules:test
 * (starts the Firestore emulator, needs Java on PATH)
 */

import path, { dirname } from 'path';
import { fileURLToPath } from 'url';
import { readFileSync } from 'fs';
import assert from 'node:assert/strict';
import {createRequire} from 'node:module';
import {checkManagedProfiles} from './managed-profile.integration.mjs';
import {checkClubEnrollment} from './club-enrollment.integration.mjs';
import {checkManagedPlayers} from './managed-players.integration.mjs';
import {
  initializeTestEnvironment,
  assertSucceeds,
  assertFails,
} from '@firebase/rules-unit-testing';
import {
  doc, getDoc, getDocs, collection, query, where, orderBy, limit, setDoc, updateDoc, deleteDoc,
  serverTimestamp, increment, arrayUnion, arrayRemove, writeBatch, deleteField,
} from 'firebase/firestore';

const REPO = path.resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');
if (!process.env.FIRESTORE_EMULATOR_HOST) throw new Error('Emulator required');
const require = createRequire(import.meta.url);
const {syncPublicProfile} = require('../../functions/lib/public_profile_projection.js');

const RECRUITER = '1CpBpamIhJR5Agz5wG5fnX6jMsl2';
const PLAYER = 'RuLh6bcq6fhHYCD4chuu6ryI8Cl2';
const RIVAL = 'zDuzNuDD4LYFMKv0bBhTrNT08sb2';
const OUTSIDER = 'wQwEeVMa5reprTpScRlm7rWy6Ol1';
const MINOR = 'minor_player_1';
const VERIFIED_SCOUT = 'verified_scout_1';
const LEGACY_PROFILE = 'legacy_profile_without_minor_marker';
const ADMIN = 'admin_operator_1';

const OFFER = 'offer_1';
const EVENT = 'event_1';
const CONV = 'conv_1';

function embedded(uid, role) {
  return {
    uid, nom: 'N-' + uid.slice(0, 4), role,
    photoProfil: '', estActif: true, authDisabled: false,
    emailVerified: true, createdByAdmin: true, profileVerified: false,
    profilePublic: true, allowMessages: true, isMinorProfile: false,
  };
}

const results = [];
async function check(name, expectation, fn) {
  try {
    await (expectation === 'allow' ? assertSucceeds(fn()) : assertFails(fn()));
    results.push({ name, expectation, ok: true });
  } catch (error) {
    results.push({ name, expectation, ok: false, error: String(error.message || error).slice(0, 160) });
  }
}

const env = await initializeTestEnvironment({
  projectId: 'demo-adfoot',
  firestore: {
    host: '127.0.0.1',
    port: 8080,
    rules: readFileSync(`${REPO}/firestore.rules`, 'utf8'),
  },
});

async function seed() {
  await env.withSecurityRulesDisabled(async (ctx) => {
    const db = ctx.firestore();
    for (const [uid, role] of [
      [RECRUITER, 'recruteur'], [PLAYER, 'joueur'],
      [RIVAL, 'joueur'], [OUTSIDER, 'joueur'], [MINOR, 'joueur'],
      [VERIFIED_SCOUT, 'recruteur'],
    ]) {
      // Dossier soumis pour tous les comptes semes.
      //
      // Sans cette date, buildPublicProfileProjection ne projette plus un
      // profil majeur, et les deux appels a syncPublicProfile plus bas
      // effacaient alors la projection du recruteur. Tout ce qui en depend
      // tombait en cascade, a commencer par l'envoi d'un message, puisque
      // canReceiveMessages() exige justement l'existence de cette projection.
      //
      // Ces comptes representent des utilisateurs etablis, donc la soumission
      // fait partie de leur etat normal. Le cas inverse a son propre controle,
      // juste apres les deux synchronisations.
      const profile = {
        ...embedded(uid, role),
        profileSubmittedAt: new Date(),
        authDisabled: false,
        ...(uid === MINOR ? {
          isMinorProfile: true,
          minorProfileApproved: true,
          profilePublic: true,
        } : {}),
        ...(uid === VERIFIED_SCOUT ? {
          profileVerified: true,
          profileVerificationStatus: 'verified',
        } : {}),
      };
      await setDoc(doc(db, 'users', uid), profile);
      await setDoc(doc(db, 'public_profiles', uid), {
        ...profile,
        ...(uid === MINOR ? {
          isMinorProfile: true,
          allowMessages: false,
          isSearchable: true,
          positionCodes: ['ST'],
          nationalities: ['ML'],
          birthYear: 2010,
        } : { isMinorProfile: false }),
      });
    }
    const legacy = {
      ...embedded(LEGACY_PROFILE, 'joueur'),
      authDisabled: false,
      profilePublic: true,
    };
    delete legacy.isMinorProfile;
    await setDoc(doc(db, 'users', LEGACY_PROFILE), legacy);
    await setDoc(doc(db, 'public_profiles', LEGACY_PROFILE), legacy);
    await setDoc(doc(db, 'users', ADMIN), {
      uid: ADMIN,
      nom: 'Operateur Adfoot',
      role: 'admin',
      authDisabled: false,
      emailVerified: true,
    });
    await setDoc(doc(db, 'users', PLAYER, 'private', 'contact'), {phone: '+000000'});
    await setDoc(doc(db, 'users', PLAYER, 'following', RIVAL), {
      followerUid: PLAYER, followingUid: RIVAL, active: true,
    });

    await setDoc(doc(db, 'offres', OFFER), {
      statut: 'ouverte',
      recruteur: embedded(RECRUITER, 'recruteur'),
      candidats: [embedded(RIVAL, 'joueur')],
      vues: 1,
      viewedBy: [RIVAL],
    });

    await setDoc(doc(db, 'events', EVENT), {
      statut: 'ouvert',
      organisateur: embedded(RECRUITER, 'recruteur'),
      participants: [embedded(RIVAL, 'joueur')],
    });

    await setDoc(doc(db, 'conversations', CONV), {
      utilisateurIds: [PLAYER, RECRUITER],
    });
    await setDoc(doc(db, 'conversations', CONV, 'messages', 'm_player'), {
      expediteurId: PLAYER, destinataireId: RECRUITER,
      contenu: 'Bonjour, voici ma candidature.', estLu: false,
    });
    await setDoc(doc(db, 'conversations', CONV, 'messages', 'm_recruiter'), {
      expediteurId: RECRUITER, destinataireId: PLAYER,
      contenu: 'Merci, je regarde.', estLu: false,
    });
    await setDoc(doc(db, 'conversations', 'conv_minor'), {
      utilisateurIds: [RECRUITER, MINOR],
    });
    await setDoc(doc(db, 'conversations', 'conv_minor', 'messages', 'm_old'), {
      expediteurId: RECRUITER, destinataireId: MINOR,
      contenu: 'Ancien message', estLu: false,
    });
  });
}

await seed();

const player = env.authenticatedContext(PLAYER).firestore();
const recruiter = env.authenticatedContext(RECRUITER).firestore();
const outsider = env.authenticatedContext(OUTSIDER).firestore();
const verifiedScout = env.authenticatedContext(VERIFIED_SCOUT).firestore();
const minor = env.authenticatedContext(MINOR).firestore();

// Un operateur Adfoot, reconnu a son claim signe et non au champ `role`, qui
// est modifiable par une console ou une mauvaise fusion.
//
// Il porte aussi un document users/, parce que la regle de lecture des
// rattachements exige `signedInAndActive()` comme le fait deja celle des
// demandes professionnelles, qui est l'analogue le plus proche : une file
// examinee par l'administration. Un operateur reel a un compte, cree par
// admin/scripts/create_admin_account.mjs, donc l'exiger decrit la realite
// plutot qu'elle ne la contraint.
const admin = env.authenticatedContext(ADMIN, {admin: true}).firestore();
await env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doc(ctx.firestore(), 'users', 'erasing_admin'),
    {...embedded('erasing_admin', 'admin'), accountErasurePending: true});
});
await check('une suppression en cours ferme les listes administratives', 'deny', () =>
  getDocs(collection(env.authenticatedContext('erasing_admin', {admin: true}).firestore(), 'users')));

const rivalRow = embedded(RIVAL, 'joueur');
const playerRow = embedded(PLAYER, 'joueur');

await env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doc(ctx.firestore(), 'videos', 'adult_ready'), {
    uid: PLAYER, status: 'ready', updatedAt: new Date(),
  });
  await setDoc(doc(ctx.firestore(), 'videos', 'minor_restricted'), {
    uid: MINOR, status: 'ready', publicFeedVisible: false, updatedAt: new Date(),
  });
});
await syncPublicProfile(PLAYER);
await syncPublicProfile(RECRUITER);

for (const [id, flags, video] of [
  ['archived_player', {managedPlayerArchived: true, profileSubmittedAt: new Date()}, {}],
  ['pending_managed', {isManagedProfile: true, profileVerified: true}, {}],
  ['withdrawn_consent', {}, {playerConsentRequired: true, playerConsentDecision: 'refused', playerConsentAt: new Date()}],
]) {
  await env.withSecurityRulesDisabled(async ctx => {
    await setDoc(doc(ctx.firestore(), 'users', id), {...embedded(id, 'joueur'),
      authDisabled: false, isMinorProfile: false, profilePublic: true, ...flags});
    await setDoc(doc(ctx.firestore(), 'videos', id), {uid: PLAYER, playerUid: id, status: 'ready', ...video});
  });
  await check('lecture publique interdite ' + id, 'deny', () =>
    getDoc(doc(env.unauthenticatedContext().firestore(), 'videos', id)));
}

await check('une fiche masquee ne devient pas une preuve de publication', 'allow', async () => {
  const uid = 'legacy_withheld';
  await env.withSecurityRulesDisabled(async ctx => {
    await setDoc(doc(ctx.firestore(), 'users', uid), {
      role: 'joueur', isMinorProfile: false, authDisabled: false, profilePublic: true,
    });
  });
  await syncPublicProfile(uid);
  const first = await getDoc(doc(admin, 'public_profiles', uid));
  assert.equal(first.data()?.profileState, 'withheld');
  await syncPublicProfile(uid);
  const second = await getDoc(doc(admin, 'public_profiles', uid));
  assert.deepEqual(second.data(), first.data());
  assert.equal((await getDoc(doc(admin, 'users', uid))).data().profileSubmittedAt, undefined);
});

// La porte de publication, prouvee par la vraie fonction et non par un
// document seme a la main : un compte cree et actif qui n'a jamais soumis son
// dossier n'obtient aucune projection, donc il n'est ni liste dans l'annuaire,
// ni consultable par son uid, ni joignable par messagerie.
await check('un dossier jamais soumis ne produit aucune projection', 'allow', async () => {
  const uid = 'jamais_soumis_1';
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'users', uid), {
      ...embedded(uid, 'joueur'),
      authDisabled: false,
      profilePublic: true,
      isMinorProfile: false,
    });
    await setDoc(doc(ctx.firestore(), 'users', uid, 'private', 'contact'), {
      birthDate: new Date('1998-04-12T00:00:00Z'),
    });
  });
  await syncPublicProfile(uid);
  await env.withSecurityRulesDisabled(async (ctx) => {
    // Un dossier jamais soumis n'est plus un document absent : il porte un
    // tombstone minimal avec la raison (voir withheldProjection() dans
    // functions/src/public_profile_projection.ts), sans aucun champ factuel.
    const projection = await getDoc(doc(ctx.firestore(), 'public_profiles', uid));
    assert.equal(projection.exists(), true);
    assert.equal(projection.get('profileState'), 'withheld');
    assert.equal(projection.get('profileWithholdReason'), 'not_submitted');
    assert.equal(projection.get('nom'), undefined);
  });
});

// Et la soumission la fait apparaitre, sans aucune autre intervention.
await check('soumettre son dossier publie la projection', 'allow', async () => {
  const uid = 'jamais_soumis_1';
  await env.withSecurityRulesDisabled(async (ctx) => {
    await updateDoc(doc(ctx.firestore(), 'users', uid), {
      profileSubmittedAt: new Date(),
    });
  });
  await syncPublicProfile(uid);
  await env.withSecurityRulesDisabled(async (ctx) => {
    const projection = await getDoc(doc(ctx.firestore(), 'public_profiles', uid));
    assert.equal(projection.exists(), true);
    assert.equal(projection.data().uid, uid);
  });
});
await check('le flux de videos adultes reste accessible par requete', 'allow', () =>
  getDocs(query(collection(player, 'videos'), where('status', '==', 'ready'), where('publicFeedVisible', '==', true), limit(20))));
await check('la recherche multi-auteurs publique exclut les videos protegees', 'allow', async () => {
  const result = await getDocs(query(collection(recruiter, 'videos'), where('status', '==', 'ready'),
    where('publicFeedVisible', '==', true), where('uid', 'in', [PLAYER, MINOR]), limit(20)));
  assert.deepEqual(result.docs.map(doc => doc.id), ['adult_ready']);
});
await check('une recherche multi-auteurs sans audience ne doit pas exposer un mineur', 'deny', () =>
  getDocs(query(collection(recruiter, 'videos'), where('status', '==', 'ready'), where('uid', 'in', [PLAYER, MINOR]), limit(20))));
await check('la pagination du profil adulte reste accessible par uid', 'allow', async () => {
  const result = await getDocs(query(collection(recruiter, 'videos'), where('uid', '==', PLAYER),
    where('status', '==', 'ready'), orderBy('updatedAt', 'desc'), limit(20)));
  assert.deepEqual(result.docs.map(doc => doc.id), ['adult_ready']);
});
await check('la liste des conversations adultes reste accessible par requete', 'allow', () =>
  getDocs(query(collection(player, 'conversations'), where('readableBy', 'array-contains', PLAYER), limit(20))));
await check('la boite du recruteur exclut les anciennes conversations mineures', 'allow', async () => {
  const inbox = await getDocs(query(collection(recruiter, 'conversations'), where('readableBy', 'array-contains', RECRUITER)));
  assert.deepEqual(inbox.docs.map((d) => d.id), [CONV]);
});
await check('une nouvelle conversation adulte porte son audience autorisee', 'allow', () =>
  setDoc(doc(player, 'conversations', 'new_adult_conversation'), {
    utilisateurIds: [PLAYER, OUTSIDER], readableBy: [PLAYER, OUTSIDER],
  }));
await check('une conversation ne donne pas acces a un tiers', 'deny', () =>
  setDoc(doc(player, 'conversations', 'forged_conversation_audience'), {
    utilisateurIds: [PLAYER, OUTSIDER], readableBy: [PLAYER, OUTSIDER, RECRUITER],
  }));
await check('la page video dun auteur adulte reste interrogeable', 'allow', () =>
  getDocs(query(collection(recruiter, 'videos'), where('uid', '==', PLAYER), where('status', '==', 'ready'))));
await check('la boite privee ne peut pas etre interrogee par un tiers', 'deny', () =>
  getDocs(query(collection(outsider, 'conversations'), where('readableBy', 'array-contains', PLAYER))));
await check('un participant ne peut pas restaurer un acces de conversation', 'deny', () =>
  updateDoc(doc(recruiter, 'conversations', 'conv_minor'), {readableBy: [RECRUITER, MINOR]}));
await check('un joueur ne peut pas modifier son audience video', 'deny', () =>
  updateDoc(doc(player, 'videos', 'adult_ready'), {publicFeedVisible: false}));
await check('la recherche adulte reste accessible par requete', 'allow', () =>
  getDocs(query(collection(player, 'public_profiles'), where('isMinorProfile', '==', false), limit(20))));
await check('la recherche mineur est accessible au recruteur verifie', 'allow', () =>
  getDocs(query(collection(verifiedScout, 'public_profiles'), where('isSearchable', '==', true), where('isMinorProfile', 'in', [false, true]), limit(20))));
await env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doc(ctx.firestore(), 'users', MINOR, 'private', 'contact'), {
    birthDate: new Date('2010-01-01'), phone: 'old',
  });
});
await check('un mineur peut corriger son telephone sans changer sa date', 'allow', () =>
  updateDoc(doc(minor, 'users', MINOR, 'private', 'contact'), {phone: 'new'}));
await check('un mineur ne peut pas se declarer adulte', 'deny', () =>
  updateDoc(doc(minor, 'users', MINOR, 'private', 'contact'), {birthDate: new Date('1990-01-01')}));

/* ---------------- Offer candidates ---------------- */

for (const [collection, roster, alias, owner, status] of [
  ['offres', 'candidats', 'applications', 'recruteur', 'ouverte'],
  ['events', 'participants', 'inscrits', 'organisateur', 'ouvert'],
]) {
  const id = 'legacy-roster';
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), collection, id), {
      statut: status, [owner]: embedded(RECRUITER, 'recruteur'), [alias]: [rivalRow],
    });
  });
  await check(collection + ' conserve les inscriptions historiques au premier ajout', 'allow', () =>
    updateDoc(doc(player, collection, id), {[roster]: [rivalRow, playerRow], lastUpdated: serverTimestamp()}));
  await check(collection + ' conserve les autres inscrits historiques au retrait', 'allow', () =>
    updateDoc(doc(player, collection, id), {[roster]: [rivalRow], lastUpdated: serverTimestamp()}));
}

await check('un joueur postule (s\'ajoute lui-meme)', 'allow', () =>
  updateDoc(doc(player, 'offres', OFFER), {
    candidats: [rivalRow, playerRow],
    lastUpdated: serverTimestamp(),
  }));

await check('un joueur vide la liste des candidats', 'deny', () =>
  updateDoc(doc(player, 'offres', OFFER), {
    candidats: [],
    lastUpdated: serverTimestamp(),
  }));

await check('un joueur supprime un rival', 'deny', () =>
  updateDoc(doc(player, 'offres', OFFER), {
    candidats: [playerRow],
    lastUpdated: serverTimestamp(),
  }));

await check('un joueur inscrit quelqu\'un d\'autre', 'deny', () =>
  updateDoc(doc(player, 'offres', OFFER), {
    candidats: [rivalRow, embedded(OUTSIDER, 'joueur')],
    lastUpdated: serverTimestamp(),
  }));

await check('un joueur ajoute deux candidats d\'un coup', 'deny', () =>
  updateDoc(doc(player, 'offres', OFFER), {
    candidats: [rivalRow, playerRow, embedded(OUTSIDER, 'joueur')],
    lastUpdated: serverTimestamp(),
  }));

// The offer now holds [rival, player]. A withdrawal must still be reachable:
// canApplyToOffer() is evaluated first and must return false without erroring,
// or the || would never reach canWithdrawFromOffer().
await check('un joueur retire sa propre candidature', 'allow', () =>
  updateDoc(doc(player, 'offres', OFFER), {
    candidats: [rivalRow],
    lastUpdated: serverTimestamp(),
  }));

await check('le recruteur modifie sa propre offre', 'allow', () =>
  updateDoc(doc(recruiter, 'offres', OFFER), {
    titre: 'Recherche lateral gauche U19 (mise a jour)',
    lastUpdated: serverTimestamp(),
  }));

await check('un tiers modifie le titre de l\'offre', 'deny', () =>
  updateDoc(doc(outsider, 'offres', OFFER), {
    titre: 'Offre detournee',
    lastUpdated: serverTimestamp(),
  }));

/* ---------------- Offer views ---------------- */

await check('un lecteur incremente vues de 1', 'allow', () =>
  updateDoc(doc(player, 'offres', OFFER), {
    vues: increment(1),
    viewedBy: arrayUnion(PLAYER),
    lastUpdated: serverTimestamp(),
  }));

await check('un lecteur gonfle le compteur de vues', 'deny', () =>
  updateDoc(doc(outsider, 'offres', OFFER), {
    vues: 99999,
    viewedBy: arrayUnion(OUTSIDER),
    lastUpdated: serverTimestamp(),
  }));

/* ---------------- Event participants ---------------- */

for (const [id, fields, expectation] of [
  ['legacy-capacity-available', {capacity: '2'}, 'allow'],
  ['legacy-capacity-full', {maxParticipants: '1'}, 'deny'],
  ['legacy-selection-only', {isPublic: false}, 'deny'],
]) {
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'events', id), {
      statut: 'ouvert', organisateur: embedded(RECRUITER, 'recruteur'), inscrits: [rivalRow], ...fields,
    });
  });
  await check(id, expectation, () => updateDoc(doc(player, 'events', id), {
    participants: [rivalRow, playerRow], lastUpdated: serverTimestamp(),
  }));
}

await check('un joueur s\'inscrit a un evenement', 'allow', () =>
  updateDoc(doc(player, 'events', EVENT), {
    participants: [rivalRow, playerRow],
    lastUpdated: serverTimestamp(),
  }));

await check('un joueur desinscrit un rival', 'deny', () =>
  updateDoc(doc(outsider, 'events', EVENT), {
    participants: [],
    lastUpdated: serverTimestamp(),
  }));

await check('un joueur se desinscrit lui-meme', 'allow', () =>
  updateDoc(doc(player, 'events', EVENT), {
    participants: [rivalRow],
    lastUpdated: serverTimestamp(),
  }));

await check('l\'organisateur modifie son evenement', 'allow', () =>
  updateDoc(doc(recruiter, 'events', EVENT), {
    lieu: 'Abidjan',
    lastUpdated: serverTimestamp(),
  }));

/* ---------------- Messages ---------------- */

await check('l\'auteur ne reecrit pas un message envoye', 'deny', () =>
  updateDoc(doc(player, 'conversations', CONV, 'messages', 'm_player'), {
    contenu: 'Bonjour, candidature mise a jour.',
  }));

await check('le recruteur reecrit le message du joueur', 'deny', () =>
  updateDoc(doc(recruiter, 'conversations', CONV, 'messages', 'm_player'), {
    contenu: 'Je retire ma candidature.',
  }));

await check('le recruteur supprime le message du joueur', 'deny', () =>
  deleteDoc(doc(recruiter, 'conversations', CONV, 'messages', 'm_player')));

await check('le destinataire marque le message comme lu', 'allow', () =>
  updateDoc(doc(recruiter, 'conversations', CONV, 'messages', 'm_player'), {
    estLu: true,
  }));

await check('un membre ne peut pas creer un message vers un tiers', 'deny', () =>
  setDoc(doc(player, 'conversations', CONV, 'messages', 'm_wrong_recipient'), {
    expediteurId: PLAYER, destinataireId: OUTSIDER,
    contenu: 'Message detourne.', estLu: false,
  }));

await check('l\'auteur supprime son propre message', 'allow', () =>
  deleteDoc(doc(recruiter, 'conversations', CONV, 'messages', 'm_recruiter')));

await check('un participant ajoute un tiers a la conversation', 'deny', () =>
  updateDoc(doc(recruiter, 'conversations', CONV), {
    utilisateurIds: [PLAYER, RECRUITER, OUTSIDER],
  }));

await check('un tiers lit la conversation', 'deny', () =>
  getDoc(doc(outsider, 'conversations', CONV)));

/* ---------------- Blocks ---------------- */

await check('un joueur bloque un rival', 'allow', () =>
  setDoc(doc(player, 'blocks', `${PLAYER}_${RIVAL}`), {
    blockerUid: PLAYER, blockedUid: RIVAL, createdAt: serverTimestamp(),
  }));

await check('usurper le blockerUid d\'un autre', 'deny', () =>
  setDoc(doc(player, 'blocks', `${RIVAL}_${OUTSIDER}`), {
    blockerUid: RIVAL, blockedUid: OUTSIDER, createdAt: serverTimestamp(),
  }));

await check('se bloquer soi-meme', 'deny', () =>
  setDoc(doc(player, 'blocks', `${PLAYER}_${PLAYER}`), {
    blockerUid: PLAYER, blockedUid: PLAYER, createdAt: serverTimestamp(),
  }));

await check('un id de doc qui ne correspond pas aux champs', 'deny', () =>
  setDoc(doc(player, 'blocks', 'id_incoherent'), {
    blockerUid: PLAYER, blockedUid: OUTSIDER, createdAt: serverTimestamp(),
  }));

await check('createdAt sans horodatage serveur', 'deny', () =>
  setDoc(doc(player, 'blocks', `${PLAYER}_${OUTSIDER}`), {
    blockerUid: PLAYER, blockedUid: OUTSIDER,
    createdAt: new Date('2020-01-01T00:00:00Z'),
  }));

await check('le bloqueur relit son propre blocage', 'allow', () =>
  getDoc(doc(player, 'blocks', `${PLAYER}_${RIVAL}`)));

await check('la personne bloquee lit le blocage qui la vise', 'allow', () =>
  getDoc(doc(env.authenticatedContext(RIVAL).firestore(), 'blocks', `${PLAYER}_${RIVAL}`)));

await check('un tiers lit un blocage qui ne le concerne pas', 'deny', () =>
  getDoc(doc(outsider, 'blocks', `${PLAYER}_${RIVAL}`)));

// L'absence de blocage est la reponse normale, pas un refus.
//
// BlockRepository.isBlockedEitherWay lit les deux ids directionnels avant
// chaque ouverture de conversation et chaque envoi ; dans la quasi-totalite
// des cas aucun des deux documents n'existe. `resource` est alors null, donc
// une regle qui lit `resource.data` refusait cette lecture au lieu d'y
// repondre : plus un seul message ne partait de l'application, avec pour seul
// symptome « impossible de demarrer la conversation ». Aucun test ne lisait un
// blocage inexistant, ce qui est exactement pourquoi la suite restait verte.
await check('je demande si un blocage me concernant existe (il n\'existe pas)', 'allow', () =>
  getDoc(doc(player, 'blocks', `${PLAYER}_${OUTSIDER}`)));

await check('je demande dans l\'autre sens (il n\'existe pas non plus)', 'allow', () =>
  getDoc(doc(player, 'blocks', `${OUTSIDER}_${PLAYER}`)));

await check('un tiers sonde un blocage inexistant entre deux autres', 'deny', () =>
  getDoc(doc(outsider, 'blocks', `${PLAYER}_${RIVAL}_absent`)));

await check('sonder un id de blocage qui ne nomme personne', 'deny', () =>
  getDoc(doc(player, 'blocks', 'aucun_couple')));

// Les deux flux directionnels de BlockController. `read` a ete scinde en
// `get`/`list` pour la regle ci-dessus : ces deux cas prouvent que la
// verification par contenu reste en place sur les requetes.
await check('je liste les blocages que j\'ai poses', 'allow', () =>
  getDocs(query(collection(player, 'blocks'), where('blockerUid', '==', PLAYER))));

await check('je liste les blocages qui me visent', 'allow', () =>
  getDocs(query(collection(player, 'blocks'), where('blockedUid', '==', PLAYER))));

// Cible un blocage qui existe bel et bien (PLAYER_RIVAL, cree plus haut et
// supprime seulement apres) : une requete dont le resultat serait vide
// passerait les regles sans rien prouver.
await check('un tiers liste les blocages poses par un autre', 'deny', () =>
  getDocs(query(collection(outsider, 'blocks'), where('blockerUid', '==', PLAYER))));

/* ------- Documents absents : une reponse, pas un refus ------- */

// Meme classe de defaut que le blocage inexistant ci-dessus, partout ou le
// client lit un document par id et gere deja le cas « introuvable ».
await check('lire une conversation supprimee repond introuvable', 'allow', () =>
  getDoc(doc(player, 'conversations', 'conversation_supprimee')));

await check('lire une projection publique absente repond introuvable', 'allow', () =>
  getDoc(doc(recruiter, 'public_profiles', 'profil_sans_projection')));

await check('lire une video supprimee repond introuvable', 'allow', () =>
  getDoc(doc(player, 'videos', 'video_supprimee')));

await check('lire une demande de contact supprimee repond introuvable', 'allow', () =>
  getDoc(doc(recruiter, 'contact_intakes', 'intake_supprime')));

// La protection, elle, ne bouge pas : l'absence n'ouvre que l'absence.
await check('l\'ouverture aux documents absents ne touche pas une conversation reelle', 'deny', () =>
  getDoc(doc(outsider, 'conversations', CONV)));

await check('l\'ouverture aux documents absents ne touche pas une fiche mineur', 'deny', () =>
  getDoc(doc(recruiter, 'public_profiles', MINOR)));

await check('la personne bloquee supprime le blocage qui la vise', 'deny', () =>
  deleteDoc(doc(env.authenticatedContext(RIVAL).firestore(), 'blocks', `${PLAYER}_${RIVAL}`)));

await check('un tiers supprime un blocage qui ne le concerne pas', 'deny', () =>
  deleteDoc(doc(outsider, 'blocks', `${PLAYER}_${RIVAL}`)));

await check('le bloqueur retire son propre blocage', 'allow', () =>
  deleteDoc(doc(player, 'blocks', `${PLAYER}_${RIVAL}`)));

// Le joueur bloque maintenant le recruteur -- ceci doit couper les NOUVEAUX
// messages entre eux dans les deux sens, sans jamais toucher a la lecture de
// l'historique deja echange (m_player/m_recruiter, geres plus haut).
await check('un joueur bloque le recruteur', 'allow', () =>
  setDoc(doc(player, 'blocks', `${PLAYER}_${RECRUITER}`), {
    blockerUid: PLAYER, blockedUid: RECRUITER, createdAt: serverTimestamp(),
  }));

await check('le joueur tente d\'ecrire au recruteur bloque', 'deny', () =>
  setDoc(doc(player, 'conversations', CONV, 'messages', 'm_blocked_attempt_by_player'), {
    expediteurId: PLAYER, destinataireId: RECRUITER,
    contenu: 'Un dernier message.', estLu: false,
  }));

await check('le recruteur tente d\'ecrire au joueur qui l\'a bloque', 'deny', () =>
  setDoc(doc(recruiter, 'conversations', CONV, 'messages', 'm_blocked_attempt_by_recruiter'), {
    expediteurId: RECRUITER, destinataireId: PLAYER,
    contenu: 'Toujours la ?', estLu: false,
  }));

await check('l\'historique reste lisible malgre le blocage', 'allow', () =>
  getDoc(doc(recruiter, 'conversations', CONV, 'messages', 'm_player')));

await check('une nouvelle conversation entre deux bloques est refusee', 'deny', () =>
  setDoc(doc(player, 'conversations', 'conv_blocked_new'), {
    utilisateurIds: [PLAYER, RECRUITER],
  }));

await check('un recruteur ne peut pas ouvrir une conversation vers un profil protege', 'deny', () =>
  setDoc(doc(recruiter, 'conversations', 'conv_to_minor'), {
    utilisateurIds: [RECRUITER, MINOR],
  }));

await check('un recruteur ne peut pas envoyer de message a un profil protege', 'deny', () =>
  setDoc(doc(recruiter, 'conversations', 'conv_minor', 'messages', 'm_to_minor'), {
    expediteurId: RECRUITER, destinataireId: MINOR,
    contenu: 'Bonjour', estLu: false,
  }));

await check('un mineur ne cree pas de conversation directe', 'deny', () =>
  setDoc(doc(minor, 'conversations', 'conv_minor_created_by_player'), {
    utilisateurIds: [MINOR, RECRUITER],
  }));

await check('un mineur ne peut pas envoyer de message direct', 'deny', () =>
  setDoc(doc(minor, 'conversations', 'conv_minor', 'messages', 'm_new'), {
    expediteurId: MINOR, destinataireId: RECRUITER,
    contenu: 'Message direct', estLu: false,
  }));

await check('un recruteur ne lit pas une ancienne conversation avec un mineur', 'deny', () =>
  getDoc(doc(recruiter, 'conversations', 'conv_minor')));

await check('un recruteur ne lit pas les anciens messages du mineur', 'deny', () =>
  getDoc(doc(recruiter, 'conversations', 'conv_minor', 'messages', 'm_old')));

await check('le joueur debloque le recruteur', 'allow', () =>
  deleteDoc(doc(player, 'blocks', `${PLAYER}_${RECRUITER}`)));

await check('l\'envoi redevient possible apres deblocage', 'allow', () =>
  setDoc(doc(player, 'conversations', CONV, 'messages', 'm_after_unblock'), {
    expediteurId: PLAYER, destinataireId: RECRUITER,
    contenu: 'Toujours partant.', estLu: false,
  }));

/* ---------------- Account deletion and contact intake ---------------- */

await check('un utilisateur relit son profil interne', 'allow', () =>
  getDoc(doc(player, 'users', PLAYER)));

await check('un tiers ne lit pas le profil interne', 'deny', () =>
  getDoc(doc(recruiter, 'users', PLAYER)));

await check('un utilisateur actif lit une projection publique', 'allow', () =>
  getDoc(doc(recruiter, 'public_profiles', PLAYER)));

await check('un compte non vérifié ne lit pas le profil protégé', 'deny', () =>
  getDoc(doc(recruiter, 'public_profiles', MINOR)));
await check('un recruteur certifié lit la fiche football limitée', 'allow', () =>
  getDoc(doc(verifiedScout, 'public_profiles', MINOR)));
await check('une fiche historique sans marqueur âge reste fermée pendant la migration', 'deny', () =>
  getDoc(doc(verifiedScout, 'public_profiles', LEGACY_PROFILE)));

await check('un client ne modifie pas une projection publique', 'deny', () =>
  updateDoc(doc(player, 'public_profiles', PLAYER), {nom: 'Nom detourne'}));

await check('un utilisateur lit ses propres abonnements', 'allow', () =>
  getDoc(doc(player, 'users', PLAYER, 'following', RIVAL)));

await check("un tiers ne lit pas les relations d'abonnement", 'deny', () =>
  getDoc(doc(recruiter, 'users', PLAYER, 'following', RIVAL)));

await check("un client n'ecrit pas directement une relation", 'deny', () =>
  setDoc(doc(player, 'users', PLAYER, 'following', OUTSIDER), {
    followerUid: PLAYER, followingUid: OUTSIDER, active: true,
  }));

await check('suppression directe du profil refusee', 'deny', () =>
  deleteDoc(doc(player, 'users', PLAYER)));

await check('suppression directe du contact prive refusee', 'deny', () =>
  deleteDoc(doc(player, 'users', PLAYER, 'private', 'contact')));

await check('ecriture directe du jeton FCM public refusee', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {fcmToken: 'device-secret'}));

await check('lecture du jeton FCM prive refusee', 'deny', () =>
  getDoc(doc(player, 'user_push_tokens', PLAYER)));

await check('ecriture du jeton FCM prive refusee', 'deny', () =>
  setDoc(doc(player, 'user_push_tokens', PLAYER), {token: 'device-secret'}));

await check('chemin Storage de CV accepte', 'allow', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    cvUrl: `gs://demo-bucket/cvs/${PLAYER}/cv_123.pdf`,
  }));

await check('URL de CV avec jeton refusee', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    cvUrl: `https://firebasestorage.googleapis.com/v0/b/demo/o/cvs%2F${PLAYER}%2Fcv_123.pdf?token=leaked`,
  }));

await check('chemin Storage de passeport accepte', 'allow', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    passportPhotoUrl: `gs://demo-bucket/identityDocuments/${PLAYER}/passport_123.jpg`,
  }));

await check('URL de passeport avec jeton refusee', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    passportPhotoUrl: `https://firebasestorage.googleapis.com/v0/b/demo/o/identityDocuments%2F${PLAYER}%2Fpassport_123.jpg?token=leaked`,
  }));

await check("passeport sur le chemin d'un autre joueur refuse", 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    passportPhotoUrl: `gs://demo-bucket/identityDocuments/${RECRUITER}/passport_123.jpg`,
  }));

const intakeData = {
  requesterUid: PLAYER, targetUid: RECRUITER,
  status: 'new', agencyFollowUpStatus: 'new',
  contactReason: 'recrutement', introMessage: 'Bonjour',
};

await check('demande de contact sans mise a jour du quota refusee', 'deny', () =>
  setDoc(doc(player, 'contact_intakes', 'intake_without_limit'), intakeData));

await check('demande de contact avec quota atomique autorisee', 'allow', () => {
  const batch = writeBatch(player);
  batch.set(doc(player, 'contact_intakes', 'intake_valid'), intakeData);
  batch.set(doc(player, 'contact_intake_limits', PLAYER), {
    lastIntakeAt: serverTimestamp(),
  });
  return batch.commit();
});

await check('deuxieme demande immediate refusee', 'deny', () => {
  const batch = writeBatch(player);
  batch.set(doc(player, 'contact_intakes', 'intake_too_soon'), intakeData);
  batch.set(doc(player, 'contact_intake_limits', PLAYER), {
    lastIntakeAt: serverTimestamp(),
  });
  return batch.commit();
});

const minorIntakeData = {
  ...intakeData,
  requesterUid: VERIFIED_SCOUT,
  targetUid: MINOR,
  requesterRole: 'recruteur',
  targetRole: 'joueur',
};
await check('un recruteur non vérifié ne peut contacter un mineur', 'deny', () =>
  setDoc(doc(recruiter, 'contact_intakes', 'minor_intake_unverified'), {
    ...minorIntakeData,
    requesterUid: RECRUITER,
  }));
await check('un recruteur vérifié soumet une demande médiée pour un mineur', 'allow', () => {
  const batch = writeBatch(verifiedScout);
  batch.set(
    doc(verifiedScout, 'contact_intakes', 'minor_intake_verified'),
    minorIntakeData,
  );
  batch.set(doc(verifiedScout, 'contact_intake_limits', VERIFIED_SCOUT), {
    lastIntakeAt: serverTimestamp(),
  });
  return batch.commit();
});
await check('le mineur ne lit pas la demande avant médiation admin', 'deny', () =>
  getDoc(doc(
    env.authenticatedContext(MINOR).firestore(),
    'contact_intakes',
    'minor_intake_verified',
  )));

/* ---------------- Terms acceptance ---------------- */

await check('un utilisateur enregistre son acceptation des CGU', 'allow', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    acceptedTermsVersion: '1.0',
    acceptedTermsAt: serverTimestamp(),
  }));

await check('une acceptation sans horodatage serveur', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    acceptedTermsVersion: '1.0',
    acceptedTermsAt: new Date('2020-01-01T00:00:00Z'),
  }));

await check('une acceptation avec une version vide', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    acceptedTermsVersion: '',
    acceptedTermsAt: serverTimestamp(),
  }));

await check("accepter pour le compte d'un autre", 'deny', () =>
  updateDoc(doc(player, 'users', RIVAL), {
    acceptedTermsVersion: '1.0',
    acceptedTermsAt: serverTimestamp(),
  }));

// La porte ne doit pas devenir un cheval de Troie : elle n'autorise que ces
// deux champs, jamais un champ sensible qui voyagerait avec.
await check("glisser un role dans l'acceptation", 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    acceptedTermsVersion: '1.0',
    acceptedTermsAt: serverTimestamp(),
    role: 'admin',
  }));

await check("glisser une verification de profil dans l'acceptation", 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    acceptedTermsVersion: '1.0',
    acceptedTermsAt: serverTimestamp(),
    profileVerified: true,
  }));

/* ---------------- Soumission du dossier ---------------- */

// Ce champ est la decision de publication : buildPublicProfileProjection
// refuse de projeter un profil majeur qui ne le porte pas. La porte d'ecriture
// doit donc etre aussi etroite que celle des CGU juste au-dessus.

await check('un joueur soumet son dossier a l examen', 'allow', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    profileSubmittedAt: serverTimestamp(),
  }));

await check('resoumettre un dossier corrige', 'allow', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    profileSubmittedAt: serverTimestamp(),
  }));

await check('une soumission sans horodatage serveur', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    profileSubmittedAt: new Date('2020-01-01T00:00:00Z'),
  }));

// Pas de desoumission : la valeur se remplace, elle ne s'effface pas. Un
// profil publie ne doit pas pouvoir redevenir invisible par ce chemin-la,
// l'ecran de reglages servant deja a se masquer.
await check('effacer sa date de soumission', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    profileSubmittedAt: deleteField(),
  }));

await check('soumettre le dossier d un autre', 'deny', () =>
  updateDoc(doc(player, 'users', RIVAL), {
    profileSubmittedAt: serverTimestamp(),
  }));

// Meme garde que pour les CGU : la porte n'autorise que ce champ, jamais un
// champ sensible qui voyagerait avec.
await check('glisser une verification dans la soumission', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    profileSubmittedAt: serverTimestamp(),
    profileVerified: true,
  }));

await check('glisser un role dans la soumission', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    profileSubmittedAt: serverTimestamp(),
    role: 'admin',
  }));

// profilePublic reste une preference, ecrite par l'ecran de reglages. La
// retirer au proprietaire aurait ete une regression de confidentialite
// deguisee en durcissement : elle n'accorde plus aucune publication, puisque
// seule la soumission la declenche.
await check('un joueur se masque lui-meme', 'allow', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    profilePublic: false,
    updatedAt: serverTimestamp(),
  }));

/* ---------------- Messagerie en etoile ---------------- */

// La seule conversation qui existe est entre un utilisateur et Adfoot, quand
// l'interrupteur est leve. Il est baisse par defaut, et les cas ci-dessus le
// prouvent : toutes les conversations directes y ont fonctionne.

const SUPPORT = 'adfoot_support_1';

await env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doc(ctx.firestore(), 'users', SUPPORT), {
    uid: SUPPORT,
    nom: 'Support Adfoot',
    role: 'admin',
    authDisabled: false,
    emailVerified: true,
    isMinorProfile: false,
    profileSubmittedAt: new Date(),
  });
  await setDoc(doc(ctx.firestore(), 'public_profiles', SUPPORT), {
    uid: SUPPORT,
    nom: 'Support Adfoot',
    role: 'admin',
    allowMessages: true,
    isMinorProfile: false,
  });
  await setDoc(doc(ctx.firestore(), 'config', 'messaging'), {
    mediatedOnly: true,
    supportUids: [SUPPORT],
  });
});

// L'interrupteur leve : deux utilisateurs ne s'ouvrent plus de conversation.
await check('en mode mediatise, deux utilisateurs ne se parlent plus', 'deny', () =>
  setDoc(doc(player, 'conversations', 'conv_mediated_direct'), {
    utilisateurIds: [PLAYER, RECRUITER],
    readableBy: [PLAYER, RECRUITER],
  }));

// Mais chacun peut ecrire a Adfoot, et c'est tout l'objet du mode.
await check('en mode mediatise, un joueur ecrit a Adfoot', 'allow', () =>
  setDoc(doc(player, 'conversations', 'conv_mediated_support'), {
    utilisateurIds: [PLAYER, SUPPORT],
    readableBy: [PLAYER, SUPPORT],
  }));

// Un compte qui se nommerait Adfoot sans figurer dans la configuration ne
const newcomerUid = 'new-adult-awaiting-review';
await env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doc(ctx.firestore(), 'users', newcomerUid), {
    uid: newcomerUid, role: 'joueur', estActif: true, authDisabled: false,
    isMinorProfile: false, emailVerified: true, allowMessages: true,
    profileSubmissionRequired: true,
  });
});
const newcomer = env.authenticatedContext(newcomerUid).firestore();
await check('un adulte sans fiche publique peut ouvrir le support', 'allow', () =>
  setDoc(doc(newcomer, 'conversations', 'support-newcomer'), {
    utilisateurIds: [newcomerUid, SUPPORT], readableBy: [newcomerUid, SUPPORT],
  }));
// Exactly the scenario every mediated conversation starts with. Passing
// does not just prove canReceiveMessages() is logically true here -- a
// single-document write only gets a budget of 10 get()/exists() calls
// across the whole rule evaluation, and this direction (no public_profiles
// doc to short-circuit on, two fresh user docs, the conversation,
// config/messaging and isBlockedPair both ways) sits right at that edge.
// Measured on 2026-11-28 against this exact rule: 11 calls, one over
// budget, failing with a service error instead of a clean allow -- a
// newcomer could never send the first message to Adfoot Support at all.
// Fixed by letting canReceiveMessages() resolve Support, in either role,
// from already-cached documents before ever touching public_profiles.
await check('un adulte sans fiche publique peut ecrire le premier a Adfoot', 'allow', () =>
  setDoc(doc(newcomer, 'conversations', 'support-newcomer', 'messages', 'first'), {
    expediteurId: newcomerUid, destinataireId: SUPPORT, contenu: 'Bonjour', estLu: false,
  }));
await check('le support peut repondre a cet adulte avant publication', 'allow', () =>
  setDoc(doc(env.authenticatedContext(SUPPORT).firestore(), 'conversations', 'support-newcomer', 'messages', 'reply'), {
    expediteurId: SUPPORT, destinataireId: newcomerUid, contenu: 'Bienvenue', estLu: false,
  }));
await check('soumettre place le dossier en attente de verification', 'allow', () =>
  updateDoc(doc(newcomer, 'users', newcomerUid), {
    profileSubmittedAt: serverTimestamp(), profileVerificationStatus: 'pending',
  }));
await check('le titulaire ne valide pas son propre dossier', 'deny', () =>
  updateDoc(doc(newcomer, 'users', newcomerUid), {
    profileSubmittedAt: serverTimestamp(), profileVerificationStatus: 'verified',
  }));

// Un compte qui se nommerait Adfoot sans figurer dans la configuration ne
// l'est pas : la designation vient du document ecrit par le serveur, jamais
// du champ `role`, qu'une console peut modifier.
await env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doc(ctx.firestore(), 'users', 'faux_support'), {
    uid: 'faux_support',
    nom: 'Faux support',
    role: 'admin',
    authDisabled: false,
    emailVerified: true,
    isMinorProfile: false,
  });
});

await check('un faux support ne devient pas un canal autorise', 'deny', () =>
  setDoc(doc(player, 'conversations', 'conv_faux_support'), {
    utilisateurIds: [PLAYER, 'faux_support'],
    readableBy: [PLAYER, 'faux_support'],
  }));

// Decide le 2026-11-25 : un echange deja ouvert avant l'activation ne garde
// pas de droit acquis. Avant cette date, ce cas etait un 'allow' delibere
// (une sollicitation est un premier contact, un echange en cours etait
// considere comme un contact deja autorise) ; les clubs partenaires exigent
// desormais que *tout* message passe par Adfoot, sans cette exception.
await check('en mode mediatise, un echange en cours ne peut plus continuer', 'deny', () =>
  setDoc(doc(player, 'conversations', CONV, 'messages', 'm_mediated'), {
    expediteurId: PLAYER, destinataireId: RECRUITER,
    contenu: 'Suite de notre echange.', estLu: false,
  }));

// Interrupteur rebaisse : la suite de la suite ne doit pas heriter du mode.
await env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doc(ctx.firestore(), 'config', 'messaging'), {
    mediatedOnly: false,
    supportUids: [SUPPORT],
  });
});

await check('interrupteur baisse, les conversations directes reviennent', 'allow', () =>
  setDoc(doc(player, 'conversations', 'conv_direct_again'), {
    utilisateurIds: [PLAYER, RECRUITER],
    readableBy: [PLAYER, RECRUITER],
  }));

/* ---------------- Videos deposees par un club ---------------- */

// Le club controle le dossier sportif, jamais la personne. Appliquee aux
// videos, cette ligne veut dire que le joueur montre garde le dernier mot sur
// ce qui le montre, meme quand c'est son club qui a depose.

await env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doc(ctx.firestore(), 'videos', 'club_video'), {
    uid: RECRUITER,
    playerUid: PLAYER,
    uploadedByClubUid: RECRUITER,
    status: 'under_review',
    playerConsentRequired: true,
    playerConsentAt: null,
    updatedAt: new Date(),
  });
});

await check('le joueur montre lit une video deposee sur lui', 'allow', () =>
  getDoc(doc(player, 'videos', 'club_video')));

// Sans cela le club ne pourrait pas verifier que sa propre video est bien
// partie, ni suivre son passage en moderation.
await check('le club deposant relit sa video avant publication', 'allow', () =>
  getDoc(doc(recruiter, 'videos', 'club_video')));

await check('un tiers ne lit pas une video non publiee', 'deny', () =>
  getDoc(doc(outsider, 'videos', 'club_video')));

// Le point qui tient la ligne : laisser la suppression au seul auteur du
// depot donnerait au club le dernier mot sur une sequence montrant quelqu'un
// d'autre, et l'interesse n'aurait aucun recours.
await check('le joueur montre retire une video de lui', 'allow', () =>
  deleteDoc(doc(player, 'videos', 'club_video')));

await env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doc(ctx.firestore(), 'videos', 'club_video_2'), {
    uid: RECRUITER,
    playerUid: PLAYER,
    uploadedByClubUid: RECRUITER,
    status: 'under_review',
    updatedAt: new Date(),
  });
});

// Le club garde la sienne : une erreur de saisie ou un mauvais fichier se
// retire par celui qui l'a depose.
await check('le club retire la video qu il a deposee', 'allow', () =>
  deleteDoc(doc(recruiter, 'videos', 'club_video_2')));

await env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doc(ctx.firestore(), 'videos', 'club_video_3'), {
    uid: RECRUITER,
    playerUid: PLAYER,
    uploadedByClubUid: RECRUITER,
    status: 'under_review',
    updatedAt: new Date(),
  });
});

await check('un tiers ne retire pas une video de club', 'deny', () =>
  deleteDoc(doc(outsider, 'videos', 'club_video_3')));

/* ---------------- Rattachements club-joueur ---------------- */

// Zone de quarantaine : ce qu'un club declare vit la et nulle part ailleurs
// jusqu'a confirmation. Aucune ecriture cliente, et une lecture limitee aux
// trois parties concernees.

await env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doc(ctx.firestore(), 'player_club_links', 'lien_1'), {
    id: 'lien_1',
    clubUid: RECRUITER,
    clubName: 'AS Test',
    playerUid: PLAYER,
    status: 'declared',
    declaredFacts: {positionCodes: ['ST']},
  });
});

await check('le joueur concerne lit son rattachement', 'allow', () =>
  getDoc(doc(player, 'player_club_links', 'lien_1')));

await check('le club declarant lit le rattachement', 'allow', () =>
  getDoc(doc(recruiter, 'player_club_links', 'lien_1')));

// Un club qui verrait les rattachements d'un autre club lirait la carte de son
// effectif.
await check('un tiers ne lit pas un rattachement', 'deny', () =>
  getDoc(doc(outsider, 'player_club_links', 'lien_1')));

await check('un operateur admin lit un rattachement', 'allow', () =>
  getDoc(doc(admin, 'player_club_links', 'lien_1')));

// Un rattachement purge, ou un identifiant devenu faux dans une notification,
// doit repondre « rien » plutot que « refuse » : un refus se lit cote client
// comme une perte de droits.
await check('un rattachement absent repond rien, pas refuse', 'allow', () =>
  getDoc(doc(player, 'player_club_links', 'lien_inexistant')));

// Les transitions ne sont connues que des callables. Un club qui pourrait
// ecrire ici pourrait se declarer confirme.
await check('le club se declare confirme lui-meme', 'deny', () =>
  updateDoc(doc(recruiter, 'player_club_links', 'lien_1'), {
    status: 'confirmed',
  }));

await check('le joueur ecrit directement son rattachement', 'deny', () =>
  updateDoc(doc(player, 'player_club_links', 'lien_1'), {
    status: 'confirmed',
  }));

await check('un club cree un rattachement sans passer par le callable', 'deny', () =>
  setDoc(doc(recruiter, 'player_club_links', 'lien_direct'), {
    clubUid: RECRUITER,
    playerUid: PLAYER,
    status: 'confirmed',
  }));

await check('le club supprime un rattachement conteste', 'deny', () =>
  deleteDoc(doc(recruiter, 'player_club_links', 'lien_1')));

/* ---------------- Habilitation a enroler ---------------- */

// Le droit de declarer des joueurs ne vient jamais du role : un compte club
// doit recevoir une habilitation, accordee par l'administration contre un
// accord signe. Si ce champ etait ecrivable par son porteur, l'accord
// deviendrait une formalite que le club pourrait se dispenser de signer.

await check('un club s habilite lui-meme a enroler', 'deny', () =>
  updateDoc(doc(recruiter, 'users', RECRUITER), {
    clubEnrollment: {
      agreementRef: 'ACCORD-AUTO',
      validUntil: new Date('2030-01-01T00:00:00Z'),
    },
    updatedAt: serverTimestamp(),
  }));

await check('un joueur s habilite a enroler', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    clubEnrollment: {agreementRef: 'ACCORD-AUTO'},
    updatedAt: serverTimestamp(),
  }));

// Et il ne peut pas davantage voyager en passager d'une mise a jour de profil
// par ailleurs legitime.
await check('glisser une habilitation dans une edition de profil', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    bio: 'Attaquant rapide',
    clubEnrollment: {agreementRef: 'ACCORD-AUTO'},
    updatedAt: serverTimestamp(),
  }));

/* ---------------- Droits d'acces (membership) ---------------- */

// Le mecanisme de droits vaut ce que vaut cette garantie : si un joueur peut
// s'attribuer lui-meme un droit, tout le modele economique s'effondre en
// silence. `membership` est absent de la liste blanche canUpdateOwnProfile,
// donc seul le callable admin (Admin SDK, qui contourne les regles) l'ecrit.

await check("un joueur s'attribue un droit adfoot", 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    membership: { tier: 'adfoot', validUntil: null },
  }));

await check("un joueur prolonge son propre droit", 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    membership: { tier: 'external', validUntil: new Date('2030-01-01') },
  }));

await check("un joueur efface le droit d'un autre", 'deny', () =>
  updateDoc(doc(player, 'users', RIVAL), { membership: null }));

// Et le champ ne doit pas non plus pouvoir voyager avec une ecriture par
// ailleurs legitime.
await check("glisser un droit dans une mise a jour de profil", 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    bio: 'Milieu de terrain',
    membership: { tier: 'adfoot' },
  }));

/* ---------------- Liste blanche des offres et des evenements ---------------- */

// Le bloc d'auteur recopie dans une offre n'avait aucune borne de cles, et une
// offre est lisible par tout compte connecte. Les documents ecrits avant que
// les coordonnees quittent le profil portent encore `recruteur.email`.
//
// Une liste blanche, et non l'interdiction de `email` et `phone` nommement :
// interdire deux cles laisse passer la troisieme que quelqu'un inventera.

const offerOwner = {
  uid: RECRUITER, nom: 'N-recr', role: 'recruteur',
  photoProfil: '', estActif: true, authDisabled: false,
  emailVerified: true, createdByAdmin: true, profileVerified: false,
  profileVerificationStatus: 'unverified',
  profilePublic: true, allowMessages: true,
};

function offerPayload(overrides = {}) {
  return {
    id: 'offer_new',
    titre: 'Recherche lateral gauche U19',
    description: 'Essais en janvier.',
    dateDebut: new Date('2027-01-05'),
    dateFin: new Date('2027-01-20'),
    recruteur: offerOwner,
    candidats: [],
    statut: 'ouverte',
    dateCreation: new Date('2026-11-19'),
    localisation: 'Bamako',
    positionCodes: ['LB'],
    ageCategories: ['U19'],
    lastUpdated: serverTimestamp(),
    ...overrides,
  };
}

await check('le recruteur publie une offre conforme', 'allow', () =>
  setDoc(doc(recruiter, 'offres', 'offer_new'), offerPayload()));

await check("une offre qui porte l'e-mail de son auteur", 'deny', () =>
  setDoc(doc(recruiter, 'offres', 'offer_leak'), offerPayload({
    id: 'offer_leak',
    recruteur: {...offerOwner, email: 'contact@club.ml'},
  })));

await check('une offre qui porte une cle inventee sur son auteur', 'deny', () =>
  setDoc(doc(recruiter, 'offres', 'offer_leak2'), offerPayload({
    id: 'offer_leak2',
    recruteur: {...offerOwner, whatsapp: '+223 76 12 34 56'},
  })));

await check('une offre qui porte un champ hors modele', 'deny', () =>
  setDoc(doc(recruiter, 'offres', 'offer_leak3'), offerPayload({
    id: 'offer_leak3',
    contactEmail: 'contact@club.ml',
  })));

// Le cas que la variante `diff` protege : une offre ancienne, dont le bloc
// porte une cle que plus aucun formulaire n'ecrit, doit rester corrigible par
// son auteur. Le rattrapage serveur la nettoie ; la regle ne lui ferme pas sa
// propre annonce.
await check('le recruteur corrige une offre ancienne sans toucher son bloc', 'allow', () =>
  updateDoc(doc(recruiter, 'offres', OFFER), {
    titre: 'Titre corrige',
    lastUpdated: serverTimestamp(),
  }));

await check("le recruteur reecrit un bloc ancien tel quel", 'deny', () =>
  updateDoc(doc(recruiter, 'offres', OFFER), {
    recruteur: {...offerOwner, email: 'contact@club.ml'},
    lastUpdated: serverTimestamp(),
  }));

await check("le recruteur assainit le bloc de son offre ancienne", 'allow', () =>
  updateDoc(doc(recruiter, 'offres', OFFER), {
    recruteur: offerOwner,
    lastUpdated: serverTimestamp(),
  }));

// Trouve par une revue de code le 2026-11-25 : seules les cles et le texte
// du bloc etaient controles au update, jamais l'identite qu'il porte.
// L'auteur legitime d'une offre pouvait donc la reassigner a un tiers --
// l'offre semblait alors publiee par ce tiers sans son accord, et son uid
// devenait seul admis pour toute correction ou suppression suivante.
await check("le recruteur ne reassigne pas son offre a un tiers", 'deny', () =>
  updateDoc(doc(recruiter, 'offres', OFFER), {
    recruteur: {...offerOwner, uid: RIVAL},
    lastUpdated: serverTimestamp(),
  }));

await check("glisser un champ hors modele dans une mise a jour d'offre", 'deny', () =>
  updateDoc(doc(recruiter, 'offres', OFFER), {
    titre: 'Titre',
    contactPhone: '76123456',
    lastUpdated: serverTimestamp(),
  }));

const eventOwner = {...offerOwner};

// Meme ecart que pour une offre (voir "le recruteur ne reassigne pas son
// offre a un tiers") : seules les cles et le texte du bloc organisateur
// etaient controles au update, jamais l'identite qu'il porte.
await check("l'organisateur ne reassigne pas son evenement a un tiers", 'deny', () =>
  updateDoc(doc(recruiter, 'events', EVENT), {
    organisateur: {...eventOwner, uid: RIVAL},
    lastUpdated: serverTimestamp(),
  }));

await check("l'organisateur publie un evenement conforme", 'allow', () =>
  setDoc(doc(recruiter, 'events', 'event_new'), {
    id: 'event_new',
    titre: 'Detection U17',
    description: 'Inscriptions sur place.',
    dateDebut: new Date('2027-02-01'),
    dateFin: new Date('2027-02-02'),
    organisateur: eventOwner,
    participants: [],
    statut: 'ouvert',
    lieu: 'Stade Modibo Keita',
    estPublic: true,
    createdAt: new Date('2026-11-19'),
    positionCodes: [],
    ageCategories: ['U17'],
  }));

// P0-1 : des phrases francaises et anglaises ordinaires contenant "at" dans un
// mot (formation, contrat, championnat, candidature) ou suivies d'un point + espace
// ne doivent jamais etre prises pour une adresse e-mail obfusquee.
await check('une offre en francais normal (formation/contrat/championnat) passe', 'allow', () =>
  setDoc(doc(recruiter, 'offres', 'offer_french_ok'), offerPayload({
    id: 'offer_french_ok',
    titre: 'Formation. Venez nombreux',
    description: 'Contrat pro. Club de Bamako. Championnat national. Venez nombreux. Played at Bamako. Very fast winger.',
  })));

await check('une offre avec adresse obfusquee (at) et (dot) est refusee', 'deny', () =>
  setDoc(doc(recruiter, 'offres', 'offer_obf_deny'), offerPayload({
    id: 'offer_obf_deny',
    description: 'Ecrire a moussa (at) gmail (dot) com',
  })));

await check("un evenement qui porte l'e-mail de son auteur", 'deny', () =>
  setDoc(doc(recruiter, 'events', 'event_leak'), {
    id: 'event_leak',
    titre: 'Detection U17',
    description: 'Inscriptions sur place.',
    dateDebut: new Date('2027-02-01'),
    dateFin: new Date('2027-02-02'),
    organisateur: {...eventOwner, email: 'contact@club.ml'},
    participants: [],
    statut: 'ouvert',
    lieu: 'Stade Modibo Keita',
    estPublic: true,
    createdAt: new Date('2026-11-19'),
  }));

// Les signalements portent le texte d'origine, c'est-a-dire exactement ce que
// le nettoyage a retire de la surface publique. Ferme a tout client, et
// d'abord a l'auteur du signalement, qui est celui qu'il concerne.
await check('un compte lit les signalements de coordonnees', 'deny', () =>
  getDoc(doc(player, 'contact_leak_reports', 'offres__offer_1')));

await check("l'auteur de l'annonce lit son propre signalement", 'deny', () =>
  getDoc(doc(recruiter, 'contact_leak_reports', 'offres__offer_1')));

await check('un compte ecrit dans les signalements', 'deny', () =>
  setDoc(doc(recruiter, 'contact_leak_reports', 'offres__offer_2'), {
    fields: [],
  }));

// Et ouvert a l'administration, qui en est la seule audience : ferme aux deux
// sens, le signalement existait sans pouvoir servir a personne.
await check('un operateur admin lit les signalements', 'allow', () =>
  getDoc(doc(admin, 'contact_leak_reports', 'offres__offer_1')));

await check('un operateur admin liste les signalements', 'allow', () =>
  getDocs(query(
    collection(admin, 'contact_leak_reports'),
    where('collection', '==', 'offres'),
  )));

await check("un operateur admin ne retouche pas une trace", 'deny', () =>
  setDoc(doc(admin, 'contact_leak_reports', 'offres__offer_1'), {
    fields: [],
  }));

/* ---------------- Piece de statut contractuel ---------------- */

// Le statut contractuel public ne s'affiche que sur piece approuvee, et
// `contractStatusProof` porte ce verdict. Si son titulaire pouvait y ecrire
// « approved », l'examen deviendrait decoratif -- or c'est l'examen qui fait
// toute la valeur du statut publie. Meme regime que `membership` et
// `clubEnrollment` juste au-dessus : absent de canUpdateOwnProfile, donc
// ecrit par le seul callable reviewContractStatusProof.

await check('un joueur approuve sa propre piece de statut', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    contractStatusProof: {
      status: 'approved',
      approvedContractStatus: 'free',
    },
  }));

await check('un joueur declare avoir depose une piece', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    contractStatusProof: {status: 'pending', fileUrl: 'gs://b/x.pdf'},
  }));

await check('glisser une piece approuvee dans une edition de profil', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    bio: 'Attaquant disponible',
    contractStatus: 'free',
    contractStatusProof: {status: 'approved', approvedContractStatus: 'free'},
    profileVerified: false,
    profileVerificationStatus: 'pending',
    profileVerificationUpdatedAt: serverTimestamp(),
    profileVerificationUpdatedBy: PLAYER,
    profileVerificationInvalidatedAt: serverTimestamp(),
    profileVerificationInvalidatedBy: PLAYER,
    profileVerificationInvalidationReason: 'profile_updated_by_user',
    updatedAt: serverTimestamp(),
  }));

await check("un joueur ecarte la piece d'un autre", 'deny', () =>
  updateDoc(doc(player, 'users', RIVAL), {
    contractStatusProof: {status: 'rejected'},
  }));

// Le joueur garde en revanche le droit d'ecrire son statut : c'est sa
// declaration, et elle reste visible sur sa fiche privee. Ce que la piece
// commande, c'est sa publication, pas sa saisie.
await check('un joueur declare son statut contractuel', 'allow', () =>
  updateDoc(doc(player, 'users', PLAYER), {
    contractStatus: 'free',
    contractEndDate: null,
    updatedAt: serverTimestamp(),
  }));

// La file de destruction nomme le chemin exact des objets a detruire : la
// lecture suffirait a reconstruire ce que le stockage refuse de servir.
await check("un joueur lit la file de destruction des pieces", 'deny', () =>
  getDoc(doc(player, 'contract_proof_purges', 'purge_1')));

await check("un joueur ecrit dans la file de destruction", 'deny', () =>
  setDoc(doc(player, 'contract_proof_purges', 'purge_2'), {
    uid: PLAYER,
    objectPath: 'identityDocuments/x/contractProofs/contract_1.pdf',
    purgeAfter: new Date('2030-01-01T00:00:00Z'),
  }));

/* ---------------- Listes de favoris (recruteurs / agents / clubs) ---------------- */

await check('un recruteur cree une liste de favoris', 'allow', () =>
  setDoc(doc(recruiter, 'users', RECRUITER, 'favorite_lists', 'list_mercato'), {
    name: 'Mercato ete',
    description: 'Attaquants prioritaires',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  }));

await check('un recruteur renomme sa liste de favoris', 'allow', () =>
  updateDoc(doc(recruiter, 'users', RECRUITER, 'favorite_lists', 'list_mercato'), {
    name: 'Mercato hiver',
    description: 'Ailiers prioritaires',
    updatedAt: serverTimestamp(),
  }));

await check('un recruteur ne cree pas une liste au nom vide', 'deny', () =>
  setDoc(doc(recruiter, 'users', RECRUITER, 'favorite_lists', 'list_empty'), {
    name: '   ',
    description: '',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  }));

await check('un joueur ne peut pas creer de liste de favoris', 'deny', () =>
  setDoc(doc(player, 'users', PLAYER, 'favorite_lists', 'list_player'), {
    name: 'Ma liste',
    description: '',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  }));

await check('un tiers ne peut pas lire les listes de favoris dun recruteur', 'deny', () =>
  getDoc(doc(player, 'users', RECRUITER, 'favorite_lists', 'list_mercato')));

await check('un recruteur ajoute un joueur adulte public en favori', 'allow', () =>
  setDoc(doc(recruiter, 'users', RECRUITER, 'favorites', RIVAL), {
    playerUid: RIVAL,
    listIds: ['list_mercato'],
    note: 'Tres bon pied gauche',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  }));

await check('un recruteur met a jour les listes et la note dun favori', 'allow', () =>
  updateDoc(doc(recruiter, 'users', RECRUITER, 'favorites', RIVAL), {
    listIds: [],
    note: 'A revoir au prochain match',
    updatedAt: serverTimestamp(),
  }));

// PLAYER a passe son profil en prive plus haut dans cette suite (L825).
await check('un recruteur ne peut pas ajouter un joueur au profil prive en favori', 'deny', () =>
  setDoc(doc(recruiter, 'users', RECRUITER, 'favorites', PLAYER), {
    playerUid: PLAYER,
    listIds: [],
    note: '',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  }));

await check('un recruteur ne peut pas mettre un autre recruteur en favori', 'deny', () =>
  setDoc(doc(recruiter, 'users', RECRUITER, 'favorites', VERIFIED_SCOUT), {
    playerUid: VERIFIED_SCOUT,
    listIds: [],
    note: '',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  }));

// Majeur, actif, profil public, mais jamais soumis a l'examen : aucune
// projection publique, donc pas decouvrable, donc pas favorisable non plus.
const NEVER_SUBMITTED = 'never_submitted_player_1';
await env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doc(ctx.firestore(), 'users', NEVER_SUBMITTED), {
    ...embedded(NEVER_SUBMITTED, 'joueur'),
  });
});
await check('un recruteur ne peut pas ajouter un joueur jamais soumis en favori', 'deny', () =>
  setDoc(doc(recruiter, 'users', RECRUITER, 'favorites', NEVER_SUBMITTED), {
    playerUid: NEVER_SUBMITTED,
    listIds: [],
    note: '',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  }));

for (const [suffix, status, verdict] of [
  ['pending', ' Pending ', 'deny'],
  ['rejected', ' Rejected ', 'deny'],
]) {
  const uid = 'adult_review_' + suffix;
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'users', uid), {
      ...embedded(uid, 'joueur'),
      profileVerificationStatus: status,
    });
  });
  await check('favori adulte avec statut historique ' + suffix, verdict, () =>
    setDoc(doc(recruiter, 'users', RECRUITER, 'favorites', uid), {
      playerUid: uid, listIds: [], note: '',
      createdAt: serverTimestamp(), updatedAt: serverTimestamp(),
    }));
}

await check('un recruteur non verifie ne peut pas ajouter un mineur en favori', 'deny', () =>
  setDoc(doc(recruiter, 'users', RECRUITER, 'favorites', MINOR), {
    playerUid: MINOR,
    listIds: [],
    note: '',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  }));

await check('un recruteur verifie peut ajouter un mineur approuve en favori', 'allow', () =>
  setDoc(doc(verifiedScout, 'users', VERIFIED_SCOUT, 'favorites', MINOR), {
    playerUid: MINOR,
    listIds: [],
    note: 'Vu en tournoi U17',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  }));

await check('un joueur ne peut pas lire les favoris dun recruteur', 'deny', () =>
  getDoc(doc(player, 'users', RECRUITER, 'favorites', RIVAL)));

await check('lire un favori inexistant renvoie absent et non refuse', 'allow', () =>
  getDoc(doc(recruiter, 'users', RECRUITER, 'favorites', 'nonexistent_player_uid')));

await check('supprimer une liste avec retrait atomique sur les favoris (batch arrayRemove)', 'allow', async () => {
  await setDoc(doc(recruiter, 'users', RECRUITER, 'favorite_lists', 'list_batch'), {
    name: 'Batch test',
    description: '',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  });
  await updateDoc(doc(recruiter, 'users', RECRUITER, 'favorites', RIVAL), {
    listIds: ['list_batch'],
    updatedAt: serverTimestamp(),
  });
  const batch = writeBatch(recruiter);
  batch.update(doc(recruiter, 'users', RECRUITER, 'favorites', RIVAL), {
    listIds: arrayRemove('list_batch'),
    updatedAt: serverTimestamp(),
  });
  batch.delete(doc(recruiter, 'users', RECRUITER, 'favorite_lists', 'list_batch'));
  await batch.commit();
});

await check('un recruteur retire un joueur de ses favoris', 'allow', () =>
  deleteDoc(doc(recruiter, 'users', RECRUITER, 'favorites', RIVAL)));

await check('un recruteur supprime sa liste de favoris', 'allow', () =>
  deleteDoc(doc(recruiter, 'users', RECRUITER, 'favorite_lists', 'list_mercato')));

// Agents, clubs et fans : verifie les trois autres roles et le blocage.
await env.withSecurityRulesDisabled(async (ctx) => {
  const db = ctx.firestore();
  for (const [uid, role] of [
    ['fav_agent_1', 'agent'],
    ['fav_club_1', 'club'],
    ['fav_fan_1', 'fan'],
  ]) {
    await setDoc(doc(db, 'users', uid), {
      ...embedded(uid, role),
      profileSubmittedAt: new Date(),
    });
  }
  await setDoc(doc(db, 'blocks', `fav_agent_1_${RIVAL}`), {
    blockerUid: 'fav_agent_1',
    blockedUid: RIVAL,
    createdAt: new Date(),
  });
});

const favAgent = env.authenticatedContext('fav_agent_1').firestore();
const favClub = env.authenticatedContext('fav_club_1').firestore();
const favFan = env.authenticatedContext('fav_fan_1').firestore();

await check('un agent cree une liste de favoris', 'allow', () =>
  setDoc(doc(favAgent, 'users', 'fav_agent_1', 'favorite_lists', 'agent_list'), {
    name: 'Ailiers U21',
    description: '',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  }));

await check('un club cree une liste et ajoute un joueur adulte public', 'allow', async () => {
  await setDoc(doc(favClub, 'users', 'fav_club_1', 'favorite_lists', 'club_list'), {
    name: 'Recrutement ete',
    description: '',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  });
  await setDoc(doc(favClub, 'users', 'fav_club_1', 'favorites', RIVAL), {
    playerUid: RIVAL,
    listIds: ['club_list'],
    note: 'Cible prioritaire',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  });
});

await check('un fan ne peut pas creer de liste de favoris', 'deny', () =>
  setDoc(doc(favFan, 'users', 'fav_fan_1', 'favorite_lists', 'fan_list'), {
    name: 'Mes joueurs',
    description: '',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  }));

await check('un agent ne peut pas ajouter un joueur bloque en favori', 'deny', () =>
  setDoc(doc(favAgent, 'users', 'fav_agent_1', 'favorites', RIVAL), {
    playerUid: RIVAL,
    listIds: [],
    note: '',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  }));

await check('un agent ne peut pas ajouter un mineur en favori', 'deny', () =>
  setDoc(doc(favAgent, 'users', 'fav_agent_1', 'favorites', MINOR), {
    playerUid: MINOR,
    listIds: [],
    note: '',
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  }));

// Hydratation par lectures unitaires `allow get` sur public_profiles :
// un profil supprime/absent (`resource == null`) renvoie exists()=false sans
// casser le lot, et un mineur reste lisible pour le recruteur verifie mais
// refuse pour un agent sans contaminer les autres lectures.
await check('hydratation favoris verifie : adulte, mineur et absent par getDoc', 'allow', async () => {
  const [adultDoc, minorDoc, missingDoc] = await Promise.all([
    getDoc(doc(verifiedScout, 'public_profiles', RIVAL)),
    getDoc(doc(verifiedScout, 'public_profiles', MINOR)),
    getDoc(doc(verifiedScout, 'public_profiles', 'deleted_favorite_uid')),
  ]);
  if (!adultDoc.exists() || !minorDoc.exists() || missingDoc.exists()) {
    throw new Error('Unexpected hydration snapshot states for verified scout');
  }
});

await check('hydratation favoris agent : adulte et absent par getDoc', 'allow', async () => {
  const [adultDoc, missingDoc] = await Promise.all([
    getDoc(doc(favAgent, 'public_profiles', RIVAL)),
    getDoc(doc(favAgent, 'public_profiles', 'deleted_favorite_uid')),
  ]);
  if (!adultDoc.exists() || missingDoc.exists()) {
    throw new Error('Unexpected hydration snapshot states for agent');
  }
});

await check('hydratation favoris agent : lecture unitaire d un mineur refusee', 'deny', () =>
  getDoc(doc(favAgent, 'public_profiles', MINOR)));

// Regression budget d'expressions Phase 2 : offre et evenement avec tous les
// champs texte renseignes (9 champs sur offre, 8 sur evenement).
const fullRecruiterOwner = {
  ...offerOwner,
  nom: 'Moussa Kone',
  nomClub: 'Stade Malien de Bamako',
  ligue: 'Ligue 1 Orange Mali',
  entreprise: 'Cellule Recrutement Bamako',
  team: 'Equipe Premiere Senior',
};
await check('offre complete (9 champs texte) reste sous le plafond d expressions', 'allow', () =>
  setDoc(doc(recruiter, 'offres', 'offer_full_budget'), offerPayload({
    id: 'offer_full_budget',
    titre: 'Recrutement attaquant polyvalent saison 2026-2027',
    description: 'Poste titulaire en championnat national, essais prevus au stade municipal.',
    localisation: 'Bamako, Mali',
    remuneration: '1 500 000 FCFA par mois',
    recruteur: fullRecruiterOwner,
  })));
await check('mise a jour offre complete (9 champs texte) reste sous le plafond', 'allow', () =>
  updateDoc(doc(recruiter, 'offres', 'offer_full_budget'), {
    titre: 'Recrutement attaquant polyvalent confirme 2026-2027',
    description: 'Description mise a jour pour la periode de detection estivale.',
    localisation: 'Bamako, Commune IV',
    remuneration: '1 800 000 FCFA par mois',
    recruteur: fullRecruiterOwner,
    lastUpdated: serverTimestamp(),
  }));
await check('evenement complet (8 champs texte) reste sous le plafond d expressions', 'allow', () =>
  setDoc(doc(recruiter, 'events', 'event_full_budget'), {
    id: 'event_full_budget',
    titre: 'Journee de detection regionale U19 2026-2027',
    description: 'Seances techniques et opposition sur grand terrain.',
    dateDebut: new Date('2027-03-10'),
    dateFin: new Date('2027-03-12'),
    organisateur: fullRecruiterOwner,
    participants: [],
    statut: 'ouvert',
    lieu: 'Stade Modibo Keita, Bamako',
    estPublic: true,
    createdAt: new Date('2026-11-23'),
    positionCodes: ['ST', 'RW'],
    ageCategories: ['U19'],
  }));

// Regression messagerie : unreadCountByUser imbrique via setDoc(..., merge: true)
await check('conversation unreadCountByUser imbrique mis a jour via merge', 'allow', async () => {
  await setDoc(doc(player, 'conversations', CONV), {
    lastMessage: 'Bonjour',
    lastMessageDate: new Date('2026-11-23T10:00:00Z'),
    updatedAt: serverTimestamp(),
    unreadCountByUser: {[RIVAL]: increment(1), [PLAYER]: 0},
  }, {merge: true});
  const snap = await getDoc(doc(player, 'conversations', CONV));
  const data = snap.data() ?? {};
  if (Object.keys(data).some((k) => k.startsWith('unreadCountByUser.'))) {
    throw new Error('Unexpected literal dotted unreadCountByUser field written');
  }
});

// Regression birthDate : un adulte ayant deja enregistre sa date ne peut plus l effacer
await env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doc(ctx.firestore(), 'users', PLAYER, 'private', 'contact'), {
    phone: '+22370000001',
    birthDate: new Date('1998-04-12T00:00:00Z'),
  });
});
await check('adulte ne peut pas effacer une date de naissance deja enregistree', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER, 'private', 'contact'), {
    birthDate: deleteField(),
  }));
await check('adulte ne peut pas mettre a null une date de naissance deja enregistree', 'deny', () =>
  updateDoc(doc(player, 'users', PLAYER, 'private', 'contact'), {
    birthDate: null,
  }));

// Regression contact_intakes : champ arbitraire hors liste blanche refuse
await check('contact_intakes refuse les cles arbitraires hors schema', 'deny', () =>
  setDoc(doc(player, 'contact_intakes', 'intake_extra_key'), {
    ...intakeData,
    injectedAdminNote: 'bypass',
  }));

// Pass 3 : une paire bloquee ne peut ni postuler a une offre, ni s inscrire a un evenement,
// ni creer une demande de contact guidee.
const BLOCKED_PLAYER = 'pass3_blocked_player';
const BLOCKED_REC = 'pass3_blocked_recruiter';
const BLOCKED_OFFER = 'pass3_blocked_offer';
const BLOCKED_EVENT = 'pass3_blocked_event';
await env.withSecurityRulesDisabled(async (ctx) => {
  const db = ctx.firestore();
  for (const [uid, role] of [[BLOCKED_PLAYER, 'joueur'], [BLOCKED_REC, 'recruteur']]) {
    const p = { ...embedded(uid, role), profileSubmittedAt: new Date(), authDisabled: false };
    await setDoc(doc(db, 'users', uid), p);
    await setDoc(doc(db, 'public_profiles', uid), p);
  }
  await setDoc(doc(db, 'blocks', `${BLOCKED_REC}_${BLOCKED_PLAYER}`), {
    blockerUid: BLOCKED_REC,
    blockedUid: BLOCKED_PLAYER,
  });
  await setDoc(doc(db, 'offres', BLOCKED_OFFER), {
    statut: 'ouverte',
    recruteur: embedded(BLOCKED_REC, 'recruteur'),
    candidats: [],
    vues: 0,
    viewedBy: [],
  });
  await setDoc(doc(db, 'events', BLOCKED_EVENT), {
    statut: 'ouvert',
    organisateur: embedded(BLOCKED_REC, 'recruteur'),
    participants: [],
  });
});
const blockedPlayerDb = env.authenticatedContext(BLOCKED_PLAYER).firestore();
await check('un joueur bloque ne peut pas postuler a l offre du recruteur', 'deny', () =>
  updateDoc(doc(blockedPlayerDb, 'offres', BLOCKED_OFFER), {
    candidats: [embedded(BLOCKED_PLAYER, 'joueur')],
    lastUpdated: serverTimestamp(),
  }));
await check('un joueur bloque ne peut pas s inscrire a l evenement du recruteur', 'deny', () =>
  updateDoc(doc(blockedPlayerDb, 'events', BLOCKED_EVENT), {
    participants: [embedded(BLOCKED_PLAYER, 'joueur')],
    lastUpdated: serverTimestamp(),
  }));

// Regression admission evenement : le formulaire promet que desactiver
// "Inscription ouverte a tous" laisse l'organisateur choisir, mais ni cette
// regle ni la transaction mobile ne lisaient estPublic avant correction.
const SELECTION_EVENT = 'event_selection_only';
const FULL_EVENT = 'event_capacity_full';
await env.withSecurityRulesDisabled(async (ctx) => {
  const db = ctx.firestore();
  await setDoc(doc(db, 'events', SELECTION_EVENT), {
    statut: 'ouvert',
    organisateur: embedded(RECRUITER, 'recruteur'),
    participants: [],
    estPublic: false,
  });
  await setDoc(doc(db, 'events', FULL_EVENT), {
    statut: 'ouvert',
    organisateur: embedded(RECRUITER, 'recruteur'),
    participants: [rivalRow],
    estPublic: true,
    capaciteMax: 1,
  });
});
await check('un joueur ne s\'inscrit pas a un evenement sur selection', 'deny', () =>
  updateDoc(doc(player, 'events', SELECTION_EVENT), {
    participants: [playerRow],
    lastUpdated: serverTimestamp(),
  }));
await check('un joueur ne s\'inscrit pas a un evenement complet', 'deny', () =>
  updateDoc(doc(player, 'events', FULL_EVENT), {
    participants: [rivalRow, playerRow],
    lastUpdated: serverTimestamp(),
  }));
await check('l\'organisateur selectionne lui-meme un participant sur un evenement sur selection', 'allow', () =>
  updateDoc(doc(recruiter, 'events', SELECTION_EVENT), {
    participants: [playerRow],
    lastUpdated: serverTimestamp(),
  }));

await check('un utilisateur bloque ne peut pas creer de contact_intake vers le bloqueur', 'deny', () => {
  const batch = writeBatch(blockedPlayerDb);
  batch.set(doc(blockedPlayerDb, 'contact_intakes', 'pass3_blocked_intake'), {
    id: 'pass3_blocked_intake',
    requesterUid: BLOCKED_PLAYER,
    targetUid: BLOCKED_REC,
    requesterRole: 'joueur',
    targetRole: 'recruteur',
    contextType: 'profile',
    contextId: BLOCKED_REC,
    contextTitle: 'Profil',
    contactReason: 'opportunity',
    introMessage: 'Bonjour',
    status: 'new',
    agencyFollowUpStatus: 'new',
    requesterSnapshot: { uid: BLOCKED_PLAYER, nom: 'Blocked Player', role: 'joueur' },
    targetSnapshot: { uid: BLOCKED_REC, nom: 'Blocked Recruiter', role: 'recruteur' },
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  });
  batch.set(doc(blockedPlayerDb, 'contact_intake_limits', BLOCKED_PLAYER), {
    lastIntakeAt: serverTimestamp(),
  });
  return batch.commit();
});

/* ---------------- Report ---------------- */

await checkManagedProfiles(check);
await checkClubEnrollment(check);
await checkManagedPlayers(check);

let failed = 0;
console.log('');
for (const r of results) {
  const verdict = r.ok ? 'OK  ' : 'ECHEC';
  if (!r.ok) failed += 1;
  console.log(`${verdict}  [${r.expectation === 'allow' ? 'autorise' : 'refuse '}]  ${r.name}`);
  if (!r.ok) console.log(`        -> ${r.error}`);
}
console.log('');
console.log(`${results.length - failed}/${results.length} conformes`);

await env.cleanup();
process.exit(failed ? 1 : 0);
