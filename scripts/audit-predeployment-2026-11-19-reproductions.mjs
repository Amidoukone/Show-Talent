// Audit-only reproductions. Never connects to a real Firebase project.
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {createRequire} from 'node:module';
import {mock} from 'node:test';
import {initializeTestEnvironment} from '@firebase/rules-unit-testing';
import {collection, getDocs, query, where, or, and, orderBy, limit} from 'firebase/firestore';
import {ref, uploadBytes, getBytes} from 'firebase/storage';

assert.ok(process.env.FIRESTORE_EMULATOR_HOST?.startsWith('127.0.0.1:'), 'Local emulator required');
assert.equal(process.env.GCLOUD_PROJECT, 'demo-adfoot');
assert.ok(process.env.FIREBASE_STORAGE_EMULATOR_HOST, 'Storage emulator required');
const require = createRequire(import.meta.url);
const {db, auth, storage} = require('../functions/lib/firebase.js');
assert.equal(db.projectId, 'demo-adfoot');
const links = require('../functions/lib/club_links.js');
const uploads = require('../functions/lib/upload_session.js');
const content = require('../functions/lib/admin_content_actions.js');
const accounts = require('../functions/lib/admin_account_actions.js');
const originalPurgeMinorMedia = accounts.purgeMinorPublicMedia;
const email = require('../functions/lib/email_delivery.js');
const projection = require('../functions/lib/public_profile_projection.js');
const moderation = require('../functions/lib/opportunity_moderation.js');
const {redactOpportunity} = require('../functions/lib/opportunity_redaction.js');
const proofs = require('../functions/lib/contract_proof_actions.js');
const cleanup = require('../functions/lib/cleanup.js');
const env = await initializeTestEnvironment({
  projectId: 'demo-adfoot',
  firestore: {host: '127.0.0.1', port: 8080, rules: readFileSync('firestore.rules', 'utf8')},
  storage: {host: '127.0.0.1', port: 9199, rules: readFileSync('storage.rules', 'utf8')},
});
const results = [];
async function check(id, description, fn) {
  try { await fn(); results.push({id, description, reproduced: true}); }
  catch (e) { results.push({id, description, reproduced: false, error: String(e.stack ?? e)}); }
}
const request = (uid, data, admin = false) => ({auth: {uid, token: {email_verified: true, ...(admin ? {admin: true} : {})}}, data});
const base = (uid, role = 'joueur', extra = {}) => ({uid, nom: uid, role, authDisabled: false, estActif: true, emailVerified: true, isMinorProfile: false, profilePublic: true, profileSubmittedAt: new Date(), ...extra});
const users = db.collection('users');
const videos = db.collection('videos');
const clubLinks = db.collection('player_club_links');
const future = new Date(Date.now() + 86400000);
const seedClub = (uid) => users.doc(uid).set(base(uid, 'club', {clubEnrollment: {validUntil: future, agreementRef: 'AUDIT'}}));
const authUsers = new Map();
const stubs = [
  mock.method(auth, 'getUserByEmail', async (address) => {
    if (authUsers.has(address)) return authUsers.get(address);
    throw Object.assign(new Error('Unknown test user'), {code: 'auth/user-not-found'});
  }),
  mock.method(auth, 'createUser', async (data) => {
    const record = {...data, uid: 'audit-created-' + authUsers.size, emailVerified: false, customClaims: null};
    authUsers.set(data.email, record); return record;
  }),
  mock.method(auth, 'updateUser', async (uid, patch) => {
    const record = [...authUsers.values()].find((user) => user.uid === uid);
    assert.ok(record); Object.assign(record, patch); return record;
  }),
  mock.method(auth, 'generatePasswordResetLink', async () => 'https://example.invalid/reset?mode=resetPassword&oobCode=AUDIT_SECRET'),
  mock.method(email, 'sendAccountInviteEmail', async () => ({sent: false, reason: 'audit_no_delivery'})),
  mock.method(accounts, 'purgeMinorPublicMedia', async () => {}),
];

try {
  await env.clearFirestore();
  await seedClub('audit-club');

  await check('R01', 'Enrollment returns the password reset capability to the club', async () => {
    const response = await links.enrollClubPlayer.run(request('audit-club', {email: 'adult@example.invalid', nom: 'Audit Adult', birthDate: '2000-01-01'}));
    assert.match(response.data.passwordSetupLink, /AUDIT_SECRET/);
    assert.equal(response.data.inviteEmailSent, false);
    assert.match(response.message, /invitation est partie/);
  });

  await check('R02', 'Club can record parental and media approval without an admin claim', async () => {
    const response = await links.enrollClubPlayer.run(request('audit-club', {
      email: 'minor@example.invalid', nom: 'Audit Minor', birthDate: '2011-01-01',
      guardianConsent: {guardianName: 'Audit Parent', relationship: 'parent', method: 'oral_confirmation', evidenceReference: '', confirmed: true, mediaAllowed: true},
    }));
    const user = (await users.doc(response.data.uid).get()).data();
    assert.equal(user.isMinorProfile, true);
    assert.equal(user.minorProfileApproved, true);
    assert.equal(user.minorMediaConsentApproved, true);
    const consent = (await users.doc(response.data.uid).collection('private').doc('guardianConsent').get()).data();
    assert.equal(consent.recordedByAdminUid, 'audit-club');
  });

  await check('R03', 'Thumbnail and finalize reject an enrolled club before looking up its session', async () => {
    for (const fn of [uploads.requestThumbnailUploadUrl, uploads.finalizeUpload]) {
      await assert.rejects(fn.run(request('audit-club', {sessionId: 'audit-session'})), (e) => e.code === 'permission-denied' && /comptes joueur/.test(e.message));
    }
  });

  await check('R04', 'Ending an unconfirmed proposal deletes an unrelated current affiliation', async () => {
    await users.doc('audit-player-end').set(base('audit-player-end', 'joueur', {currentClubName: 'Actual club', clubAffiliation: {linkId: 'other-link', clubUid: 'actual-club'}}));
    await clubLinks.doc('audit-proposal').set({clubUid: 'audit-club', playerUid: 'audit-player-end', status: 'declared'});
    await links.endClubLink.run(request('audit-club', {linkId: 'audit-proposal'}));
    const player = (await users.doc('audit-player-end').get()).data();
    assert.equal(player.currentClubName, undefined);
    assert.equal(player.clubAffiliation, undefined);
  });

  await check('R05', 'Confirmation writes new sports facts while preserving an existing verified badge', async () => {
    await users.doc('audit-verified').set(base('audit-verified', 'joueur', {profileVerified: true, profileVerificationStatus: 'verified', positionCodes: ['GK']}));
    await clubLinks.doc('audit-facts').set({clubUid: 'audit-club', clubName: 'Audit Club', playerUid: 'audit-verified', status: 'declared', declaredFacts: {positionCodes: ['ST']}});
    await links.confirmClubLink.run(request('audit-verified', {linkId: 'audit-facts'}));
    const player = (await users.doc('audit-verified').get()).data();
    assert.deepEqual(player.positionCodes, ['ST']);
    assert.equal(player.profileVerified, true);
    assert.equal(player.profileVerificationStatus, 'verified');
  });

  await check('R06', 'A contested declaration from a revoked club can still become a confirmed affiliation', async () => {
    await users.doc('audit-revoked-club').set(base('audit-revoked-club', 'club'));
    await users.doc('audit-revoked-player').set(base('audit-revoked-player'));
    await clubLinks.doc('audit-revoked').set({clubUid: 'audit-revoked-club', clubName: 'Revoked Club', playerUid: 'audit-revoked-player', status: 'contested', declaredFacts: {}});
    await links.confirmClubLink.run(request('audit-revoked-player', {linkId: 'audit-revoked'}));
    const player = (await users.doc('audit-revoked-player').get()).data();
    assert.equal((await clubLinks.doc('audit-revoked').get()).get('status'), 'confirmed');
    assert.equal(player.clubAffiliation.status, 'confirmed');
    assert.equal(player.clubAffiliation.provenanceRevoked, undefined);
  });

  await check('R07', 'Syncing a club promotes its minor-subject video to the anonymous public feed', async () => {
    await users.doc('audit-minor-subject').set(base('audit-minor-subject', 'joueur', {isMinorProfile: true}));
    await videos.doc('audit-minor-video').set({uid: 'audit-club', uploadedByClubUid: 'audit-club', playerUid: 'audit-minor-subject', publicFeedVisible: false, status: 'ready', videoUrl: 'https://example.invalid/private-media'});
    await projection.syncPublicProfile('audit-club');
    assert.equal((await videos.doc('audit-minor-video').get()).get('publicFeedVisible'), true);
    const snapshot = await getDocs(query(collection(env.unauthenticatedContext().firestore(), 'videos'), where('status', '==', 'ready'), where('publicFeedVisible', '==', true)));
    assert.ok(snapshot.docs.some((doc) => doc.id === 'audit-minor-video'));
  });

  await check('R08', 'Moderation shares a ten-video cap across the entire club instead of its players', async () => {
    await seedClub('audit-quota-club');
    for (let i = 0; i < 10; i++) await videos.doc('audit-quota-' + i).set({uid: 'audit-quota-club', playerUid: 'other-' + i, status: 'ready', moderationStatus: 'approved', isPublic: true, visibility: 'public'});
    await videos.doc('audit-quota-candidate').set({uid: 'audit-quota-club', playerUid: 'audit-new-player', status: 'under_review', optimized: true, playerConsentRequired: true, playerConsentAt: new Date()});
    await assert.rejects(content.adminSetVideoStatus.run(request('audit-admin', {videoId: 'audit-quota-candidate', status: 'approved'}, true)), (e) => e.code === 'resource-exhausted');
  });

  await check('R09', 'Owner can overwrite the actual bytes of an approved contractual proof', async () => {
    const uid = 'audit-proof-player';
    const objectPath = 'identityDocuments/' + uid + '/contractProofs/contract_123.pdf';
    await users.doc(uid).set(base(uid, 'joueur', {contractStatusProof: {status: 'approved', fileUrl: 'gs://demo-adfoot.appspot.com/' + objectPath}}));
    const object = ref(env.authenticatedContext(uid).storage(), objectPath);
    await uploadBytes(object, new Uint8Array([1, 2, 3]), {contentType: 'application/pdf'});
    await uploadBytes(object, new Uint8Array([9, 8, 7]), {contentType: 'application/pdf'});
    assert.deepEqual(Array.from(new Uint8Array(await getBytes(object))), [9, 8, 7]);
    assert.equal((await users.doc(uid).get()).get('contractStatusProof.status'), 'approved');
  });

  await check('R10', 'A stale opportunity event overwrites a newer legitimate description', async () => {
    const reference = db.collection('offres').doc('audit-redaction');
    await reference.set({titre: 'Audit', description: 'Current corrected description', recruteur: {uid: 'audit-club'}});
    await moderation.redactOfferContactDetails.run({data: {after: {exists: true, ref: reference, data: () => ({titre: 'Audit', description: 'Old description 76123456', recruteur: {uid: 'audit-club'}})}}});
    assert.equal((await reference.get()).get('description'), 'Old description');
  });

  await check('R11', 'Allowed embedded names and nested profile fields bypass contact redaction', async () => {
    const result = redactOpportunity({titre: 'Valid', description: 'Valid', recruteur: {uid: 'audit-club', nom: 'Contact 76123456', nomClub: 'club@example.invalid'}}, 'offer');
    assert.deepEqual(result.flaggedFields, []);
    const resultProfile = projection.buildPublicProfileProjection('audit-profile', base('audit-profile', 'joueur', {clubAffiliation: {clubName: 'Contact 76123456'}, currentSeason: {clubName: 'mail@example.invalid'}}));
    assert.equal(resultProfile.clubAffiliation.clubName, 'Contact 76123456');
    assert.equal(resultProfile.currentSeason.clubName, 'mail@example.invalid');
  });

  await check('R12', 'Refusing an already approved club video leaves it published', async () => {
    await videos.doc('audit-revoke-consent').set({uid: 'audit-club', playerUid: 'audit-consent-player', playerConsentRequired: true, playerConsentAt: new Date(), playerConsentDecision: 'accepted', status: 'ready', moderationStatus: 'approved', isPublic: true, publicFeedVisible: true});
    await links.respondToClubVideo.run(request('audit-consent-player', {videoId: 'audit-revoke-consent', accepted: false}));
    const video = (await videos.doc('audit-revoke-consent').get()).data();
    assert.equal(video.playerConsentAt, null);
    assert.equal(video.playerConsentDecision, 'refused');
    assert.equal(video.status, 'ready');
    assert.equal(video.isPublic, true);
  });

  await check('R13', 'An admin verdict approves the current proof even when the portal examined an older proof', async () => {
    const uid = 'audit-review-race';
    await users.doc(uid).set(base(uid, 'joueur', {contractStatus: 'free', contractStatusProof: {status: 'pending', fileUrl: 'gs://demo-adfoot.appspot.com/identityDocuments/' + uid + '/contractProofs/contract_222.pdf', submittedAt: new Date()}}));
    // The portal sends only the user ID and verdict: no expected proof identity.
    await proofs.reviewContractStatusProof.run(request('audit-admin', {uid, status: 'approved', contractStatus: 'free'}, true));
    const proof = (await users.doc(uid).get()).get('contractStatusProof');
    assert.equal(proof.status, 'approved');
    assert.match(proof.fileUrl, /contract_222/);
  });

  await check('R14', 'A backfill marks itself complete even when every individual projection failed', async () => {
    const stub = mock.method(projection, 'syncPublicProfile', async () => { throw new Error('AUDIT simulated transient outage'); });
    try {
      await cleanup.backfillContractStatusVisibility.run({});
      assert.equal((await db.collection('migration_state').doc('public_profiles_contract_status_v1').get()).get('completed'), true);
      assert.ok(stub.mock.callCount() > 0);
    } finally { stub.mock.restore(); }
  });

  await check('R15', 'A confirmation running concurrently with closure resurrects an ended affiliation', async () => {
    const playerUid = 'audit-race-player';
    await users.doc(playerUid).set(base(playerUid));
    await clubLinks.doc('audit-race-link').set({clubUid: 'audit-club', clubName: 'Audit Club', playerUid, status: 'declared', declaredFacts: {}});
    const prototype = Object.getPrototypeOf(users.doc(playerUid));
    const originalGet = prototype.get;
    let interleaved = false;
    const stub = mock.method(prototype, 'get', async function (...args) {
      if (this.path === 'users/' + playerUid && !interleaved) {
        interleaved = true;
        await links.endClubLink.run(request('audit-club', {linkId: 'audit-race-link'}));
        assert.equal((await clubLinks.doc('audit-race-link').get()).get('status'), 'ended');
      }
      return originalGet.apply(this, args);
    });
    try {
      await links.confirmClubLink.run(request(playerUid, {linkId: 'audit-race-link'}));
      const link = (await clubLinks.doc('audit-race-link').get()).data();
      assert.equal(interleaved, true);
      assert.equal(link.status, 'confirmed');
      assert.ok(link.endedAt);
      assert.ok(link.confirmedAt);
    } finally { stub.mock.restore(); }
  });

  await check('R16', 'Storage allows anonymous reading of a minor video by applying the club protection state', async () => {
    await users.doc('audit-storage-minor').set(base('audit-storage-minor', 'joueur', {isMinorProfile: true, minorProfileApproved: false, minorMediaConsentApproved: false}));
    await videos.doc('audit-storage-minor-video').set({uid: 'audit-club', playerUid: 'audit-storage-minor', status: 'under_review', publicFeedVisible: false, playerConsentRequired: true, playerConsentAt: null});
    const objectPath = 'mp4/audit-storage-minor-video/clip.mp4';
    await env.withSecurityRulesDisabled(async (ctx) => uploadBytes(ref(ctx.storage(), objectPath), new Uint8Array([4, 5, 6]), {contentType: 'video/mp4'}));
    const received = await getBytes(ref(env.unauthenticatedContext().storage(), objectPath));
    assert.deepEqual(Array.from(new Uint8Array(received)), [4, 5, 6]);
  });

  await check('R17', 'Purging a minor media omits the video and bytes uploaded by the club for that minor', async () => {
    await originalPurgeMinorMedia('audit-storage-minor', {});
    assert.equal((await videos.doc('audit-storage-minor-video').get()).exists, true);
    const received = await getBytes(ref(env.unauthenticatedContext().storage(), 'mp4/audit-storage-minor-video/clip.mp4'));
    assert.deepEqual(Array.from(new Uint8Array(received)), [4, 5, 6]);
  });

  await check('R18', 'The new OR profile query is denied even for the player own video list', async () => {
    const uid = 'audit-query-player';
    await users.doc(uid).set(base(uid));
    await videos.doc('audit-query-self').set({uid, status: 'ready', publicFeedVisible: true, updatedAt: new Date()});
    const client = env.authenticatedContext(uid).firestore();
    const previousQuery = await getDocs(query(collection(client, 'videos'), where('uid', '==', uid), orderBy('updatedAt', 'desc'), limit(20)));
    assert.equal(previousQuery.size, 1);
    await assert.rejects(getDocs(query(collection(client, 'videos'), or(where('uid', '==', uid), where('playerUid', '==', uid)), orderBy('updatedAt', 'desc'), limit(20))), (e) => e.code === 'permission-denied');
    await users.doc('audit-query-viewer').set(base('audit-query-viewer', 'fan'));
    const visitor = env.authenticatedContext('audit-query-viewer').firestore();
    const previousVisitorQuery = await getDocs(query(collection(visitor, 'videos'), where('uid', '==', uid), where('status', '==', 'ready'), orderBy('updatedAt', 'desc'), limit(20)));
    assert.equal(previousVisitorQuery.size, 1);
    await assert.rejects(getDocs(query(collection(visitor, 'videos'), and(or(where('uid', '==', uid), where('playerUid', '==', uid)), where('status', '==', 'ready')), orderBy('updatedAt', 'desc'), limit(20))), (e) => e.code === 'permission-denied');
  });
} finally {
  for (const stub of stubs) stub.mock.restore();
  await env.cleanup();
  await db.terminate();
}
console.log(JSON.stringify({scope: 'demo-adfoot emulators only; Auth, email and minor-media purge mocked', results}, null, 2));
if (results.some((result) => !result.reproduced)) process.exitCode = 1;
