#!/usr/bin/env node
// Creates disposable fixtures only on the explicitly selected project.
import {readFile} from 'node:fs/promises';
import {resolve} from 'node:path';
import {randomUUID} from 'node:crypto';
import assert from 'node:assert/strict';

const args = process.argv.slice(2);
if (args.length !== 4 || args[0] !== '--credentials' || args[2] !== '--environment' ||
    !['staging', 'production'].includes(args[3])) throw new Error('Expected --credentials PATH --environment staging|production');
const environment = args[3];
const projectId = `adfoot-${environment}`;
const account = JSON.parse(await readFile(resolve(args[1]), 'utf8'));
if (account.type !== 'service_account' || account.project_id !== projectId) throw new Error('Project/credentials mismatch');
const config = JSON.parse(await readFile(`config/mobile/${environment}.json`, 'utf8'));
if (config.FIREBASE_PROJECT_ID !== projectId) throw new Error('Project/config mismatch');
if (process.env.FIRESTORE_EMULATOR_HOST || process.env.FIREBASE_AUTH_EMULATOR_HOST) throw new Error('Unexpected emulator configuration');
// Reject the target before loading the SDKs or initializing any cloud client.
const {cert, initializeApp: initializeAdmin, deleteApp: deleteAdmin} = await import('firebase-admin/app');
const {getAuth: getAdminAuth} = await import('firebase-admin/auth');
const {getFirestore: getAdminFirestore} = await import('firebase-admin/firestore');
const {initializeApp, deleteApp} = await import('firebase/app');
const {getAuth, signInWithCustomToken, signOut} = await import('firebase/auth');
const {getFirestore, getDocsFromServer, collection, query, where, orderBy, limit, doc, setDoc, serverTimestamp, terminate} = await import('firebase/firestore');
const publicOrigin = `https://${projectId}.web.app`;
const adminOrigin = environment === 'staging' ? 'https://adfoot-admin-staging.web.app' : 'https://adfoot-admin.web.app';
const adminApp = initializeAdmin({credential: cert(account), projectId});
const adminAuth = getAdminAuth(adminApp);
const adminDb = getAdminFirestore(adminApp);
const clientApp = initializeApp({projectId, apiKey: config.FIREBASE_WEB_API_KEY, appId: config.FIREBASE_WEB_APP_ID});
const clientAuth = getAuth(clientApp);
const clientDb = getFirestore(clientApp);
const uid = `release-smoke-${randomUUID()}`;
const adultUid = `${uid}-adult`;
const minorUid = `${uid}-minor`;
const videoId = `${uid}-video`;
const conversationId = `${uid}-conversation`;
const supportConversationId = `${uid}-support-conversation`;
let created = false;
let supportConversationCreated = false;
try {
  await adminAuth.createUser({uid});
  created = true;
  await adminDb.collection('users').doc(uid).set({uid, nom: 'Release smoke test', role: 'recruteur',
    authDisabled: false, estActif: true, emailVerified: true, isMinorProfile: false,
    profileVerified: true, profileVerificationStatus: 'verified', profilePublic: false});
  await signInWithCustomToken(clientAuth, await adminAuth.createCustomToken(uid));
  for (const [playerUid, birthDate, minor] of [[adultUid, '2005-01-01', false], [minorUid, '2010-01-01', true]]) {
    const batch = adminDb.batch();
    const ref = adminDb.collection('users').doc(playerUid);
    batch.set(ref, {uid: playerUid, nom: 'Temporary release fixture', role: 'joueur',
      authDisabled: false, estActif: true, emailVerified: true, profilePublic: true,
      ...(minor ? {} : {profileSubmissionRequired: true, profileSubmittedAt: new Date()}),
      allowMessages: !minor, minorProfileApproved: minor, positionCodes: ['ST'],
      nationalities: ['ML'], openToOpportunities: true});
    batch.set(ref.collection('private').doc('contact'), {birthDate: new Date(birthDate)});
    await batch.commit();
  }
  const adultRef = adminDb.collection('users').doc(adultUid);
  let queued = false;
  for (let attempt = 0; attempt < 30; attempt++) {
    if ((await adultRef.get()).get('profileVerificationStatus') === 'pending') {
      queued = true;
      break;
    }
    await new Promise(resolve => setTimeout(resolve, 2000));
  }
  assert.ok(queued, 'Submitted profile did not enter the admin queue');
  // A profile awaiting review is withheld, not absent: public_profiles/{uid}
  // still exists, as a minimal tombstone carrying only the reason (see
  // withheldProjection() in functions/src/public_profile_projection.ts).
  const pendingProjection = await adminDb.collection('public_profiles').doc(adultUid).get();
  assert.equal(pendingProjection.exists, true);
  assert.equal(pendingProjection.get('profileState'), 'withheld');
  assert.equal(pendingProjection.get('profileWithholdReason'), 'pending_review');
  await adultRef.update({profileVerified: true, profileVerificationStatus: 'verified'});
  await adminDb.collection('videos').doc(videoId).set({uid: adultUid, status: 'ready',
    approvedAt: new Date(), updatedAt: new Date()});
  // Exercise the deployed triggers, without writing their derived fields.
  let ready = false;
  for (let attempt = 0; attempt < 30; attempt++) {
    const [adult, minor, video] = await Promise.all([
      adminDb.collection('public_profiles').doc(adultUid).get(),
      adminDb.collection('public_profiles').doc(minorUid).get(),
      adminDb.collection('videos').doc(videoId).get(),
    ]);
    if (adult.data()?.isSearchable === true && adult.data()?.isMinorProfile === false &&
        minor.data()?.isSearchable === true && minor.data()?.isMinorProfile === true &&
        video.data()?.publicFeedVisible === true) { ready = true; break; }
    await new Promise((resolve) => setTimeout(resolve, 2000));
  }
  assert.ok(ready, 'Deployed profile/search/video triggers did not converge');
  const conversation = {
    utilisateurIds: [uid, adultUid], readableBy: [uid, adultUid], lastMessageDate: new Date(),
  };
  const conversationRef = doc(clientDb, 'conversations', conversationId);
  const messaging = await adminDb.doc('config/messaging').get();
  if (messaging.get('mediatedOnly') === true) {
    await assert.rejects(setDoc(conversationRef, conversation), (error) => error.code === 'permission-denied');
    console.log('mediated direct conversation: denied as expected');
    // Existing threads stay visible when mediation is enabled. Seed only
    // this disposable thread to exercise the inbox query below.
    await adminDb.collection('conversations').doc(conversationId).set(conversation);
  } else {
    await setDoc(conversationRef, conversation);
  }
  if (messaging.get('mediatedOnly') === true) {
    // The one failure this script would otherwise miss entirely: mediated
    // mode active with no support account that can actually receive and
    // answer a message. supportUids empty closed messaging for everyone on
    // adfoot-staging on 2026-11-28 -- caught only by a device test, after
    // the rules and the account's own provisioning had both already
    // deployed clean. Checking "the rule says X" is not the same question
    // as checking "a real message gets through", which is what the two
    // writes below exercise end to end, in both directions.
    const supportUids = messaging.get('supportUids');
    assert.ok(Array.isArray(supportUids) && supportUids.length > 0,
      'mediatedOnly is active but config/messaging.supportUids is empty: every conversation would be refused');
    const supportUid = supportUids[0];
    const supportAuthRecord = await adminAuth.getUser(supportUid);
    assert.equal(supportAuthRecord.disabled, false, `support account ${supportUid} is Auth-disabled`);
    const supportUserDoc = await adminDb.collection('users').doc(supportUid).get();
    assert.ok(supportUserDoc.exists, `support account ${supportUid} has no users/ document`);
    assert.notEqual(supportUserDoc.get('authDisabled'), true, `support account ${supportUid} has authDisabled:true`);
    assert.notEqual(supportUserDoc.get('estActif'), false, `support account ${supportUid} has estActif:false`);

    const supportPair = [uid, supportUid].sort();
    await setDoc(doc(clientDb, 'conversations', supportConversationId), {
      utilisateurIds: supportPair, readableBy: supportPair, lastMessageDate: new Date(),
    });
    supportConversationCreated = true;
    await setDoc(doc(collection(clientDb, 'conversations', supportConversationId, 'messages')), {
      expediteurId: uid, destinataireId: supportUid, contenu: 'Smoke test: release candidate',
      dateEnvoi: serverTimestamp(), estLu: false,
    });
    console.log(`support inbound: OK (${uid} -> ${supportUid})`);

    await signOut(clientAuth);
    await signInWithCustomToken(clientAuth, await adminAuth.createCustomToken(supportUid));
    await setDoc(doc(collection(clientDb, 'conversations', supportConversationId, 'messages')), {
      expediteurId: supportUid, destinataireId: uid, contenu: 'Smoke test: support reply',
      dateEnvoi: serverTimestamp(), estLu: false,
    });
    console.log(`support outbound: OK (${supportUid} -> ${uid})`);
    await signOut(clientAuth);
    await signInWithCustomToken(clientAuth, await adminAuth.createCustomToken(uid));
  }
  const checks = [
    ['directory', query(collection(clientDb, 'public_profiles'), where('isMinorProfile', '==', false), limit(5))],
    ['talents', query(collection(clientDb, 'public_profiles'), where('isSearchable', '==', true), where('isMinorProfile', 'in', [false, true]), limit(5))],
    ['talent-filters', query(collection(clientDb, 'public_profiles'), where('isSearchable', '==', true), where('isMinorProfile', 'in', [false, true]), where('positionCodes', 'array-contains-any', ['ST']), where('openToOpportunities', '==', true), where('birthYear', '>=', 2000), orderBy('birthYear'), limit(5))],
    ['video-feed', query(collection(clientDb, 'videos'), where('status', '==', 'ready'), where('publicFeedVisible', '==', true), orderBy('approvedAt', 'desc'), limit(5))],
    ['recent-videos', query(collection(clientDb, 'videos'), where('status', '==', 'ready'), where('publicFeedVisible', '==', true), orderBy('updatedAt', 'desc'), limit(5))],
    ['author-videos', query(collection(clientDb, 'videos'), where('status', '==', 'ready'), where('publicFeedVisible', '==', true), where('uid', 'in', [adultUid, minorUid]), limit(5))],
    ['profile-videos', query(collection(clientDb, 'videos'), where('uid', '==', adultUid), where('status', '==', 'ready'), orderBy('updatedAt', 'desc'), limit(5))],
    ['inbox', query(collection(clientDb, 'conversations'), where('readableBy', 'array-contains', uid), orderBy('lastMessageDate', 'desc'), limit(5))],
  ];
  for (const [name, request] of checks) {
    const result = await getDocsFromServer(request);
    if (name === 'talents' || name === 'talent-filters') {
      assert.ok(result.docs.some((doc) => doc.id === adultUid), `${name}: adult fixture missing`);
      assert.ok(result.docs.some((doc) => doc.id === minorUid), `${name}: approved minor fixture missing`);
    }
    if (['video-feed', 'recent-videos', 'author-videos', 'profile-videos'].includes(name)) assert.ok(result.docs.some((doc) => doc.id === videoId));
    if (name === 'inbox') assert.ok(result.docs.some((doc) => doc.id === conversationId));
    console.log(`${name}: OK (${result.size} results)`);
  }
  await adminDb.collection('users').doc(uid).update({role: 'fan', profileVerified: false, profileVerificationStatus: 'unverified'});
  await assert.rejects(getDocsFromServer(checks[1][1]), (error) => error.code === 'permission-denied');
  console.log('minor-search-by-unverified-account: denied as expected');
  await assert.rejects(setDoc(doc(clientDb, 'public_profiles', uid), {isMinorProfile: false}),
    (error) => error.code === 'permission-denied');
  console.log('public-profile-client-write: denied as expected');
  for (const [url, status] of [
    [`${publicOrigin}/`, 200],
    [`${publicOrigin}/account/reset`, 200],
    [`${publicOrigin}/legal/privacy-policy.html`, 200],
    // The terms page is the one the app's settings tile and the activation
    // email link to. It 404'd in production until 2026-10-14 because nothing
    // asked for it here.
    [`${publicOrigin}/legal/terms.html`, 200],
    [`${publicOrigin}/legal/terms.en.html`, 200],
    [`${publicOrigin}/legal/privacy-policy.en.html`, 200],
    // Kept as a standing refusal: no draft is ever served, whatever lands in
    // site_pub/legal/ later.
    [`${publicOrigin}/legal/terms.draft.html`, 404],
    [`${adminOrigin}/`, 200],
    [`${publicOrigin}/cv/view/invalid`, 404],
  ]) {
    const response = await fetch(url, {signal: AbortSignal.timeout(20000)});
    assert.equal(response.status, status, url);
    console.log(`${url}: ${response.status}`);
  }
} finally {
  await signOut(clientAuth).catch(() => {});
  if (supportConversationCreated) {
    // Messages live in a subcollection; a plain delete() on the parent
    // leaves them behind.
    await adminDb.recursiveDelete(adminDb.collection('conversations').doc(supportConversationId));
  }
  if (created) {
    await adminDb.collection('conversations').doc(conversationId).delete();
    await adminDb.collection('videos').doc(videoId).delete();
    for (const playerUid of [adultUid, minorUid]) {
      await adminDb.collection('users').doc(playerUid).collection('private').doc('contact').delete();
      await adminDb.collection('users').doc(playerUid).delete();
      await adminDb.collection('public_profiles').doc(playerUid).delete();
    }
    // Only documents owned by this script's random, newly created UID.
    await adminDb.collection('users').doc(uid).delete();
    await adminDb.collection('public_profiles').doc(uid).delete();
    await adminAuth.deleteUser(uid);
    console.log(`Disposable ${environment} account removed`);
  }
  await terminate(clientDb);
  await deleteApp(clientApp);
  await adminDb.terminate();
  await deleteAdmin(adminApp);
}
