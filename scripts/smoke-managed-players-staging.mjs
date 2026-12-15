// Exercise the deployed callables through the client SDK. The disposable
// club has a single slot. No real club, administrator or invitation is used.
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {cert, initializeApp as admin, deleteApp as closeAdmin} from 'firebase-admin/app';
import {getAuth as adminAuth} from 'firebase-admin/auth';
import {getFirestore as adminFirestore} from 'firebase-admin/firestore';
import {initializeApp, deleteApp} from 'firebase/app';
import {getAuth, signInWithCustomToken, signOut} from 'firebase/auth';
import {getFunctions, httpsCallable} from 'firebase/functions';
import {getFirestore, getDocs, collection, query, where, orderBy, terminate} from 'firebase/firestore/lite';

const projectId = 'adfoot-staging';
const account = JSON.parse(await readFile(process.argv[2], 'utf8'));
const config = JSON.parse(await readFile('config/mobile/staging.json', 'utf8'));
assert.equal(account.project_id, projectId);
assert.equal(config.FIREBASE_PROJECT_ID, projectId);
assert.equal(config.APP_ENV, 'staging');
assert.ok(!process.env.FIRESTORE_EMULATOR_HOST && !process.env.FIREBASE_AUTH_EMULATOR_HOST);
const ops = admin({credential: cert(account), projectId});
const db = adminFirestore(ops);
const users = adminAuth(ops);
const client = initializeApp({projectId, apiKey: config.FIREBASE_WEB_API_KEY, appId: config.FIREBASE_WEB_APP_ID});
const auth = getAuth(client);
const clientDb = getFirestore(client);
const functions = getFunctions(client, 'europe-west1');
const call = async (name, data) => {
  const result = await httpsCallable(functions, name, {timeout: 60000})(data);
  assert.ok(result.data.success, name);
  return result.data.data;
};
const uid = 'roster-smoke-' + randomUUID();
const club = db.doc('users/' + uid);
const cards = 'managed_player_declarations';
// The Lite client always reads from the server with this club's credentials.
const readRoster = async () => {
  const roster = query(collection(clientDb, cards),
    where('clubUid', '==', uid), orderBy('declaredAt', 'desc'));
  for (let attempt = 1; ; attempt++) {
    try {
      return await getDocs(roster);
    } catch (error) {
      if (error.code !== 'unavailable' || attempt >= 3) throw error;
      console.warn('Roster unavailable, retrying', attempt);
      await new Promise(resolve => setTimeout(resolve, 1500 * attempt));
    }
  }
};
let created = false;
let seeded = false;
try {
  await users.createUser({uid});
  created = true;
  await club.create({uid, nom: 'Recette club', role: 'club', estActif: true,
    authDisabled: false, emailVerified: true, isMinorProfile: false, profilePublic: false,
    clubEnrollment: {agreementRef: 'RECETTE', managedPlayerLimit: 1,
      grantedAt: new Date(), validUntil: new Date(Date.now() + 3600000)}});
  seeded = true;
  await signInWithCustomToken(auth, await users.createCustomToken(uid));
  const form = {requestId: randomUUID(), nom: 'Recette joueur', birthDate: '2000-05-01',
    declaredFacts: {positionCodes: ['ST'], nationalities: ['ML']}};
  await assert.rejects(call('declareManagedPlayer', {...form, declaredFacts: {}}),
    {code: 'functions/invalid-argument'});
  const first = await call('declareManagedPlayer', form);
  assert.deepEqual(await call('declareManagedPlayer', form), first);
  const playerUid = first.managedPlayerUid;
  const player = db.doc('users/' + playerUid);
  const before = await player.get();
  assert.equal(before.get('managedByClubUid'), uid);
  assert.equal(before.get('followersList'), undefined);
  assert.equal(before.get('followingsList'), undefined);
  assert.equal((await readRoster()).size, 1);
  console.log('Required facts and single-slot creation verified');
  const change = {requestId: randomUUID(), playerUid, replacesDeclarationId: first.declarationId,
    declaredFacts: {...form.declaredFacts, heightCm: 178}};
  const revised = await call('submitManagedPlayerDeclaration', change);
  assert.deepEqual(await call('submitManagedPlayerDeclaration', change), revised);
  assert.notEqual(first.declarationId, revised.declarationId);
  const roster = await readRoster();
  assert.equal(roster.size, 2);
  assert.deepEqual(roster.docs.map(doc => doc.get('status')), ['pending_review', 'withdrawn']);
  console.log('Correction replay and client roster verified');
  await call('archiveManagedPlayer', {playerUid});
  await call('archiveManagedPlayer', {playerUid});
  assert.equal((await player.get()).get('managedPlayerArchived'), true);
  assert.equal((await db.doc('public_profiles/' + playerUid).get()).exists, false);
  assert.ok((await readRoster()).docs.every(doc => doc.get('status') === 'withdrawn'));
  console.log('Withdrawal and projection removal verified');
} finally {
  try {
    await signOut(auth);
    if (seeded) {
      const [declarations, players] = await Promise.all([
        db.collection(cards).where('clubUid', '==', uid).get(),
        db.collection('users').where('managedByClubUid', '==', uid).get(),
      ]);
      const batch = db.batch();
      for (const doc of declarations.docs) batch.delete(doc.ref);
      for (const doc of players.docs) {
        assert.ok(doc.get('isManagedProfile') && doc.get('managedByClubUid') === uid);
        batch.delete(doc.ref.collection('private').doc('contact'));
        batch.delete(doc.ref);
        batch.delete(db.doc('public_profiles/' + doc.id));
      }
      batch.delete(club);
      batch.delete(db.doc('public_profiles/' + uid));
      await batch.commit();
      console.log('Disposable roster removed');
    }
  } finally {
    if (created) await users.deleteUser(uid);
    await terminate(clientDb);
    await deleteApp(client);
    await closeAdmin(ops);
  }
}
