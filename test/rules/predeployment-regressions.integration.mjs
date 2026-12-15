// Behavioural regression tests. Requires demo-adfoot emulators only.
import assert from 'node:assert/strict';
import {readFileSync, mkdtempSync, unlinkSync, rmdirSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {execFileSync} from 'node:child_process';
import {createRequire} from 'node:module';
import {mock} from 'node:test';
import {initializeTestEnvironment} from '@firebase/rules-unit-testing';
import {collection, doc, setDoc, getDocs, query, where, or, and, orderBy, limit, writeBatch, serverTimestamp} from 'firebase/firestore';
import {ref, uploadBytes, getBytes} from 'firebase/storage';

assert.ok(process.env.FIRESTORE_EMULATOR_HOST?.startsWith('127.0.0.1:'), 'Local emulator required');
assert.equal(process.env.GCLOUD_PROJECT, 'demo-adfoot');
assert.ok(process.env.FIREBASE_STORAGE_EMULATOR_HOST, 'Storage emulator required');
const require = createRequire(import.meta.url);
const {db, auth, storage} = require('../../functions/lib/firebase.js');
assert.equal(db.projectId, 'demo-adfoot');
const links = require('../../functions/lib/club_links.js');
const uploads = require('../../functions/lib/upload_session.js');
const content = require('../../functions/lib/admin_content_actions.js');
const accounts = require('../../functions/lib/admin_account_actions.js');
const managed = require('../../functions/lib/managed_accounts.js');
const managedPlayers = require('../../functions/lib/managed_players.js');
const originalPurgeMinorMedia = accounts.purgeMinorPublicMedia;
const email = require('../../functions/lib/email_delivery.js');
const projection = require('../../functions/lib/public_profile_projection.js');
const moderation = require('../../functions/lib/opportunity_moderation.js');
const {redactOpportunity} = require('../../functions/lib/opportunity_redaction.js');
const proofs = require('../../functions/lib/contract_proof_actions.js');
const actions = require('../../functions/lib/actions.js');
const follows = require('../../functions/lib/follow_actions.js');
const deletion = require('../../functions/lib/account_deletion_actions.js');
const contactIntakes = require('../../functions/lib/admin_contact_intake_actions.js');
const cleanup = require('../../functions/lib/cleanup.js');
const {videoSharePage} = require('../../functions/lib/video_share_page.js');
const env = await initializeTestEnvironment({
  projectId: 'demo-adfoot',
  firestore: {host: '127.0.0.1', port: 8080, rules: readFileSync('firestore.rules', 'utf8')},
  storage: {host: '127.0.0.1', port: 9199, rules: readFileSync('storage.rules', 'utf8')},
});
const results = [];
const expectations = {
  R01: 'Club responses contain no activation capability and report delivery failures',
  R02: 'Only administration can approve parental and media consent',
  R03: 'A club can finish its session while authorised; revocation blocks further work',
  R04: 'Closing an unconfirmed proposal preserves the actual affiliation',
  R05: 'Changed sports facts invalidate an existing verification badge',
  R06: 'A revoked club cannot receive a new confirmation',
  R07: 'Club profile sync preserves the protection of minor-subject videos',
  R08: 'Moderation counts public videos per subject, not per club',
  R09: 'Submitted contractual proof bytes are immutable',
  R10: 'An old event cannot overwrite the current opportunity text',
  R11: 'Published nested text and embedded names have contact details removed',
  R12: 'A refusal withdraws an already published club video',
  R13: 'A verdict requires the identity of the examined proof',
  R14: 'Failed migration pages remain eligible for retry',
  R15: 'Concurrent confirmation and closure cannot resurrect an ended link',
  R16: 'Minor video bytes are inaccessible anonymously',
  R17: 'Minor-media purge removes club-uploaded documents and bytes',
  R18: 'Own and public profile queries succeed alongside installed-client queries',
};
async function check(id, description, fn) {
  description = expectations[id] ?? description;
  try { await fn(); results.push({id, description, passed: true}); }
  catch (e) { results.push({id, description, passed: false, error: String(e.stack ?? e)}); }
}
async function duringFirstTransaction(action, fn) {
  const original = db.runTransaction;
  let intercepted = false;
  const stub = mock.method(db, 'runTransaction', async function (callback, ...options) {
    if (!intercepted) { intercepted = true; await action(); }
    return original.call(this, callback, ...options);
  });
  try { return await fn(); } finally { stub.mock.restore(); }
}
async function withSyntheticOptimization(uid, run) {
  const folder = mkdtempSync(join(tmpdir(),'adfoot-audit-concurrency-'));
  const fixture = join(folder,'source.mp4');
  try {
    const ffmpeg = require('../../functions/node_modules/@ffmpeg-installer/ffmpeg');
    execFileSync(ffmpeg.path,['-y','-f','lavfi','-i','color=c=blue:s=160x90:d=1',
      '-c:v','libx264','-pix_fmt','yuv420p','-movflags','+faststart',fixture],{stdio:'pipe',timeout:30000});
    const path = `videos/${uid}.mp4`;
    const bytes = readFileSync(fixture);
    await videos.doc(uid).set({uid:'audit-upload-player',createdAt:new Date(),status:'processing',optimized:false});
    await env.withSecurityRulesDisabled(async ctx=>uploadBytes(ref(ctx.storage('gs://'+storage.bucket().name),path),bytes,{contentType:'video/mp4'}));
    const [metadata] = await storage.bucket().file(path).getMetadata();
    const event = {data:{bucket:storage.bucket().name,name:path,contentType:'video/mp4',size:String(bytes.length),generation:metadata.generation}};
    await run({event,path,videoRef:videos.doc(uid)});
  } finally {
    try { unlinkSync(fixture); } catch (error) { if (error.code!=='ENOENT') throw error; }
    rmdirSync(folder);
  }
}
const request = (uid, data, admin = false) => ({auth: {uid, token: {email_verified: true, ...(admin ? {admin: true} : {})}}, data});
const base = (uid, role = 'joueur', extra = {}) => ({uid, nom: uid, role, authDisabled: false, estActif: true, emailVerified: true, isMinorProfile: false, profilePublic: true, profileSubmittedAt: new Date(), ...extra});
const users = db.collection('users');
const videos = db.collection('videos');
const clubLinks = db.collection('player_club_links');
const future = new Date(Date.now() + 86400000);
const seedClub = (uid) => users.doc(uid).set(base(uid, 'club', {clubEnrollment: {validUntil: future, agreementRef: 'AUDIT'}}));
const authUsers = new Map();
let authCreatedSequence = 0;
const stubs = [
  mock.method(auth, 'getUserByEmail', async (address) => {
    if (authUsers.has(address)) return authUsers.get(address);
    throw Object.assign(new Error('Unknown test user'), {code: 'auth/user-not-found'});
  }),
  mock.method(auth, 'getUser', async uid => {
    const record = [...authUsers.values()].find(user => user.uid === uid);
    if (record) return record;
    throw Object.assign(new Error('Missing identity'), {code: 'auth/user-not-found'});
  }),
  mock.method(auth, 'createUser', async (data) => {
    const record = {
      emailVerified: false, ...data,
      uid: data.uid ?? 'audit-created-' + authCreatedSequence++,
      metadata: {creationTime: new Date().toUTCString()}, customClaims: null,
    };
    authUsers.set(data.email, record); return record;
  }),
  mock.method(auth, 'updateUser', async (uid, patch) => {
    const record = [...authUsers.values()].find((user) => user.uid === uid);
    assert.ok(record); Object.assign(record, patch); return record;
  }),
  mock.method(auth, 'deleteUser', async uid => {
    const entry = [...authUsers.entries()].find(([,user])=>user.uid===uid);
    if (!entry) throw Object.assign(new Error('Missing test identity'),{code:'auth/user-not-found'});
    authUsers.delete(entry[0]);
  }),
  mock.method(auth, 'generatePasswordResetLink', async () => 'https://example.invalid/reset?mode=resetPassword&oobCode=AUDIT_SECRET'),
  mock.method(email, 'sendAccountInviteEmail', async () => ({sent: false, reason: 'audit_no_delivery'})),
  mock.method(accounts, 'purgeMinorPublicMedia', async () => {}),
];

try {
  await env.clearFirestore();
  await users.doc('audit-admin').set(base('audit-admin', 'admin'));
  await seedClub('audit-club');

  await check('R01', 'Enrollment returns the password reset capability to the club', async () => {
    const response = await links.enrollClubPlayer.run(request('audit-club', {email: 'adult@example.invalid', nom: 'Audit Adult', birthDate: '2000-01-01'}));
    assert.equal(response.data.passwordSetupLink, undefined);
    assert.equal(response.data.emailVerificationLink, undefined);
    assert.equal(response.data.inviteEmailSent, false);
    assert.doesNotMatch(response.message, /invitation est partie/);
  });

  await check('R02', 'Club can record parental and media approval without an admin claim', async () => {
    await assert.rejects(links.enrollClubPlayer.run(request('audit-club', {
      email: 'minor@example.invalid', nom: 'Audit Minor', birthDate: '2011-01-01',
      guardianConsent: {guardianName: 'Audit Parent', relationship: 'parent', method: 'oral_confirmation', evidenceReference: '', confirmed: true, mediaAllowed: true},
    })), (e) => e.code === 'permission-denied');
    const response = await links.enrollClubPlayer.run(request('audit-club', {
      email: 'minor@example.invalid', nom: 'Audit Minor', birthDate: '2011-01-01',
    }));
    const user = (await users.doc(response.data.uid).get()).data();
    assert.equal(response.data.inviteEmailReason, "guardian_consent_pending");
    assert.equal(authUsers.get("minor@example.invalid").disabled, true);
    assert.equal(user.isMinorProfile, true);
    assert.equal(user.minorProfileApproved, false);
    assert.equal(user.minorMediaConsentApproved, false);
    const consent = (await users.doc(response.data.uid).collection('private').doc('guardianConsent').get()).data();
    assert.equal(consent.recordedByAdminUid, undefined);
    assert.equal(consent.status, 'pending');
  });

  await check('R03', 'Thumbnail and finalize reject an enrolled club before looking up its session', async () => {
    await users.doc('audit-upload-player').set(base('audit-upload-player'));
    await clubLinks.doc('audit-upload-link').set({clubUid: 'audit-club', playerUid: 'audit-upload-player', status: 'confirmed'});
    await videos.doc('audit-session').set({uid: 'audit-club', playerUid: 'audit-upload-player', status: 'uploading'});
    const filePrototype = Object.getPrototypeOf(storage.bucket().file('audit'));
    const stub = mock.method(filePrototype, 'createResumableUpload', async () => ['https://example.invalid/upload']);
    try {
      const thumbnail = await uploads.requestThumbnailUploadUrl.run(request('audit-club', {sessionId: 'audit-session', hash: 'a'.repeat(32), size: 30, contentType: 'image/jpeg'}));
      assert.equal(thumbnail.uploadUrl, 'https://example.invalid/upload');
      await videos.doc('audit-session').update({finalizedAt: new Date()});
      assert.equal((await uploads.finalizeUpload.run(request('audit-club', {sessionId: 'audit-session'}))).ok, true);
      await users.doc('audit-club').update({clubEnrollment: null});
      await assert.rejects(uploads.finalizeUpload.run(request('audit-club', {sessionId: 'audit-session'})), (e) => e.code === 'permission-denied');
    } finally { stub.mock.restore(); await seedClub('audit-club'); }
  });

  await check('R04', 'Ending an unconfirmed proposal deletes an unrelated current affiliation', async () => {
    await users.doc('audit-player-end').set(base('audit-player-end', 'joueur', {currentClubName: 'Actual club', clubAffiliation: {linkId: 'other-link', clubUid: 'actual-club'}}));
    await clubLinks.doc('audit-proposal').set({clubUid: 'audit-club', playerUid: 'audit-player-end', status: 'declared'});
    await links.endClubLink.run(request('audit-club', {linkId: 'audit-proposal'}));
    const player = (await users.doc('audit-player-end').get()).data();
    assert.equal(player.currentClubName, 'Actual club');
    assert.equal(player.clubAffiliation.linkId, 'other-link');
  });

  await check('R05', 'Confirmation writes new sports facts while preserving an existing verified badge', async () => {
    await users.doc('audit-verified').set(base('audit-verified', 'joueur', {profileVerified: true, profileVerificationStatus: 'verified', positionCodes: ['GK']}));
    await clubLinks.doc('audit-facts').set({clubUid: 'audit-club', clubName: 'Audit Club', declaredUnderAgreementRef: 'AUDIT', playerUid: 'audit-verified', status: 'declared', declaredFacts: {positionCodes: ['ST']}});
    await links.confirmClubLink.run(request('audit-verified', {linkId: 'audit-facts'}));
    const squadName = uid => links.confirmedSquadName.run(request(uid, {linkId: 'audit-facts'}));
    assert.deepEqual(await squadName('audit-club'), {nom: 'audit-verified'});
    assert.deepEqual(await squadName('audit-other-club'), {nom: null});
    await users.doc('audit-verified').update({isMinorProfile: true});
    assert.deepEqual(await squadName('audit-club'), {nom: null});
    await users.doc('audit-verified').update({isMinorProfile: false});
    const player = (await users.doc('audit-verified').get()).data();
    assert.deepEqual(player.positionCodes, ['ST']);
    assert.equal(player.profileVerified, false);
    assert.equal(player.profileVerificationStatus, 'pending');
  });

  await check('R06', 'A contested declaration from a revoked club can still become a confirmed affiliation', async () => {
    await users.doc('audit-revoked-club').set(base('audit-revoked-club', 'club'));
    await users.doc('audit-revoked-player').set(base('audit-revoked-player'));
    await clubLinks.doc('audit-revoked').set({clubUid: 'audit-revoked-club', clubName: 'Revoked Club', playerUid: 'audit-revoked-player', status: 'contested', declaredFacts: {}});
    await assert.rejects(links.confirmClubLink.run(request('audit-revoked-player', {linkId: 'audit-revoked'})), (e) => e.code === 'failed-precondition');
    const player = (await users.doc('audit-revoked-player').get()).data();
    assert.equal((await clubLinks.doc('audit-revoked').get()).get('status'), 'contested');
    assert.equal(player.clubAffiliation, undefined);
  });

  await check('R07', 'Syncing a club promotes its minor-subject video to the anonymous public feed', async () => {
    await users.doc('audit-minor-subject').set(base('audit-minor-subject', 'joueur', {isMinorProfile: true}));
    await videos.doc('audit-minor-video').set({uid: 'audit-club', uploadedByClubUid: 'audit-club', playerUid: 'audit-minor-subject', publicFeedVisible: false, status: 'ready', videoUrl: 'https://example.invalid/private-media'});
    await projection.syncPublicProfile('audit-club');
    assert.equal((await videos.doc('audit-minor-video').get()).get('publicFeedVisible'), false);
    const snapshot = await getDocs(query(collection(env.unauthenticatedContext().firestore(), 'videos'), where('status', '==', 'ready'), where('publicFeedVisible', '==', true)));
    assert.ok(!snapshot.docs.some((doc) => doc.id === 'audit-minor-video'));
  });

  await check('R08', 'Moderation shares a ten-video cap across the entire club instead of its players', async () => {
    await seedClub('audit-quota-club');
    for (let i = 0; i < 10; i++) await videos.doc('audit-quota-' + i).set({uid: 'audit-quota-club', playerUid: 'other-' + i, status: 'ready', moderationStatus: 'approved', isPublic: true, visibility: 'public'});
    await videos.doc('audit-quota-candidate').set({uid: 'audit-quota-club', playerUid: 'audit-new-player', status: 'under_review', optimized: true, playerConsentRequired: true, playerConsentAt: new Date()});
    await users.doc('audit-new-player').set(base('audit-new-player'));
    const response = await content.adminSetVideoStatus.run(request('audit-admin', {videoId: 'audit-quota-candidate', status: 'approved'}, true));
    assert.equal(response.success, true);
  });

  await check('R09', 'Owner can overwrite the actual bytes of an approved contractual proof', async () => {
    const uid = 'audit-proof-player';
    const objectPath = 'identityDocuments/' + uid + '/contractProofs/contract_123.pdf';
    await users.doc(uid).set(base(uid, 'joueur', {contractStatusProof: {status: 'approved', fileUrl: 'gs://demo-adfoot.appspot.com/' + objectPath}}));
    const object = ref(env.authenticatedContext(uid).storage('gs://' + storage.bucket().name), objectPath);
    await uploadBytes(object, new Uint8Array([1, 2, 3]), {contentType: 'application/pdf'});
    await assert.rejects(uploadBytes(object, new Uint8Array([9, 8, 7]), {contentType: 'application/pdf'}));
    assert.deepEqual(Array.from(new Uint8Array(await getBytes(object))), [1, 2, 3]);
    assert.equal((await users.doc(uid).get()).get('contractStatusProof.status'), 'approved');
  });

  await check('R10', 'A stale opportunity event overwrites a newer legitimate description', async () => {
    const reference = db.collection('offres').doc('audit-redaction');
    await reference.set({titre: 'Audit', description: 'Current corrected description', recruteur: {uid: 'audit-club'}});
    await moderation.redactOfferContactDetails.run({data: {after: {exists: true, ref: reference, data: () => ({titre: 'Audit', description: 'Old description 76123456', recruteur: {uid: 'audit-club'}})}}});
    assert.equal((await reference.get()).get('description'), 'Current corrected description');
  });

  await check('R11', 'Allowed embedded names and nested profile fields bypass contact redaction', async () => {
    const result = redactOpportunity({titre: 'Valid', description: 'Valid', recruteur: {uid: 'audit-club', nom: 'Contact 76123456', nomClub: 'club@example.invalid'}}, 'offer');
    assert.deepEqual(result.flaggedFields, ['recruteur.nom', 'recruteur.nomClub']);
    const resultProfile = projection.buildPublicProfileProjection('audit-profile', base('audit-profile', 'joueur', {clubAffiliation: {clubName: 'Contact 76123456'}, currentSeason: {clubName: 'mail@example.invalid'}}));
    assert.equal(resultProfile.clubAffiliation.clubName, 'Contact');
    assert.equal(resultProfile.currentSeason.clubName, '');
  });

  await check('R12', 'Refusing an already approved club video leaves it published', async () => {
    await users.doc('audit-consent-player').set(base('audit-consent-player'));
    await videos.doc('audit-revoke-consent').set({uid: 'audit-club', playerUid: 'audit-consent-player', playerConsentRequired: true, playerConsentAt: new Date(), playerConsentDecision: 'accepted', status: 'ready', moderationStatus: 'approved', isPublic: true, publicFeedVisible: true});
    await links.respondToClubVideo.run(request('audit-consent-player', {videoId: 'audit-revoke-consent', accepted: false}));
    const video = (await videos.doc('audit-revoke-consent').get()).data();
    assert.equal(video.playerConsentAt, null);
    assert.equal(video.playerConsentDecision, 'refused');
    assert.equal(video.status, 'under_review');
    assert.equal(video.isPublic, false);
  });

  await check('R13', 'An admin verdict approves the current proof even when the portal examined an older proof', async () => {
    const uid = 'audit-review-race';
    await users.doc(uid).set(base(uid, 'joueur', {contractStatus: 'free', contractStatusProof: {status: 'pending', fileUrl: 'gs://demo-adfoot.appspot.com/identityDocuments/' + uid + '/contractProofs/contract_222.pdf', submittedAt: new Date()}}));
    // The portal sends only the user ID and verdict: no expected proof identity.
    await assert.rejects(proofs.reviewContractStatusProof.run(request('audit-admin', {uid, status: 'approved', contractStatus: 'free'}, true)), (e) => e.code === 'failed-precondition');
    const proof = (await users.doc(uid).get()).get('contractStatusProof');
    assert.equal(proof.status, 'pending');
    assert.match(proof.fileUrl, /contract_222/);
  });

  await check('R14', 'A backfill marks itself complete even when every individual projection failed', async () => {
    const stub = mock.method(projection, 'syncPublicProfile', async () => { throw new Error('AUDIT simulated transient outage'); });
    try {
      await assert.rejects(cleanup.backfillContractStatusVisibility.run({}), /incomplete/);
      assert.notEqual((await db.collection('migration_state').doc('public_profiles_contract_status_v1').get()).get('completed'), true);
      assert.ok(stub.mock.callCount() > 0);
    } finally { stub.mock.restore(); }
  });

  await check('R15', 'A confirmation running concurrently with closure resurrects an ended affiliation', async () => {
    const playerUid = 'audit-race-player';
    await users.doc(playerUid).set(base(playerUid));
    await clubLinks.doc('audit-race-link').set({clubUid: 'audit-club', clubName: 'Audit Club', declaredUnderAgreementRef: 'AUDIT', playerUid, status: 'declared', declaredFacts: {}});
    const [confirmation, ending] = await Promise.allSettled([
      links.confirmClubLink.run(request(playerUid, {linkId: 'audit-race-link'})),
      links.endClubLink.run(request('audit-club', {linkId: 'audit-race-link'})),
    ]);
    assert.equal(ending.status, 'fulfilled');
    if (confirmation.status === 'rejected') assert.equal(confirmation.reason.code, 'failed-precondition');
    const link = (await clubLinks.doc('audit-race-link').get()).data();
    assert.equal(link.status, 'ended');
    assert.ok(link.endedAt);
    assert.equal((await users.doc(playerUid).get()).get('clubAffiliation'), undefined);
  });

  await check('R16', 'Storage allows anonymous reading of a minor video by applying the club protection state', async () => {
    await users.doc('audit-storage-minor').set(base('audit-storage-minor', 'joueur', {isMinorProfile: true, minorProfileApproved: false, minorMediaConsentApproved: false}));
    await videos.doc('audit-storage-minor-video').set({uid: 'audit-club', playerUid: 'audit-storage-minor', storagePath: 'mp4/audit-storage-minor-video/clip.mp4', status: 'under_review', publicFeedVisible: false, playerConsentRequired: true, playerConsentAt: null});
    const objectPath = 'mp4/audit-storage-minor-video/clip.mp4';
    await env.withSecurityRulesDisabled(async (ctx) => uploadBytes(ref(ctx.storage('gs://' + storage.bucket().name), objectPath), new Uint8Array([4, 5, 6]), {contentType: 'video/mp4'}));
    await assert.rejects(getBytes(ref(env.unauthenticatedContext().storage('gs://' + storage.bucket().name), objectPath)));
  });

  await check('R17', 'Purging a minor media omits the video and bytes uploaded by the club for that minor', async () => {
    await originalPurgeMinorMedia('audit-storage-minor', {});
    assert.equal((await videos.doc('audit-storage-minor-video').get()).exists, false);
    assert.equal((await storage.bucket().file('mp4/audit-storage-minor-video/clip.mp4').exists())[0], false);
  });

  await check('R18', 'The new OR profile query is denied even for the player own video list', async () => {
    const uid = 'audit-query-player';
    await users.doc(uid).set(base(uid));
    await videos.doc('audit-query-self').set({uid, status: 'ready', publicFeedVisible: true, updatedAt: new Date()});
    const client = env.authenticatedContext(uid).firestore();
    const previousQuery = await getDocs(query(collection(client, 'videos'), where('uid', '==', uid), orderBy('updatedAt', 'desc'), limit(20)));
    assert.equal(previousQuery.size, 1);
    assert.equal((await getDocs(query(collection(client, 'videos'), or(where('uid', '==', uid), where('playerUid', '==', uid)), orderBy('updatedAt', 'desc'), limit(20)))).size, 1);
    await users.doc('audit-query-viewer').set(base('audit-query-viewer', 'fan'));
    const visitor = env.authenticatedContext('audit-query-viewer').firestore();
    const previousVisitorQuery = await getDocs(query(collection(visitor, 'videos'), where('uid', '==', uid), where('status', '==', 'ready'), orderBy('updatedAt', 'desc'), limit(20)));
    assert.equal(previousVisitorQuery.size, 1);
    assert.equal((await getDocs(query(collection(visitor, 'videos'), and(or(where('uid', '==', uid), where('playerUid', '==', uid)), where('status', '==', 'ready'), where('publicFeedVisible', '==', true)), orderBy('updatedAt', 'desc'), limit(20)))).size, 1);
  });

  await check('R19', 'New club accounts never qualify for historical publication', async () => {
    const result = await links.enrollClubPlayer.run(request('audit-club', {
      email: 'new-publication@example.invalid', nom: 'New player', birthDate: '2000-01-01',
    }));
    const uid = result.data.uid;
    const created = (await users.doc(uid).get()).data();
    assert.equal(created.profileSubmissionRequired, true);
    assert.equal(projection.shouldGrandfatherSubmission(created, new Date(Date.now() + 86400000)), false);
    await projection.syncPublicProfile(uid);
    // Withheld, not absent: see withheldProjection() in
    // functions/src/public_profile_projection.ts.
    const withheld = await db.collection('public_profiles').doc(uid).get();
    assert.equal(withheld.exists, true);
    assert.equal(withheld.get('profileWithholdReason'), 'not_submitted');
  });

  await check('R20', 'An existing historical projection survives the first new-backend write', async () => {
    const uid = 'audit-historical';
    const user = base(uid);
    delete user.profileSubmittedAt;
    await users.doc(uid).set(user);
    await db.collection('public_profiles').doc(uid).set({uid, nom: uid, isMinorProfile: false});
    await projection.syncPublicProfile(uid);
    assert.equal((await db.collection('public_profiles').doc(uid).get()).exists, true);
    assert.equal((await users.doc(uid).get()).get('profileSubmissionGrandfathered'), true);
  });

  await check('R21', 'Re-review replaces the retention task and rejects a stale proof identity', async () => {
    const uid = 'audit-retention-player';
    const path = `identityDocuments/${uid}/contractProofs/contract_900.pdf`;
    const fileUrl = `gs://${storage.bucket().name}/${path}`;
    await users.doc(uid).set(base(uid));
    await env.withSecurityRulesDisabled(async (ctx) => uploadBytes(ref(ctx.storage('gs://' + storage.bucket().name), path), new Uint8Array([1,2,3]), {contentType:'application/pdf'}));
    await proofs.submitContractStatusProof.run(request(uid, {fileUrl}));
    await proofs.reviewContractStatusProof.run(request('audit-admin', {uid, expectedFileUrl: fileUrl, status:'rejected'}, true));
    await proofs.reviewContractStatusProof.run(request('audit-admin', {uid, expectedFileUrl: fileUrl, expectedStatus:'rejected', expectedReviewRevision:1, status:'approved', contractStatus:'free'}, true));
    const tasks = await db.collection('contract_proof_purges').where('uid','==',uid).get();
    assert.equal(tasks.size, 1);
    assert.ok(tasks.docs[0].get('purgeAfter').toMillis() > Date.now() + 700 * 86400000);
    const replacementPath = path.replace('900', '901');
    const replacementUrl = fileUrl.replace('900', '901');
    await env.withSecurityRulesDisabled(async (ctx) => uploadBytes(ref(ctx.storage('gs://' + storage.bucket().name), replacementPath), new Uint8Array([4,5,6]), {contentType:'application/pdf'}));
    await proofs.submitContractStatusProof.run(request(uid, {fileUrl:replacementUrl}));
    await assert.rejects(proofs.reviewContractStatusProof.run(request('audit-admin', {uid, expectedFileUrl:fileUrl, status:'approved', contractStatus:'free'}, true)), (e) => e.code === 'failed-precondition');
    assert.equal((await users.doc(uid).get()).get('contractStatusProof.fileUrl'), replacementUrl);
    assert.equal((await users.doc(uid).get()).get('contractStatusProof.status'), 'pending');
  });

  await check('R22', 'Concurrent clubs cannot create two open proposals for one player', async () => {
    await users.doc('audit-proposal-player').set(base('audit-proposal-player'));
    await seedClub('audit-other-club');
    const responses = await Promise.allSettled([
      links.proposeClubLink.run(request('audit-club', {playerUid:'audit-proposal-player'})),
      links.proposeClubLink.run(request('audit-other-club', {playerUid:'audit-proposal-player'})),
    ]);
    assert.equal(responses.filter((response) => response.status === 'fulfilled').length, 1);
    assert.equal((await clubLinks.where('playerUid','==','audit-proposal-player').get()).size, 1);
  });

  await check('R23', 'Rules reject contact data before publication and preserve seasons and salaries', async () => {
    const client = env.authenticatedContext('audit-club').firestore();
    const offer = {titre:'Saison 2025/2026', description:'Présentation du poste', remuneration:'1 500 000 FCFA par mois', recruteur:{uid:'audit-club',nom:'Audit Club',role:'club'}};
    await setDoc(doc(client,'offres','audit-safe-offer'), offer);
    for (const description of ['Contact 76123456', 'mail@example.invalid', 'WhatsApp', 'Contact ７６１２３４５６', 'Contact 76\u200b123456']) {
      await assert.rejects(setDoc(doc(client,'offres','audit-unsafe-offer'), {...offer,description}));
    }
    await assert.rejects(setDoc(doc(client,'offres','audit-unsafe-owner'), {...offer,recruteur:{...offer.recruteur,nom:'Contact 76123456'}}));
  });

  await check('R24', 'Verified recruiters can query a minor profile including club uploads', async () => {
    const uid = 'audit-protected-query';
    await users.doc(uid).set(base(uid,'joueur',{isMinorProfile:true,minorProfileApproved:true,minorMediaConsentApproved:true}));
    await users.doc('audit-verified-scout').set(base('audit-verified-scout','recruteur',{profileVerified:true}));
    await videos.doc('audit-protected-own').set({uid,status:'ready',publicFeedVisible:false,updatedAt:new Date()});
    await videos.doc('audit-protected-club').set({uid:'audit-club',playerUid:uid,status:'ready',publicFeedVisible:false,updatedAt:new Date()});
    const read = (actor) => getDocs(query(collection(env.authenticatedContext(actor).firestore(),'videos'), and(or(where('uid','==',uid),where('playerUid','==',uid)),where('status','==','ready')),orderBy('updatedAt','desc')));
    assert.equal((await read('audit-verified-scout')).size,2);
    await assert.rejects(read('audit-query-viewer'));
    await users.doc(uid).update({profilePublic:false});
    await assert.rejects(read('audit-verified-scout'));
  });

  await check('R25', 'Private and disabled subjects leave the public video audience', async () => {
    const uid = 'pass2-private';
    await users.doc(uid).set(base(uid));
    await videos.doc(uid).set({uid,status:'ready',publicFeedVisible:true});
    for (const state of [{profilePublic:false},{profilePublic:true,authDisabled:true},{authDisabled:false,estActif:false}]) {
      await users.doc(uid).update(state);
      await projection.syncPublicProfile(uid);
      assert.equal((await videos.doc(uid).get()).get('publicFeedVisible'),false);
      const visitor = env.authenticatedContext('audit-query-viewer').firestore();
      await assert.rejects(getDocs(query(collection(visitor,'videos'),where('uid','==',uid),where('status','==','ready'))));
    }
  });

  await check('R26', 'Role changes use the private birth date and refuse open affiliations', async () => {
    const uid = 'pass2-role';
    await users.doc(uid).set(base(uid,'fan',{createdByAdmin:true,profileVerified:true}));
    await users.doc(uid).collection('private').doc('contact').set({birthDate:new Date('2000-01-01')});
    const stub = mock.method(auth,'getUser',async () => ({uid,emailVerified:true,disabled:false,customClaims:{}}));
    try {
      await accounts.changeManagedAccountRole.run(request('audit-admin',{uid,newRole:'joueur'},true));
      assert.equal((await users.doc(uid).get()).get('role'),'joueur');
      assert.equal((await users.doc(uid).get()).get('profileVerified'),false);
      await clubLinks.doc(uid).set({clubUid:'audit-club',playerUid:uid,status:'confirmed'});
      await assert.rejects(accounts.changeManagedAccountRole.run(request('audit-admin',{uid,newRole:'fan'},true)),e=>e.code==='failed-precondition');
      assert.equal((await users.doc(uid).get()).get('role'),'joueur');
    } finally { stub.mock.restore(); }
  });

  await check('R27', 'Ending the actual affiliation invalidates its verification badge', async () => {
    const uid = 'pass2-departure';
    await users.doc(uid).set(base(uid,'joueur',{profileVerified:true,profileVerificationStatus:'verified',clubAffiliation:{linkId:uid},currentClubName:'AS Test'}));
    await clubLinks.doc(uid).set({clubUid:'audit-club',playerUid:uid,status:'confirmed'});
    await links.endClubLink.run(request(uid,{linkId:uid}));
    const player = (await users.doc(uid).get()).data();
    assert.equal(player.clubAffiliation,undefined);
    assert.equal(player.profileVerified,false);
    assert.equal(player.profileVerificationStatus,'pending');
  });

  await check('R28', 'Rejecting an approved proof cannot shorten its existing retention', async () => {
    const uid='pass2-proof';
    const path=`identityDocuments/${uid}/contractProofs/contract_1000.pdf`;
    const fileUrl=`gs://${storage.bucket().name}/${path}`;
    await users.doc(uid).set(base(uid));
    await env.withSecurityRulesDisabled(async ctx=> uploadBytes(ref(ctx.storage('gs://'+storage.bucket().name),path),new Uint8Array([1,2,3]),{contentType:'application/pdf'}));
    await proofs.submitContractStatusProof.run(request(uid,{fileUrl}));
    await proofs.reviewContractStatusProof.run(request('audit-admin',{uid,expectedFileUrl:fileUrl,status:'approved',contractStatus:'free'},true));
    const task=()=>db.collection('contract_proof_purges').where('uid','==',uid).get();
    const deadline=(await task()).docs[0].get('purgeAfter').toMillis();
    await proofs.reviewContractStatusProof.run(request('audit-admin',{uid,expectedFileUrl:fileUrl,expectedStatus:'approved',expectedReviewRevision:1,status:'rejected'},true));
    assert.ok((await task()).docs[0].get('purgeAfter').toMillis()>=deadline);
    assert.equal((await proofs.submitContractStatusProof.run(request(uid,{fileUrl}))).status,'rejected');
    await users.doc(uid).update({role:'fan'});
    await assert.rejects(proofs.reviewContractStatusProof.run(request('audit-admin',{uid,expectedFileUrl:fileUrl,status:'approved',contractStatus:'free'},true)),e=>e.code==='failed-precondition');
  });

  await check('R29', 'A refresh cannot transfer an existing upload to another player', async () => {
    const uid='pass2-other-subject';
    await users.doc(uid).set(base(uid));
    await clubLinks.doc(uid).set({clubUid:'audit-club',playerUid:uid,status:'confirmed'});
    await videos.doc('pass2-session').set({uid:'audit-club',playerUid:'audit-upload-player',status:'processing'});
    await assert.rejects(uploads.createUploadSession.run(request('audit-club',{sessionId:'pass2-session',playerUid:uid,contentType:'video/mp4',fileSizeBytes:10})),e=>e.code==='failed-precondition');
    assert.equal((await videos.doc('pass2-session').get()).get('playerUid'),'audit-upload-player');
  });

  await check('R30', 'Refresh rechecks finalization inside its transaction', async () => {
    const uid='pass2-refresh-player';
    const session='pass2-finalized';
    await users.doc(uid).set(base(uid));
    await videos.doc(session).set({uid,status:'processing'});
    const original = db.runTransaction;
    let finalized=false;
    const stub=mock.method(db,'runTransaction',async function (callback,...options) {
      if (!finalized) { finalized=true; await videos.doc(session).update({finalizedAt:new Date(),status:'ready',optimized:true}); }
      return original.call(this,callback,...options);
    });
    try {
      await assert.rejects(uploads.createUploadSession.run(request(uid,{sessionId:session,contentType:'video/mp4',fileSizeBytes:10})),e=>e.code==='failed-precondition');
      assert.equal((await videos.doc(session).get()).get('status'),'ready');
    } finally { stub.mock.restore(); }
  });

  await check('R31', 'Administrative disabling withdraws public videos in the same commit', async () => {
    const uid='pass2-toggle';
    const record={uid,email:'toggle@example.invalid',emailVerified:true,disabled:false,customClaims:{}};
    authUsers.set(record.email,record);
    await users.doc(uid).set(base(uid,'joueur',{createdByAdmin:true}));
    await videos.doc(uid).set({uid,status:'ready',publicFeedVisible:true});
    await db.collection('public_profiles').doc(uid).set({uid,isMinorProfile:false});
    const stub=mock.method(auth,'getUser',async()=>record);
    try {
      await accounts.disableManagedAccountAuth.run(request('audit-admin',{uid},true));
      assert.equal((await videos.doc(uid).get()).get('publicFeedVisible'),false);
      // Un adulte desactive est withheld, pas absent (voir
      // withheldProjection() dans public_profile_projection.ts).
      const disabledProjection = await db.collection('public_profiles').doc(uid).get();
      assert.equal(disabledProjection.exists,true);
      assert.equal(disabledProjection.get('profileWithholdReason'),'account_disabled');
      await accounts.enableManagedAccountAuth.run(request('audit-admin',{uid},true));
      assert.equal((await videos.doc(uid).get()).get('publicFeedVisible'),true);
    } finally { stub.mock.restore(); }
  });
  await check('R32', 'Club erasure invalidates only badges attached to the removed affiliation', async () => {
    const clubUid = 'pass2-erased-club';
    await seedClub(clubUid);
    for (const [uid, linkId] of [['pass2-erased-player','pass2-erased-link'],['pass2-other-player','other-current-link']]) {
      await users.doc(uid).set(base(uid,'joueur',{
        profileVerified:true, profileVerificationStatus:'verified',
        clubAffiliation:{linkId}, currentClubName:'AS Test',
      }));
    }
    await clubLinks.doc('pass2-erased-link').set({clubUid,playerUid:'pass2-erased-player',status:'confirmed'});
    await clubLinks.doc('pass2-old-link').set({clubUid,playerUid:'pass2-other-player',status:'ended'});
    await accounts.purgeAccountData(clubUid);
    const player = (await users.doc('pass2-erased-player').get()).data();
    assert.equal(player.profileVerified,false);
    assert.equal(player.clubAffiliation,undefined);
    const other = (await users.doc('pass2-other-player').get()).data();
    assert.equal(other.profileVerified,true);
    assert.equal(other.clubAffiliation.linkId,'other-current-link');
    assert.equal((await users.doc(clubUid).get()).exists,false);
  });
  await check('R33', 'Disabled or inactive recruiters cannot read protected Storage files', async () => {
    const uid = 'pass3-scout';
    const playerUid = 'pass3-protected-player';
    await users.doc(uid).set(base(uid,'recruteur',{profileVerified:true}));
    await users.doc(playerUid).set(base(playerUid,'joueur',{
      isMinorProfile:true,minorProfileApproved:true,minorMediaConsentApproved:true,
    }));
    const paths = [
      `cvs/${playerUid}/cv_1.pdf`,
      `identityDocuments/${playerUid}/passport_1.jpg`,
      'videos/pass3-protected.mp4',
    ];
    await videos.doc('pass3-protected').set({uid:playerUid,status:'ready'});
    await env.withSecurityRulesDisabled(async ctx => {
      for (const path of paths) await uploadBytes(ref(ctx.storage('gs://'+storage.bucket().name),path),new Uint8Array([1,2,3]));
    });
    const object = path => ref(env.authenticatedContext(uid).storage('gs://'+storage.bucket().name),path);
    for (const path of paths) await getBytes(object(path));
    for (const state of [{authDisabled:true},{authDisabled:false,estActif:false}]) {
      await users.doc(uid).update(state);
      for (const path of paths) await assert.rejects(getBytes(object(path)));
    }
  });

  await check('R34', 'Pending moderation uses the optimization state at commit time', async () => {
    const id = 'pass3-pending-race';
    await users.doc(id).set(base(id));
    await videos.doc(id).set({uid:id,status:'processing',optimized:false});
    await duringFirstTransaction(
      () => videos.doc(id).update({status:'under_review',optimized:true}),
      () => content.adminSetVideoStatus.run(request('audit-admin',{videoId:id,status:'pending'},true)),
    );
    assert.equal((await videos.doc(id).get()).get('status'),'under_review');
    assert.equal((await videos.doc(id).get()).get('optimized'),true);
  });

  await check('R35', 'Finalization cannot resurrect a deleted session or bypass a newly disabled subject', async () => {
    const uid = 'pass3-finalize';
    const path = `videos/${uid}.mp4`;
    await env.withSecurityRulesDisabled(async ctx => uploadBytes(
      ref(ctx.storage('gs://'+storage.bucket().name),path),
      new Uint8Array([0,0,0,12,102,116,121,112,105,115,111,109]),
      {contentType:'video/mp4'},
    ));
    for (const mode of ['deleted','disabled']) {
      await users.doc(uid).set(base(uid));
      await videos.doc(uid).set({uid,status:'processing',storagePath:path});
      await duringFirstTransaction(
        () => mode === 'deleted' ? videos.doc(uid).delete() : users.doc(uid).update({authDisabled:true}),
        () => assert.rejects(uploads.finalizeUpload.run(request(uid,{sessionId:uid,metadata:{duration:1}})),
          e => mode === 'deleted' ? e.code === 'not-found' : e.code === 'permission-denied'),
      );
      assert.equal((await videos.doc(uid).get()).get('finalizedAt'),undefined);
      if (mode === 'deleted') assert.equal((await videos.doc(uid).get()).exists,false);
    }
  });

  await check('R36', 'Proposal and confirmation recheck the actual club role and disabled state', async () => {
    const clubUid = 'pass3-link-club';
    const playerUid = 'pass3-link-player';
    await seedClub(clubUid);
    await users.doc(playerUid).set(base(playerUid));
    await duringFirstTransaction(
      () => users.doc(clubUid).update({authDisabled:true}),
      () => assert.rejects(links.proposeClubLink.run(request(clubUid,{playerUid})),e=>e.code==='permission-denied'),
    );
    await seedClub(clubUid);
    await users.doc(clubUid).update({role:'fan'});
    await clubLinks.doc(playerUid).set({clubUid,playerUid,status:'declared',declaredByAdmin:true});
    await assert.rejects(links.confirmClubLink.run(request(playerUid,{linkId:playerUid})),e=>e.code==='failed-precondition');
  });

  await check('R37', 'Player certification accepts the same complete base profile as both clients', async () => {
    for (const field of ['team','clubActuel']) {
      const uid = 'pass3-complete-'+field;
      await users.doc(uid).set(base(uid,'joueur',{createdByAdmin:true,[field]:'AS Test'}));
      const stub = mock.method(auth,'getUser',async()=>({uid,emailVerified:true,disabled:false,customClaims:{}}));
      try {
        await accounts.updateManagedAccountProfile.run(request('audit-admin',{uid,patch:{profileVerified:true}},true));
        assert.equal((await users.doc(uid).get()).get('profileVerified'),true);
      } finally { stub.mock.restore(); }
    }
  });

  await check('R38', 'Administrative profile edits cannot recreate deleted users or certify disabled users', async () => {
    for (const mode of ['disabled','deleted']) {
      const uid = 'pass3-admin-'+mode;
      await users.doc(uid).set(base(uid,'fan',{createdByAdmin:true}));
      const stub = mock.method(auth,'getUser',async()=>({uid,emailVerified:true,disabled:false,customClaims:{}}));
      try {
        await duringFirstTransaction(
          () => mode === 'deleted' ? users.doc(uid).delete() : users.doc(uid).update({authDisabled:true,estActif:false}),
          () => assert.rejects(accounts.updateManagedAccountProfile.run(request('audit-admin',{uid,patch:{profileVerified:true}},true)),
            e => mode === 'deleted' ? e.code === 'not-found' : e.code === 'failed-precondition'),
        );
        if (mode === 'deleted') assert.equal((await users.doc(uid).get()).exists,false);
        else assert.notEqual((await users.doc(uid).get()).get('profileVerified'),true);
      } finally { stub.mock.restore(); }
    }
  });

  await check('R39', 'Replacing a proof cannot reset an already claimed purge', async () => {
    const uid = 'pass3-purge';
    await users.doc(uid).set(base(uid));
    const urls = [];
    for (const n of [1,2]) {
      const path = `identityDocuments/${uid}/contractProofs/contract_${n}.pdf`;
      await env.withSecurityRulesDisabled(async ctx => uploadBytes(ref(ctx.storage('gs://'+storage.bucket().name),path),new Uint8Array([1,2,3])));
      urls.push(`gs://${storage.bucket().name}/${path}`);
    }
    await proofs.submitContractStatusProof.run(request(uid,{fileUrl:urls[0]}));
    await proofs.reviewContractStatusProof.run(request('audit-admin',{uid,expectedFileUrl:urls[0],status:'rejected'},true));
    const task = (await db.collection('contract_proof_purges').where('uid','==',uid).get()).docs[0].ref;
    const expired = new Date(Date.now()-1000);
    await task.update({purgeAfter:expired,purging:true});
    await proofs.submitContractStatusProof.run(request(uid,{fileUrl:urls[1]}));
    assert.equal((await task.get()).get('purging'),true);
    assert.equal((await task.get()).get('purgeAfter').toMillis(),expired.getTime());
    assert.equal((await users.doc(uid).get()).get('contractStatusProof.fileUrl'),urls[1]);
  });

  await check('R40', 'Upload reservation rechecks the club role inside the transaction', async () => {
    const clubUid = 'pass3-upload-club';
    const playerUid = 'pass3-upload-player';
    await seedClub(clubUid);
    await users.doc(playerUid).set(base(playerUid));
    await clubLinks.doc(playerUid).set({clubUid,playerUid,status:'confirmed'});
    const stub = mock.method(Object.getPrototypeOf(storage.bucket().file('audit')),'createResumableUpload',async()=>['https://example.invalid/upload']);
    try {
      await duringFirstTransaction(
        () => users.doc(clubUid).update({role:'fan'}),
        () => assert.rejects(uploads.createUploadSession.run(request(clubUid,{sessionId:'pass3-upload-session',playerUid,contentType:'video/mp4',fileSizeBytes:12})),
          e=>e.code==='failed-precondition'),
      );
      assert.equal((await videos.doc('pass3-upload-session').get()).exists,false);
    } finally { stub.mock.restore(); }
  });
  await check('R41', 'Private previews remain available to active parties while public bytes require consent', async () => {
    const uid = 'pass3-consent-storage';
    const id = 'pass3-consent-media';
    const path = `videos/${id}.mp4`;
    await users.doc(uid).set(base(uid));
    await videos.doc(id).set({uid:'audit-club',playerUid:uid,status:'ready',playerConsentRequired:true,playerConsentAt:null});
    await env.withSecurityRulesDisabled(async ctx => uploadBytes(ref(ctx.storage('gs://'+storage.bucket().name),path),new Uint8Array([1,2,3])));
    const object = actor => ref((actor ? env.authenticatedContext(actor) : env.unauthenticatedContext()).storage('gs://'+storage.bucket().name),path);
    await getBytes(object(uid));
    await getBytes(object('audit-club'));
    await assert.rejects(getBytes(object(null)));
    await videos.doc(id).update({playerConsentAt:new Date()});
    await getBytes(object(null));
    await videos.doc(id).update({status:'under_review'});
    await users.doc(uid).update({authDisabled:true});
    await assert.rejects(getBytes(object(uid)));
    await getBytes(object('audit-club'));
  });

  await check('R42', 'Malformed video-share URLs return an ordinary unavailable page', async () => {
    for (const path of ['/v/%','/v/%E0%A4%A']) {
      const response = {
        statusCode:0, body:'',
        status(code) { this.statusCode=code; return this; },
        set() { return this; },
        send(html) { this.body=html; return this; },
        end() {},
      };
      await videoSharePage({method:'GET',path,get:()=>null},response);
      assert.equal(response.statusCode,404);
      assert.match(response.body,/Vidéo indisponible/);
    }
  });
  await check('R43', 'Thumbnail reservation cannot recreate a session deleted while issuing its ticket', async () => {
    const uid = 'pass3-thumbnail';
    await users.doc(uid).set(base(uid));
    await videos.doc(uid).set({uid,status:'processing'});
    const stub = mock.method(Object.getPrototypeOf(storage.bucket().file('audit')),'createResumableUpload',async()=>{
      await videos.doc(uid).delete();
      return ['https://example.invalid/upload'];
    });
    try {
      await assert.rejects(uploads.requestThumbnailUploadUrl.run(request(uid,{sessionId:uid,hash:'a'.repeat(32),size:30,contentType:'image/jpeg'})),e=>e.code==='not-found');
      assert.equal((await videos.doc(uid).get()).exists,false);
    } finally { stub.mock.restore(); }
  });
  await check('R44', 'Reprovisioning preserves concurrent privacy, counters, photo and private contact edits', async () => {
    const uid = 'pass4-fresh-profile';
    const email = `${uid}@example.invalid`;
    authUsers.set(email,{uid,email,displayName:uid,emailVerified:true,disabled:false,customClaims:{}});
    await users.doc(uid).set(base(uid,'joueur',{followers:1,followings:2,photoProfil:'old-photo'}));
    await users.doc(uid).collection('private').doc('contact').set({birthDate:new Date('2000-01-01'),phone:'old-phone'});
    await videos.doc(uid).set({uid,status:'ready',publicFeedVisible:true});
    await duringFirstTransaction(async () => {
      await users.doc(uid).update({profilePublic:false,followers:5,followings:7,photoProfil:'new-photo'});
      await users.doc(uid).collection('private').doc('contact').update({phone:'new-phone'});
    },()=>managed.provisionManagedAccount.run(request('audit-admin',{email,nom:uid,role:'joueur',birthDate:'2000-01-01'},true)));
    const user = (await users.doc(uid).get()).data();
    assert.equal(user.profilePublic,false);
    assert.equal(user.followers,5);
    assert.equal(user.followings,7);
    assert.equal(user.photoProfil,'new-photo');
    assert.equal((await users.doc(uid).collection('private').doc('contact').get()).get('phone'),'new-phone');
    assert.equal((await videos.doc(uid).get()).get('publicFeedVisible'),false);
  });

  await check('R45', 'Reprovisioning refuses an account deleted, retyped or disabled after its initial lookup', async () => {
    for (const mode of ['deleted','role','disabled']) {
      const uid = 'pass4-provision-'+mode;
      const email = `${uid}@example.invalid`;
      authUsers.set(email,{uid,email,displayName:uid,emailVerified:true,disabled:false,customClaims:{}});
      await users.doc(uid).set(base(uid));
      await duringFirstTransaction(
        ()=>mode==='deleted' ? users.doc(uid).delete() : users.doc(uid).update(mode==='role' ? {role:'fan'} : {authDisabled:true,estActif:false}),
        ()=>assert.rejects(managed.provisionManagedAccount.run(request('audit-admin',{email,nom:uid,role:'joueur',birthDate:'2000-01-01'},true)),
          e=>e.code===(mode==='deleted' ? 'not-found' : mode==='role' ? 'already-exists' : 'failed-precondition')),
      );
      const user = await users.doc(uid).get();
      if (mode==='deleted') assert.equal(user.exists,false);
      else if (mode==='role') assert.equal(user.get('role'),'fan');
      else assert.equal(user.get('authDisabled'),true);
    }
  });

  await check('R46', 'Reprovisioning invalidates changed identity while preserving an unchanged verification', async () => {
    for (const changed of [true,false]) {
      const uid = 'pass4-identity-'+changed;
      const email = `${uid}@example.invalid`;
      authUsers.set(email,{uid,email,displayName:uid,emailVerified:true,disabled:false,customClaims:{}});
      await users.doc(uid).set(base(uid,'joueur',{profileVerified:true,profileVerificationStatus:'verified'}));
      await users.doc(uid).collection('private').doc('contact').set({birthDate:new Date(changed ? '1990-01-01' : '2000-01-01')});
      await managed.provisionManagedAccount.run(request('audit-admin',{email,nom:uid,role:'joueur',birthDate:'2000-01-01'},true));
      assert.equal((await users.doc(uid).get()).get('profileVerified'),!changed);
      assert.equal((await users.doc(uid).get()).get('profileVerificationStatus'),changed ? 'pending' : 'verified');
    }
  });

  await check('R47', 'Reprovisioning cannot restore parental consent revoked during its lookup', async () => {
    const uid = 'pass4-withdrawal';
    const email = `${uid}@example.invalid`;
    authUsers.set(email,{uid,email,displayName:uid,emailVerified:true,disabled:false,customClaims:{}});
    await users.doc(uid).set(base(uid,'joueur',{isMinorProfile:true,minorProfileApproved:true,minorMediaConsentApproved:true}));
    const guardian = users.doc(uid).collection('private').doc('guardianConsent');
    await guardian.set({status:'admin_recorded'});
    await duringFirstTransaction(async()=>{
      await users.doc(uid).update({minorProfileApproved:false,minorMediaConsentApproved:false,minorMediaPurgePending:true});
      await guardian.set({status:'withdrawn',withdrawnByAdminUid:'audit-admin',withdrawalSource:'parent'});
    },()=>managed.provisionManagedAccount.run(request('audit-admin',{email,nom:uid,role:'joueur',birthDate:'2010-01-01'},true)));
    const user = (await users.doc(uid).get()).data();
    assert.equal(user.minorProfileApproved,false);
    assert.equal(user.minorMediaConsentApproved,false);
    assert.equal((await guardian.get()).get('status'),'withdrawn');
    assert.equal((await guardian.get()).get('withdrawalSource'),'parent');
  });

  await check('R48', 'A delayed oversized-object event neither creates a missing video nor downgrades a published one', async () => {
    const {optimizeMp4Video} = require('../../functions/lib/index.js');
    for (const exists of [false,true]) {
      const uid = 'pass4-optimizer-'+exists;
      if (exists) await videos.doc(uid).set({uid:'audit-upload-player',status:'ready',optimized:true,moderationStatus:'approved'});
      await optimizeMp4Video.run({data:{bucket:storage.bucket().name,name:`videos/${uid}.mp4`,contentType:'video/mp4',size:'999999999'}});
      const video = await videos.doc(uid).get();
      assert.equal(video.exists,exists);
      if (exists) { assert.equal(video.get('status'),'ready'); assert.equal(video.get('optimized'),true); }
    }
  });

  await check('R49', 'An optimizer output event cannot mark a submission playable before its playback contract is committed', async () => {
    const uid = 'pass4-optimizer-output';
    const path = `videos/${uid}.mp4`;
    await videos.doc(uid).set({uid:'audit-upload-player',status:'processing',optimized:false});
    await env.withSecurityRulesDisabled(async ctx=>uploadBytes(ref(ctx.storage('gs://'+storage.bucket().name),path),new Uint8Array([0,0,0,12,102,116,121,112,105,115,111,109]),{contentType:'video/mp4'}));
    const {optimizeMp4Video} = require('../../functions/lib/index.js');
    await optimizeMp4Video.run({data:{bucket:storage.bucket().name,name:path,contentType:'video/mp4',size:'12',metadata:{optimized:'true'}}});
    const video = (await videos.doc(uid).get()).data();
    assert.equal(video.optimized,false);
    assert.equal(video.status,'processing');
    assert.equal(video.playback,undefined);
  });
  await check('R50', 'Optimizer commits preserve moderation and cannot restore deleted or replaced submissions', async () => {
    const {readOptimizationContext,commitOptimizationUpdate} = require('../../functions/lib/video_optimization_state.js');
    for (const mode of ['deleted','ready','replaced','hidden','processing']) {
      const ref = videos.doc('pass4-commit-'+mode);
      await ref.set({uid:'audit-upload-player',createdAt:new Date('2026-11-01'),status:'processing',optimized:false});
      const expected = readOptimizationContext((await ref.get()).data());
      if (mode==='deleted') await ref.delete();
      else if (mode==='replaced') await ref.update({createdAt:new Date('2026-11-02')});
      else if (mode==='ready') await ref.update({status:'ready',optimized:true,moderationStatus:'approved',isPublic:true,visibility:'public'});
      else if (mode==='hidden') await ref.update({status:'hidden',moderationStatus:'hidden',isPublic:false,visibility:'private'});
      const updated = await commitOptimizationUpdate(ref,expected,{
        status:'under_review',optimized:true,moderationStatus:'pending',isPublic:false,visibility:'private',videoUrl:'https://example.invalid/optimized.mp4',
      });
      assert.equal(updated,['hidden','processing'].includes(mode));
      const result = await ref.get();
      if (mode==='deleted') assert.equal(result.exists,false);
      else if (mode==='ready') assert.equal(result.get('status'),'ready');
      else if (mode==='replaced') assert.equal(result.get('optimized'),false);
      else {
        assert.equal(result.get('status'),mode==='hidden' ? 'hidden' : 'under_review');
        assert.equal(result.get('optimized'),true);
        assert.equal(result.get('videoUrl'),'https://example.invalid/optimized.mp4');
        await commitOptimizationUpdate(ref,expected,{status:'error',optimized:false});
        assert.equal((await ref.get()).get('optimized'),true);
      }
    }
  });

  await check('R51', 'Mediated messaging still permits a verified minor-contact request held by administration', async () => {
    const scout = 'pass4-intake-scout';
    const minor = 'pass4-intake-minor';
    await users.doc(scout).set(base(scout,'recruteur',{profileVerified:true}));
    await users.doc(minor).set(base(minor,'joueur',{isMinorProfile:true,minorProfileApproved:true}));
    await db.collection('config').doc('messaging').set({mediatedOnly:true,supportUids:['adfoot-support']});
    const client = env.authenticatedContext(scout).firestore();
    const batch = writeBatch(client);
    batch.set(doc(client,'contact_intake_limits',scout),{lastIntakeAt:serverTimestamp()});
    batch.set(doc(client,'contact_intakes','pass4-held-request'),{
      requesterUid:scout,targetUid:minor,status:'new',agencyFollowUpStatus:'new',contactReason:'trial',introMessage:'Demande examinee par Adfoot',
    });
    try {
      await batch.commit();
      assert.equal((await db.collection('contact_intakes').doc('pass4-held-request').get()).get('targetUid'),minor);
      assert.equal((await db.collection('conversations').where('utilisateurIds','array-contains',minor).get()).empty,true);
    } finally { await db.collection('config').doc('messaging').delete(); }
  });

  await check('R52', 'Reprovisioning a non-player cannot erase minor protection from an existing private birth date', async () => {
    const uid = 'pass4-protected-fan';
    const email = `${uid}@example.invalid`;
    authUsers.set(email,{uid,email,displayName:uid,emailVerified:true,disabled:false,customClaims:{}});
    await users.doc(uid).set(base(uid,'fan',{isMinorProfile:true,minorProfileApproved:false}));
    await users.doc(uid).collection('private').doc('contact').set({birthDate:new Date('2010-01-01')});
    await managed.provisionManagedAccount.run(request('audit-admin',{email,nom:uid,role:'fan'},true));
    const user = (await users.doc(uid).get()).data();
    assert.equal(user.isMinorProfile,true);
    assert.equal(user.allowMessages,false);
    assert.equal(user.minorProfileApproved,false);
  });
  await check('R53', 'A real synthetic MP4 completes the optimizer and a repeated event preserves publication', async () => {
    const folder = mkdtempSync(join(tmpdir(),'adfoot-audit-mp4-'));
    const fixture = join(folder,'source.mp4');
    try {
      const ffmpeg = require('../../functions/node_modules/@ffmpeg-installer/ffmpeg');
      execFileSync(ffmpeg.path,['-y','-f','lavfi','-i','color=c=green:s=160x90:d=1',
        '-c:v','libx264','-pix_fmt','yuv420p','-movflags','+faststart',fixture],{stdio:'pipe',timeout:30000});
      const uid = 'pass4-real-optimizer';
      const path = `videos/${uid}.mp4`;
      const bytes = readFileSync(fixture);
      await videos.doc(uid).set({uid:'audit-upload-player',createdAt:new Date(),status:'processing',optimized:false,width:160,height:90});
      await env.withSecurityRulesDisabled(async ctx=>uploadBytes(ref(ctx.storage('gs://'+storage.bucket().name),path),bytes,{contentType:'video/mp4'}));
      const event = {data:{bucket:storage.bucket().name,name:path,contentType:'video/mp4',size:String(bytes.length)}};
      const {optimizeMp4Video} = require('../../functions/lib/index.js');
      await optimizeMp4Video.run(event);
      const video = (await videos.doc(uid).get()).data();
      assert.equal(video.status,'under_review');
      assert.equal(video.optimized,true);
      assert.equal(video.visibility,'private');
      assert.ok(video.videoUrl.startsWith('https://firebasestorage.googleapis.com/'));
      assert.ok(video.playback.sources.length>=1);
      assert.ok(video.sources.length>=1);
      await videos.doc(uid).update({status:'ready',moderationStatus:'approved',isPublic:true,visibility:'public'});
      await optimizeMp4Video.run(event);
      assert.equal((await videos.doc(uid).get()).get('status'),'ready');
    } finally {
      try { unlinkSync(fixture); } catch (error) { if (error.code!=='ENOENT') throw error; }
      rmdirSync(folder);
    }
  });
  await check('R54', 'A stale source generation cannot process a newer object at the same video path', async () => {
    const uid = 'pass5-stale-source';
    const path = `videos/${uid}.mp4`;
    await videos.doc(uid).set({uid:'audit-upload-player',createdAt:new Date(),status:'processing',optimized:false});
    await env.withSecurityRulesDisabled(async ctx=>uploadBytes(ref(ctx.storage('gs://'+storage.bucket().name),path),new Uint8Array([0,0,0,12,102,116,121,112,105,115,111,109]),{contentType:'video/mp4'}));
    const {optimizeMp4Video} = require('../../functions/lib/index.js');
    await optimizeMp4Video.run({data:{bucket:storage.bucket().name,name:path,contentType:'video/mp4',size:'12',generation:'1'}});
    assert.equal((await videos.doc(uid).get()).get('status'),'processing');
    assert.equal((await videos.doc(uid).get()).get('optimized'),false);
  });

  await check('R55', 'A failed moderation-audit write rolls back video approval', async () => {
    const uid = 'pass5-audit-failure';
    await users.doc(uid).set(base(uid));
    await videos.doc(uid).set({uid,status:'under_review',optimized:true});
    const prototype = Object.getPrototypeOf(videos.doc(uid));
    const originalSet = prototype.set;
    const originalTransaction = db.runTransaction;
    const fail = () => {throw new Error('Simulated audit write outage');};
    const referenceStub = mock.method(prototype,'set',function(...args){
      return this.path===`videoModerationDecisions/${uid}` ? fail() : originalSet.apply(this,args);
    });
    const transactionStub = mock.method(db,'runTransaction',function(callback,...options){
      return originalTransaction.call(this,async tx=>{
        const set = tx.set;
        tx.set = function(ref,...args){ return ref.path===`videoModerationDecisions/${uid}` ? fail() : set.call(this,ref,...args); };
        return callback(tx);
      },...options);
    });
    try {
      await assert.rejects(content.adminSetVideoStatus.run(request('audit-admin',{videoId:uid,status:'approved'},true)));
      assert.equal((await videos.doc(uid).get()).get('status'),'under_review');
      assert.equal((await db.collection('videoModerationDecisions').doc(uid).get()).exists,false);
    } finally { referenceStub.mock.restore(); transactionStub.mock.restore(); }
  });
  await check('R56', 'Two concurrent optimizer events produce only one native output and one valid playback token', async () => {
    await withSyntheticOptimization('pass5-concurrent',async({event,path,videoRef})=>{
      const {optimizeMp4Video} = require('../../functions/lib/index.js');
      const {Bucket,File} = await import('../../functions/node_modules/@google-cloud/storage/build/esm/src/index.js');
      const filePrototype = File.prototype;
      const download = filePrototype.download;
      const upload = Bucket.prototype.upload;
      let headers = 0;
      let uploads = 0;
      let release;
      const gate = new Promise(resolve=>{release=resolve;});
      const downloadStub = mock.method(filePrototype,'download',async function(options,...args){
        const result = await download.call(this,options,...args);
        if (this.name===path && options?.start===0 && options?.end===11) {
          if (++headers===2) release();
          await gate;
        }
        return result;
      });
      const uploadStub = mock.method(Bucket.prototype,'upload',async function(file,options,...args){
        if (options?.destination===path) uploads++;
        return upload.call(this,file,options,...args);
      });
      try {
        await Promise.all([optimizeMp4Video.run(event),optimizeMp4Video.run(event)]);
        assert.equal(uploads,1);
        const video = (await videoRef.get()).data();
        const [metadata] = await storage.bucket().file(path).getMetadata();
        assert.equal(video.optimized,true);
        assert.equal(video.optimizationRun,undefined);
        assert.equal(new URL(video.videoUrl).searchParams.get('token'),metadata.metadata.firebaseStorageDownloadTokens);
      } finally { downloadStub.mock.restore(); uploadStub.mock.restore(); }
    });
  });

  await check('R57', 'Deletion during native output upload removes the abandoned generation without recreating its video', async () => {
    await withSyntheticOptimization('pass5-deleted-output',async({event,path,videoRef})=>{
      const {optimizeMp4Video} = require('../../functions/lib/index.js');
      const {Bucket} = await import('../../functions/node_modules/@google-cloud/storage/build/esm/src/index.js');
      const upload = Bucket.prototype.upload;
      const stub = mock.method(Bucket.prototype,'upload',async function(file,options,...args){
        const result = await upload.call(this,file,options,...args);
        if (options?.destination===path) await videoRef.delete();
        return result;
      });
      try {
        await optimizeMp4Video.run(event);
        assert.equal((await videoRef.get()).exists,false);
        assert.equal((await storage.bucket().file(path).exists())[0],false);
      } finally { stub.mock.restore(); }
    });
  });

  await check('R58', 'Optimizer ownership expires safely and an old worker cannot release or commit over its successor', async () => {
    const state = require('../../functions/lib/video_optimization_state.js');
    const ref = videos.doc('pass5-lease');
    await ref.set({uid:'audit-upload-player',createdAt:new Date(),status:'processing',optimized:false});
    const expected = state.readOptimizationContext((await ref.get()).data());
    const now = Date.now();
    const claims = await Promise.all(['one','two'].map(id=>state.claimOptimizationRun(ref,expected,id,now)));
    assert.equal(claims.filter(Boolean).length,1);
    const original = claims[0] ? 'one' : 'two';
    assert.equal(await state.claimOptimizationRun(ref,expected,'successor',now+601000),true);
    await state.releaseOptimizationRun(ref,{...expected,runId:original});
    assert.equal((await ref.get()).get('optimizationRun.runId'),'successor');
    assert.equal(await state.commitOptimizationUpdate(ref,{...expected,runId:original},{status:'error'}),false);
    assert.equal(await state.commitOptimizationUpdate(ref,{...expected,runId:'successor'},{status:'under_review',optimized:true}),true);
    await state.releaseOptimizationRun(ref,{...expected,runId:'successor'});
    assert.equal((await ref.get()).get('optimizationRun'),undefined);
  });

  await check('R59', 'The approval audit records the content actually committed after a concurrent edit', async () => {
    const uid = 'pass5-current-audit';
    await users.doc(uid).set(base(uid));
    await videos.doc(uid).set({uid,status:'under_review',optimized:true,caption:'Old caption'});
    await duringFirstTransaction(()=>videos.doc(uid).update({caption:'Current caption'}),
      ()=>content.adminSetVideoStatus.run(request('audit-admin',{videoId:uid,status:'approved'},true)));
    const audit = await db.collection('videoModerationDecisions').doc(uid).get();
    assert.equal(audit.get('title'),'Current caption');
    assert.equal(audit.get('decision'),'approved');
    assert.equal((await videos.doc(uid).get()).get('status'),'ready');
  });
  await check('R60', 'Club enrollment rechecks revocation before committing the player and its declaration', async () => {
    const clubUid = 'pass6-revoked';
    const email = 'pass6-revoked-player@example.invalid';
    await seedClub(clubUid);
    await duringFirstTransaction(()=>users.doc(clubUid).update({clubEnrollment:null}),
      ()=>assert.rejects(links.enrollClubPlayer.run(request(clubUid,{email,nom:'New player',birthDate:'2000-01-01'})),e=>e.code==='failed-precondition'));
    assert.equal((await clubLinks.where('clubUid','==',clubUid).get()).empty,true);
    assert.equal(authUsers.has(email),false);
  });

  await check('R61', 'A declaration-write failure leaves no orphan player and sends no invitation', async () => {
    const clubUid = 'pass6-atomic-club';
    const emailAddress = 'pass6-atomic-player@example.invalid';
    await seedClub(clubUid);
    const prototype = Object.getPrototypeOf(clubLinks.doc());
    const set = prototype.set;
    const transact = db.runTransaction;
    const fails = ref => ref.parent.path==='player_club_links';
    const referenceStub = mock.method(prototype,'set',function(...args){
      if (fails(this)) throw new Error('Simulated declaration failure');
      return set.apply(this,args);
    });
    const transactionStub = mock.method(db,'runTransaction',function(callback,...options){
      return transact.call(this,async tx=>{
        const set = tx.set;
        tx.set = function(ref,...args){ if (fails(ref)) throw new Error('Simulated declaration failure'); return set.call(this,ref,...args); };
        return callback(tx);
      },...options);
    });
    let invites = 0;
    const emailStub = mock.method(email,'sendAccountInviteEmail',async()=>{invites++;return {sent:true};});
    try {
      await assert.rejects(links.enrollClubPlayer.run(request(clubUid,{email:emailAddress,nom:'New atomic player',birthDate:'2000-01-01'})));
      assert.equal(invites,0);
      assert.equal(authUsers.has(emailAddress),false);
      assert.equal((await users.where('nom','==','New atomic player').get()).empty,true);
    } finally { referenceStub.mock.restore(); transactionStub.mock.restore(); emailStub.mock.restore(); }
  });

  await check('R62', 'Administrative deletion queues a failed Auth removal and reports the remaining finalization', async () => {
    const uid = 'pass6-auth-pending';
    const emailAddress = `${uid}@example.invalid`;
    const record = {uid,email:emailAddress,emailVerified:true,disabled:false,customClaims:{}};
    authUsers.set(emailAddress,record);
    await users.doc(uid).set(base(uid));
    const getStub = mock.method(auth,'getUser',async()=>record);
    const deleteStub = mock.method(auth,'deleteUser',async()=>{throw new Error('Simulated Auth outage');});
    try {
      const result = await accounts.deleteManagedAccount.run(request('audit-admin',{uid},true));
      assert.equal(result.success,true);
      assert.equal(result.data.authDeleted,false);
      assert.equal((await users.doc(uid).get()).exists,false);
      assert.equal((await db.collection('account_deletion_pending').doc(uid).get()).exists,true);
    } finally { getStub.mock.restore(); deleteStub.mock.restore(); }
  });

  await check('R63', 'A deletion retry cannot erase the identity of a profile restored since the request', async () => {
    const uid = 'pass6-restored';
    const emailAddress = `${uid}@example.invalid`;
    authUsers.set(emailAddress,{uid,email:emailAddress,emailVerified:true});
    await users.doc(uid).set(base(uid));
    await db.collection('account_deletion_pending').doc(uid).set({createdAt:new Date(),lastErrorAt:new Date()});
    await cleanup.retryPendingAccountDeletions.run({});
    assert.equal(authUsers.has(emailAddress),true);
    assert.equal((await users.doc(uid).get()).exists,true);
  });

  await check('R64', 'An Auth identity queued for deletion cannot be reprovisioned into an apparently active profile', async () => {
    const uid = 'pass6-doomed-identity';
    const emailAddress = `${uid}@example.invalid`;
    authUsers.set(emailAddress,{uid,email:emailAddress,displayName:uid,emailVerified:true,disabled:false,customClaims:{}});
    await db.collection('account_deletion_pending').doc(uid).set({createdAt:new Date(),lastErrorAt:new Date()});
    await assert.rejects(managed.provisionManagedAccount.run(request('audit-admin',{email:emailAddress,nom:uid,role:'fan'},true)),e=>e.code==='failed-precondition');
    assert.equal((await users.doc(uid).get()).exists,false);
  });
  await check('R65', 'Completed Auth deletion fences a stale provisioning snapshot and leaves the retry query', async () => {
    const uid = 'pass6-completed-fence';
    const emailAddress = `${uid}@example.invalid`;
    authUsers.set(emailAddress,{uid,email:emailAddress,displayName:uid,emailVerified:true,disabled:false,customClaims:{}});
    const {deleteAccountAuthOrQueue} = require('../../functions/lib/account_auth_deletion.js');
    await duringFirstTransaction(()=>deleteAccountAuthOrQueue(uid),
      ()=>assert.rejects(managed.provisionManagedAccount.run(request('audit-admin',{email:emailAddress,nom:uid,role:'fan'},true)),e=>e.code==='failed-precondition'));
    assert.equal((await users.doc(uid).get()).exists,false);
    const marker = await db.collection('account_deletion_pending').doc(uid).get();
    assert.equal(marker.get('state'),'completed');
    assert.equal(marker.get('lastErrorAt'),undefined);
    assert.equal(authUsers.has(emailAddress),false);
  });
  await check('R66', 'The invitation is sent only after both the new player and club declaration are committed', async () => {
    const clubUid = 'pass6-invited-club';
    const emailAddress = 'pass6-invited-player@example.invalid';
    await seedClub(clubUid);
    const stub = mock.method(email,'sendAccountInviteEmail',async input=>{
      const player = authUsers.get(input.to);
      assert.ok(player);
      assert.equal((await users.doc(player.uid).get()).exists,true);
      const declarations = await clubLinks.where('playerUid','==',player.uid).get();
      assert.equal(declarations.size,1);
      assert.equal(declarations.docs[0].get('status'),'declared');
      return {sent:true};
    });
    try {
      const result = await links.enrollClubPlayer.run(request(clubUid,{email:emailAddress,nom:'Invited player',birthDate:'2000-01-01'}));
      assert.equal(result.data.inviteEmailSent,true);
      assert.equal(result.data.passwordSetupLink,undefined);
      assert.match(result.message,/invitation est partie/);
    } finally { stub.mock.restore(); }
  });

  await check('R67', 'Self-service deletion preserves recent-login enforcement and accepts an already missing Auth identity', async () => {
    const uid = 'pass6-own-deletion';
    await users.doc(uid).set(base(uid,'fan'));
    const {deleteOwnAccount} = require('../../functions/lib/account_deletion_actions.js');
    const expired = request(uid,{});
    expired.auth.token.auth_time = Math.floor(Date.now()/1000)-21*60;
    await assert.rejects(deleteOwnAccount.run(expired),e=>e.code==='failed-precondition');
    assert.equal((await users.doc(uid).get()).exists,true);
    const fresh = request(uid,{});
    fresh.auth.token.auth_time = Math.floor(Date.now()/1000);
    const result = await deleteOwnAccount.run(fresh);
    assert.equal(result.data.authDeleted,true);
    assert.equal((await users.doc(uid).get()).exists,false);
    assert.equal((await db.collection('account_deletion_pending').doc(uid).get()).get('state'),'completed');
  });
  await check('verified-invite', 'Provisioning activates the profile and issues only the password link', async () => {
    const address = 'verified-invite@example.invalid';
    const verification = mock.method(auth, 'generateEmailVerificationLink', async () => {
      throw new Error('Unexpected verification link');
    });
    try {
      const result = await managed.provisionManagedAccount.run(request('audit-admin', {
        email: address, nom: 'Invitation test', role: 'fan',
      }, true));
      assert.equal(result.success, true);
      assert.equal(authUsers.get(address).emailVerified, true);
      const profile = await users.doc(result.data.uid).get();
      assert.equal(profile.get('estActif'), true);
      assert.equal(profile.get('followersList'), undefined);
      assert.equal(profile.get('followingsList'), undefined);
      assert.equal(result.data.emailVerificationLink, null);
      assert.equal(verification.mock.callCount(), 0);
      assert.ok(result.data.passwordSetupLink);
      assert.equal(result.data.inviteEmailSent, false);
      assert.equal(result.data.inviteEmailReason, 'audit_no_delivery');
    } finally { verification.mock.restore(); }
  });
  await check('R68', 'An activation-link outage reports the committed club declaration without claiming invitation delivery', async () => {
    const clubUid = 'pass6-link-outage';
    await seedClub(clubUid);
    const linkStub = mock.method(auth,'generatePasswordResetLink',async()=>{throw new Error('Simulated activation service outage');});
    let sent = 0;
    const emailStub = mock.method(email,'sendAccountInviteEmail',async()=>{sent++;return {sent:true};});
    try {
      const result = await links.enrollClubPlayer.run(request(clubUid,{email:'pass6-link-outage@example.invalid',nom:'Committed player',birthDate:'2000-01-01'}));
      assert.equal(result.success,true);
      assert.equal(result.data.inviteEmailSent,false);
      assert.equal(result.data.inviteEmailReason,'activation_link_unavailable');
      assert.equal((await users.doc(result.data.uid).get()).exists,true);
      assert.equal((await clubLinks.doc(result.data.linkId).get()).get('playerUid'),result.data.uid);
      assert.match(result.message,/Contactez Adfoot/);
      assert.doesNotMatch(result.message,/invitation est partie/);
      assert.equal(sent,0);
    } finally { linkStub.mock.restore(); emailStub.mock.restore(); }
  });
  await check('R69', 'A new player is verified at creation and never requires a second Auth write', async () => {
    const address = 'atomic-auth@example.invalid';
    const update = mock.method(auth, 'updateUser', async () => { throw new Error('Auth update unavailable'); });
    try {
      const form = request('audit-club', {email: address, nom: 'Atomic player', birthDate: '2000-01-01'});
      const result = await links.enrollClubPlayer.run(form);
      assert.equal(authUsers.get(address).emailVerified, true);
      assert.equal((await users.doc(result.data.uid).get()).get('estActif'), true);
      assert.equal(update.mock.callCount(), 0);
      assert.equal((await db.collection('account_deletion_pending').doc(result.data.uid).get()).exists, false);
      await assert.rejects(links.enrollClubPlayer.run(form), e => e.code === 'already-exists');
      assert.equal((await clubLinks.where('playerUid', '==', result.data.uid).get()).size, 1);
    } finally { update.mock.restore(); }
  });

  await check('R70', 'A lost Auth creation acknowledgement is cleaned up and the same declaration can finish', async () => {
    const address = 'auth-interruption@example.invalid';
    const form = request('audit-club', {email: address, nom: 'Retry player', birthDate: '2000-01-01'});
    const create = mock.method(auth, 'createUser', async data => {
      authUsers.set(address, {...data, metadata: {creationTime: new Date().toUTCString()}, customClaims: null});
      throw new Error('Interrupted Auth response');
    });
    try {
      await assert.rejects(links.enrollClubPlayer.run(form), /Interrupted Auth response/);
    } finally { create.mock.restore(); }
    const uid = authUsers.get(address).uid;
    const rollback = db.collection('account_deletion_pending').doc(uid);
    const {processPendingAuthDeletion} = require('../../functions/lib/account_auth_deletion.js');
    assert.equal(await processPendingAuthDeletion(uid), false);
    assert.equal((await rollback.get()).get('state'), 'provisioning');
    assert.equal((await users.doc(uid).get()).exists, false);
    await rollback.update({provisioningExpiresAt: new Date(0)});
    await cleanup.retryPendingAccountDeletions.run({});
    assert.equal((await rollback.get()).get('state'), 'completed');
    assert.equal(authUsers.has(address), false);
    const result = await links.enrollClubPlayer.run(form);
    assert.equal((await clubLinks.doc(result.data.linkId).get()).get('playerUid'), result.data.uid);
  });

  await check('R71', 'A committed minor declaration defers the invite until guardian consent and any pending media purge complete', async () => {
    const address = 'media-recovery@example.invalid';
    const send = mock.method(email, 'sendAccountInviteEmail', async () => ({sent: true}));
    const identity = mock.method(auth, 'getUser', async () => authUsers.get(address));
    try {
      const result = await links.enrollClubPlayer.run(request('audit-club', {
        email: address, nom: 'Media recovery', birthDate: '2011-01-01',
      }));
      const {uid, linkId} = result.data;
      assert.equal(result.success, true);
      assert.equal(result.data.inviteEmailReason, 'guardian_consent_pending');
      assert.equal(result.data.inviteEmailSent, false);
      assert.equal(result.data.passwordSetupLink, undefined);
      assert.equal(send.mock.callCount(), 0);
      assert.notEqual((await users.doc(uid).get()).get('minorMediaPurgePending'), true);
      // Simulate an existing minor account with a pending media purge (e.g. after consent withdrawal / reprovisioning).
      await users.doc(uid).update({minorMediaPurgePending: true});
      const resend = request('audit-admin', {uid}, true);
      const bucket = storage.bucket();
      const unavailable = mock.method(Object.getPrototypeOf(bucket), 'getFiles', async () => { throw new Error('Still unavailable'); });
      try {
        await assert.rejects(accounts.resendManagedAccountInvite.run(resend), e => e.code === 'failed-precondition');
        assert.equal(send.mock.callCount(), 0);
        assert.equal((await users.doc(uid).get()).get('minorMediaPurgePending'), true);
      } finally { unavailable.mock.restore(); }
      await assert.rejects(accounts.resendManagedAccountInvite.run(resend), e => e.code === 'failed-precondition');
      await accounts.updateManagedAccountProfile.run(request('audit-admin', {uid, patch: {
        guardianConsent: {guardianName:'Parent', relationship:'parent', method:'oral_confirmation', confirmed:true, mediaAllowed:false},
      }}, true));
      await accounts.enableManagedAccountAuth.run(resend);
      const resumed = await accounts.resendManagedAccountInvite.run(resend);
      assert.equal(resumed.data.inviteEmailSent, true);
      assert.equal(send.mock.callCount(), 1);
      const profile = await users.doc(uid).get();
      assert.equal(profile.get('minorMediaPurgePending'), false);
      assert.equal(profile.get('minorMediaConsentApproved'), false);
      assert.equal(profile.get('minorProfileApproved'), true);
      assert.deepEqual((await clubLinks.where('playerUid', '==', uid).get()).docs.map(d => d.id), [linkId]);
    } finally { identity.mock.restore(); send.mock.restore(); }
  });

  await check('R72', 'A legacy unverified account receives the verification and password steps in both mail formats', async () => {
    const uid = 'legacy-activation';
    const address = 'legacy-activation@example.invalid';
    const record = {uid, email: address, emailVerified: false, customClaims: {}};
    await users.doc(uid).set(base(uid, 'joueur', {createdByAdmin: true}));
    const identity = mock.method(auth, 'getUser', async () => record);
    const verify = mock.method(auth, 'generateEmailVerificationLink', async () =>
      'https://example.invalid/?mode=verifyEmail&oobCode=AUDIT_VERIFY');
    const send = mock.method(email, 'sendAccountInviteEmail', async input => {
      const message = email.buildInviteEmail(input);
      for (const part of [message.text, message.html]) {
        assert.ok(part.includes('AUDIT_VERIFY') && part.includes('AUDIT_SECRET'));
        assert.ok(part.indexOf('AUDIT_VERIFY') < part.indexOf('AUDIT_SECRET'));
      }
      return {sent: true};
    });
    try {
      const result = await accounts.resendManagedAccountInvite.run(request('audit-admin', {uid}, true));
      assert.ok(result.data.emailVerificationLink);
      assert.equal(result.data.inviteEmailSent, true);
      assert.equal(send.mock.callCount(), 1);
    } finally { send.mock.restore(); verify.mock.restore(); identity.mock.restore(); }
  });
  await check('R73', 'An abandoned reservation cannot delete a historical identity with no profile', async () => {
    const {reserveClubPlayerUid} = require('../../functions/lib/account_auth_deletion.js');
    const address = 'historical-identity@example.invalid';
    const uid = await reserveClubPlayerUid(address);
    authUsers.set(address, {uid, email: address, metadata: {creationTime: new Date(0).toUTCString()}});
    const reservation = db.collection('account_deletion_pending').doc(uid);
    await reservation.update({provisioningExpiresAt: new Date(0)});
    await cleanup.retryPendingAccountDeletions.run({});
    assert.equal(authUsers.get(address).uid, uid);
    assert.equal((await reservation.get()).exists, false);
  });
  await check('R74', 'Two reviewers of the same pending proof cannot both commit a decision', async () => {
    await Promise.all(['one', 'two', 'stale'].map(id => users.doc(id).set(base(id, 'admin'))));
    const uid = 'joint-proof-review';
    const path = `identityDocuments/${uid}/contractProofs/contract_9843.pdf`;
    const fileUrl = `gs://${storage.bucket().name}/${path}`;
    await users.doc(uid).set(base(uid));
    await env.withSecurityRulesDisabled(ctx =>
      uploadBytes(ref(ctx.storage('gs://' + storage.bucket().name), path), new Uint8Array([1]), {contentType:'application/pdf'}));
    await proofs.submitContractStatusProof.run(request(uid, {fileUrl}));
    const review = (operator, fields) => proofs.reviewContractStatusProof.run(request(operator, {
      uid, expectedFileUrl: fileUrl, ...fields,
    }, true));
    const results = await Promise.allSettled([
      review('one', {expectedStatus:'pending', status:'approved', contractStatus:'free'}),
      review('two', {status:'rejected'}),
    ]);
    assert.equal(results.filter(r => r.status === 'fulfilled').length, 1);
    assert.equal(results.find(r => r.status === 'rejected').reason.code, 'failed-precondition');
    const proof = (await users.doc(uid).get()).get('contractStatusProof');
    assert.equal(proof.reviewRevision, 1);
    assert.equal(proof.reviewedBy, results[0].status === 'fulfilled' ? 'one' : 'two');
    await assert.rejects(review('stale', {
      expectedStatus: proof.status, expectedReviewRevision: 0, status:'rejected',
    }), e => e.code === 'failed-precondition');
    assert.equal((await users.doc(uid).get()).get('contractStatusProof.reviewedBy'), proof.reviewedBy);
  });
  await check('R76', 'Finalized proof survives a restart and repeated events preserve submitted evidence', async () => {
    const uid = 'draft-recovery';
    const bucket = storage.bucket();
    const path = `identityDocuments/${uid}/contractProofs/contract_76.pdf`;
    const fileUrl = `gs://${bucket.name}/${path}`;
    await users.doc(uid).set(base(uid));
    await bucket.file(path).save('pdf');
    const created = new Date();
    await proofs.trackContractProofDraft(bucket.name,path,created);
    const tasks = db.collection('contract_proof_purges').where('fileUrl','==',fileUrl);
    const [draft] = (await tasks.get()).docs;
    assert.equal(draft.get('purgeAfter').toMillis(),created.getTime()+7*86400000);
    await proofs.submitContractStatusProof.run(request(uid,{fileUrl}));
    await proofs.trackContractProofDraft(bucket.name,path,created);
    assert.equal((await tasks.get()).empty,true);
    const abandoned = path.replace('76.pdf','77.pdf');
    await bucket.file(abandoned).save('pdf');
    await proofs.trackContractProofDraft(bucket.name,abandoned,new Date(0));
    await proofs.purgeExpiredContractProofs.run({});
    const failing = path.replace('76.pdf','78.pdf');
    await bucket.file(failing).save('pdf');
    await proofs.trackContractProofDraft(bucket.name,failing,new Date(0));
    const failure = mock.method(Object.getPrototypeOf(bucket.file(failing)), 'delete', async () => {
      throw new Error('Temporary storage failure');
    });
    try {
      await assert.rejects(proofs.purgeExpiredContractProofs.run({}), /retention tasks failed/);
    } finally { failure.mock.restore(); }
    await proofs.purgeExpiredContractProofs.run({});
    assert.equal((await bucket.file(failing).exists())[0],false);
    assert.equal((await bucket.file(abandoned).exists())[0],false);
    assert.equal((await bucket.file(path).exists())[0],true);
  });
  await check('R75', 'A public video share offers its own iPhone link and retains the Android intent', async () => {
    const uid = 'adult-share-platforms';
    const id = 'share-platforms';
    await users.doc(uid).set(base(uid));
    await videos.doc(id).set({uid, status:'ready', publicFeedVisible:true});
    const response = {
      status(code) { this.code=code; return this; }, set() { return this; },
      send(html) { this.body=html; return this; },
    };
    await videoSharePage({method:'GET', path:'/v/'+id, get:() => null}, response);
    assert.equal(response.code, 200);
    assert.ok(response.body.includes('app-id=6811051563, app-argument=https://adfoot.org/v/'+id));
    assert.ok(response.body.includes('href="https://apps.apple.com/app/adfoot/id6811051563"'));
    assert.ok(response.body.includes('href="intent://'));
  });
  await check('R77', 'Upload callables reject path-injected sessionId values', async () => {
    const uid = 'r77-player';
    await users.doc(uid).set(base(uid));
    for (const badId of ['a/b/victim-vid', '../escape-id', 'bad id']) {
      await assert.rejects(
        uploads.createUploadSession.run(request(uid, {
          sessionId: badId, contentType: 'video/mp4', fileSizeBytes: 1024,
        })),
        (err) => err.code === 'invalid-argument',
      );
      await assert.rejects(
        uploads.requestThumbnailUploadUrl.run(request(uid, {
          sessionId: badId, hash: 'a'.repeat(32), size: 1024, contentType: 'image/jpeg',
        })),
        (err) => err.code === 'invalid-argument',
      );
      await assert.rejects(
        uploads.finalizeUpload.run(request(uid, {sessionId: badId})),
        (err) => err.code === 'invalid-argument',
      );
    }
  });
  await check('R78', 'profileVerificationStatus=verified enforces minor guards and football edits invalidate badge', async () => {
    const minorUid = 'r78-minor';
    await users.doc(minorUid).set(base(minorUid, 'joueur', {
      createdByAdmin: true,
      isMinorProfile: true, team: 'AS Test',
    }));
    await assert.rejects(
      accounts.updateManagedAccountProfile.run(request('audit-admin', {
        uid: minorUid,
        patch: {profileVerificationStatus: 'verified'},
      }, true)),
      (err) => err.code === 'failed-precondition',
    );
    const adultUid = 'r78-adult';
    await users.doc(adultUid).set(base(adultUid, 'joueur', {
      createdByAdmin: true,
      team: 'AS Test',
      profileVerified: true,
      profileVerificationStatus: 'verified',
      positionCodes: ['GK'],
    }));
    await accounts.updateManagedAccountProfile.run(request('audit-admin', {
      uid: adultUid,
      patch: {positionCodes: ['ST']},
    }, true));
    const after = (await users.doc(adultUid).get()).data();
    assert.equal(after.profileVerified, false);
    assert.equal(after.profileVerificationStatus, 'pending');
  });
  await check('R79', 'Creating a brand-new minor player does not trigger minorMediaPurgePending', async () => {
    const res = await managed.provisionManagedAccount.run(request('audit-admin', {
      email: 'r79-brand-new-minor@example.invalid',
      nom: 'Nouveau Mineur',
      role: 'joueur',
      birthDate: '2010-05-10',
    }, true));
    assert.equal(res.data.inviteEmailReason, 'guardian_consent_pending');
    const docData = (await users.doc(res.data.uid).get()).data();
    assert.notEqual(docData.minorMediaPurgePending, true);
    assert.equal(docData.authDisabled, true);
  });
  await check('R80', 'requestThumbnailUploadUrl and createUploadSession reject finalized or moderated videos', async () => {
    const uid = 'r80-player';
    await users.doc(uid).set(base(uid));
    const liveId = 'r80_live_video';
    await videos.doc(liveId).set({
      uid, status: 'ready', moderationStatus: 'approved', isPublic: true, optimized: true,
      finalizedAt: new Date(),
    });
    await assert.rejects(
      uploads.requestThumbnailUploadUrl.run(request(uid, {
        sessionId: liveId, hash: 'b'.repeat(32), size: 512, contentType: 'image/jpeg',
      })),
      (err) => err.code === 'failed-precondition',
    );
    await assert.rejects(
      uploads.createUploadSession.run(request(uid, {
        sessionId: liveId, contentType: 'video/mp4', fileSizeBytes: 1024,
      })),
      (err) => err.code === 'failed-precondition',
    );
    const hiddenId = 'r80_hidden_video';
    await videos.doc(hiddenId).set({
      uid, status: 'hidden', moderationStatus: 'hidden', optimized: true,
    });
    await assert.rejects(
      uploads.createUploadSession.run(request(uid, {
        sessionId: hiddenId, contentType: 'video/mp4', fileSizeBytes: 1024,
      })),
      (err) => err.code === 'failed-precondition',
    );
  });
  await check('R81', 'likeVideo/reportVideo/shareVideo enforce ready and minor gates; deleteVideo blocks disabled accounts', async () => {
    const minorUid = 'r81-minor';
    const fanUid = 'r81-fan';
    const disabledUid = 'r81-disabled';
    await users.doc(minorUid).set(base(minorUid, 'joueur', {
      isMinorProfile: true, minorProfileApproved: true, minorMediaConsentApproved: true,
    }));
    await users.doc(fanUid).set(base(fanUid, 'fan'));
    await users.doc(disabledUid).set(base(disabledUid, 'joueur', {authDisabled: true}));
    await videos.doc('r81_minor_vid').set({
      uid: minorUid, status: 'ready', likes: [], reports: [], reportCount: 0, shareCount: 0,
    });
    await videos.doc('r81_pending_vid').set({
      uid: fanUid, status: 'under_review', likes: [], reports: [], reportCount: 0, shareCount: 0,
    });
    await videos.doc('r81_disabled_vid').set({uid: disabledUid, status: 'ready'});
    await assert.rejects(
      actions.likeVideo.run(request(fanUid, {videoId: 'r81_minor_vid'})),
      (err) => err.code === 'permission-denied',
    );
    await assert.rejects(
      actions.reportVideo.run(request(fanUid, {videoId: 'r81_pending_vid'})),
      (err) => err.code === 'failed-precondition',
    );
    await assert.rejects(
      actions.shareVideo.run(request(fanUid, {videoId: 'r81_minor_vid'})),
      (err) => err.code === 'permission-denied',
    );
    await assert.rejects(
      actions.deleteVideo.run(request(disabledUid, {videoId: 'r81_disabled_vid'})),
      (err) => err.code === 'permission-denied',
    );
  });
  await check('R82', 'respondToClubVideo preserves moderation states and videoSharePage credits player subject', async () => {
    const clubUid = 'r82-club';
    const playerUid = 'r82-player';
    await users.doc(clubUid).set(base(clubUid, 'club', {nom: 'Club Secret', profilePublic: false}));
    await users.doc(playerUid).set(base(playerUid, 'joueur', {nom: 'Moussa Vedette'}));
    await videos.doc('r82_hidden').set({
      uid: clubUid, playerUid, playerConsentRequired: true, status: 'hidden', moderationStatus: 'hidden',
    });
    await assert.rejects(
      links.respondToClubVideo.run(request(playerUid, {videoId: 'r82_hidden', accepted: false})),
      (err) => err.code === 'failed-precondition',
    );
    await videos.doc('r82_proc').set({
      uid: clubUid, playerUid, playerConsentRequired: true, status: 'processing', optimized: false,
    });
    await links.respondToClubVideo.run(request(playerUid, {videoId: 'r82_proc', accepted: false}));
    assert.equal((await videos.doc('r82_proc').get()).get('status'), 'processing');
    await videos.doc('r82_share').set({
      uid: clubUid, playerUid, status: 'ready', publicFeedVisible: true,
      playerConsentRequired: true, playerConsentAt: new Date(),
    });
    const res = {
      status(code) { this.code = code; return this; },
      set() { return this; },
      send(html) { this.body = html; return this; },
    };
    await videoSharePage({method: 'GET', path: '/v/r82_share', get: () => null}, res);
    assert.equal(res.code, 200);
    assert.ok(res.body.includes('Moussa Vedette'));
    assert.ok(!res.body.includes('Club Secret'));
  });
  await check('R83', 'Approved contract proof can be revoked after file purge and minor withdrawal purges passport photo', async () => {
    const uid = 'r83-revokable';
    const path = `identityDocuments/${uid}/contractProofs/contract_83.pdf`;
    const fileUrl = `gs://${storage.bucket().name}/${path}`;
    await users.doc(uid).set(base(uid, 'joueur', {
      contractStatus: 'free',
      contractStatusProof: {
        status: 'approved',
        fileUrl,
        approvedContractStatus: 'free',
        reviewRevision: 1,
      },
    }));
    // Storage file was already purged at 24 months: revoking to rejected must succeed.
    await proofs.reviewContractStatusProof.run(request('audit-admin', {
      uid,
      expectedFileUrl: fileUrl,
      expectedStatus: 'approved',
      expectedReviewRevision: 1,
      status: 'rejected',
      note: 'Revoked after expiry',
    }, true));
    assert.equal((await users.doc(uid).get()).get('contractStatusProof.status'), 'rejected');

    const minorUid = 'r83-minor-passport';
    const passportPath = `identityDocuments/${minorUid}/passport_1.jpg`;
    await users.doc(minorUid).set(base(minorUid, 'joueur', {
      isMinorProfile: true,
      minorProfileApproved: true,
      minorMediaConsentApproved: true,
      passportPhotoUrl: `gs://${storage.bucket().name}/${passportPath}`,
    }));
    await storage.bucket().file(passportPath).save('jpg');
    await originalPurgeMinorMedia(minorUid, (await users.doc(minorUid).get()).data());
    assert.equal((await storage.bucket().file(passportPath).exists())[0], false);
  });

  await check('R84', 'listUserFollows queries following collection and unfollow works even when blocked while follow blocks private profiles', async () => {
    const alice = 'r84-alice';
    const bob = 'r84-bob';
    const priv = 'r84-private';
    await users.doc(alice).set(base(alice, 'joueur'));
    await users.doc(bob).set(base(bob, 'joueur'));
    await users.doc(priv).set(base(priv, 'joueur', {profilePublic: false}));
    await projection.syncPublicProfile(alice);
    await projection.syncPublicProfile(bob);

    await follows.followUser.run(request(alice, {targetUserId: bob}));
    const listRes = await follows.listUserFollows.run(request(alice, {uid: alice, listType: 'followings'}));
    assert.equal(listRes.success, true);
    assert.equal(listRes.data.items.some((i) => i.uid === bob), true);

    await assert.rejects(
      follows.followUser.run(request(alice, {targetUserId: priv})),
      (err) => err.code === 'permission-denied',
    );

    // Blocking bob must still allow alice to unfollow bob.
    await db.collection('blocks').doc(`${alice}_${bob}`).set({blockerUid: alice, blockedUid: bob});
    const unfollowRes = await follows.unfollowUser.run(request(alice, {targetUserId: bob}));
    assert.equal(unfollowRes.success, true);
    assert.equal(unfollowRes.data.following, false);
  });

  await check('R85', 'adminDeleteEvent and adminDeleteOffer refuse to delete foreign or streamingUrl Storage objects', async () => {
    const victimPath = 'profilePhotos/r85-victim-keep';
    await storage.bucket().file(victimPath).save('keep-me');
    const bucket = storage.bucket().name;
    const victimUrl = `https://firebasestorage.googleapis.com/v0/b/${bucket}/o/${encodeURIComponent(victimPath)}?alt=media`;

    await db.collection('events').doc('r85-event').set({
      titre: 'Test Event',
      organisateur: {uid: 'audit-club'},
      streamingUrl: victimUrl,
      flyerUrl: victimUrl,
    });
    await content.adminDeleteEvent.run(request('audit-admin', {eventId: 'r85-event'}, true));
    assert.equal((await storage.bucket().file(victimPath).exists())[0], true);

    await db.collection('offres').doc('r85-offer').set({
      titre: 'Test Offer',
      recruteur: {uid: 'audit-club'},
      pieceJointeUrl: victimUrl,
    });
    await content.adminDeleteOffer.run(request('audit-admin', {offerId: 'r85-offer'}, true));
    assert.equal((await storage.bucket().file(victimPath).exists())[0], true);
  });

  await check('R86', 'provisionManagedAccount preserves disabled adult state and deleteOwnAccount blocks disabled accounts', async () => {
    const emailAddr = 'r86-disabled@example.invalid';
    const created = await auth.createUser({email: emailAddr, disabled: true});
    await users.doc(created.uid).set(base(created.uid, 'joueur', {email: emailAddr, authDisabled: true, estActif: false}));
    await managed.provisionManagedAccount.run(request('audit-admin', {
      email: emailAddr, nom: 'R86 Adult', role: 'joueur', birthDate: '1998-05-05',
    }, true));
    assert.equal((await auth.getUser(created.uid)).disabled, true);
    assert.equal((await users.doc(created.uid).get()).get('authDisabled'), true);

    await assert.rejects(
      deletion.deleteOwnAccount.run({
        auth: {uid: created.uid, token: {email_verified: true, auth_time: Math.floor(Date.now() / 1000)}},
        data: {},
      }),
      (err) => err.code === 'permission-denied',
    );
  });

  await check('R87', 'saveUserFcmToken detaches shared device token, clearUserFcmToken deletes it, and sendUserPush blocks minors', async () => {
    const u1 = 'r87-user-1';
    const u2 = 'r87-user-2';
    const minor = 'r87-minor';
    const noMsg = 'r87-nomsg';
    await users.doc(u1).set(base(u1, 'joueur'));
    await users.doc(u2).set(base(u2, 'joueur'));
    await users.doc(minor).set(base(minor, 'joueur', {isMinorProfile: true}));
    await users.doc(noMsg).set(base(noMsg, 'joueur', {allowMessages: false}));

    const sharedToken = 'fcm-shared-device-token-r87-1234567890';
    await actions.saveUserFcmToken.run(request(u1, {token: sharedToken}));
    assert.equal((await db.collection('user_push_tokens').doc(u1).get()).get('token'), sharedToken);

    await actions.saveUserFcmToken.run(request(u2, {token: sharedToken}));
    assert.equal((await db.collection('user_push_tokens').doc(u1).get()).exists, false);
    assert.equal((await db.collection('user_push_tokens').doc(u2).get()).get('token'), sharedToken);

    await actions.clearUserFcmToken.run(request(u2, {token: sharedToken}));
    assert.equal((await db.collection('user_push_tokens').doc(u2).get()).exists, false);

    await db.collection('conversations').doc('r87-conv-minor').set({utilisateurIds: [u1, minor]});
    await db.collection('conversations').doc('r87-conv-minor').collection('messages').doc('m1').set({
      expediteurId: u1, destinataireId: minor, contenu: 'Bonjour', dateEnvoi: new Date(),
    });
    await db.collection('conversations').doc('r87-conv-nomsg').set({utilisateurIds: [u1, noMsg]});
    await db.collection('conversations').doc('r87-conv-nomsg').collection('messages').doc('m2').set({
      expediteurId: u1, destinataireId: noMsg, contenu: 'Bonjour', dateEnvoi: new Date(),
    });

    await assert.rejects(
      actions.sendUserPush.run(request(u1, {
        recipientUid: minor,
        title: 'Hi',
        body: 'Hello',
        contextType: 'message',
        contextData: 'r87-conv-minor',
        messageId: 'm1',
      })),
      (err) => err.code === 'permission-denied',
    );
    const disabledRes = await actions.sendUserPush.run(request(u1, {
      recipientUid: noMsg,
      title: 'Hi',
      body: 'Hello',
      contextType: 'message',
      contextData: 'r87-conv-nomsg',
      messageId: 'm2',
    }));
    assert.equal(disabledRes.code, 'messages_disabled');
  });

  await check('R88', 'updateManagedAccountProfile verifies players with currentClubName only and clears passportPhotoUrl on minor purge', async () => {
    const uid = 'r88-modern-player';
    await users.doc(uid).set(base(uid, 'joueur', {
      nom: 'Amadou Moderne',
      createdByAdmin: true,
      currentClubName: 'Stade Malien',
      profileVerified: false,
      profileVerificationStatus: 'pending',
    }));
    const res = await accounts.updateManagedAccountProfile.run(request('audit-admin', {
      uid,
      patch: {profileVerificationStatus: 'verified'},
    }, true));
    assert.equal(res.success, true);
    assert.equal((await users.doc(uid).get()).get('profileVerified'), true);

    const minorUid = 'r88-minor-update';
    await users.doc(minorUid).set(base(minorUid, 'joueur', {
      nom: 'Jeune Joueur',
      createdByAdmin: true,
      isMinorProfile: true,
      minorProfileApproved: true,
      minorMediaConsentApproved: true,
      passportPhotoUrl: `gs://${storage.bucket().name}/identityDocuments/${minorUid}/passport_1.jpg`,
    }));
    await accounts.updateManagedAccountProfile.run(request('audit-admin', {
      uid: minorUid,
      patch: {
        guardianConsent: {
          guardianName: 'Parent R88',
          relationship: 'parent',
          method: 'written_confirmation',
          evidenceReference: 'DOC-R88',
          confirmed: true,
          mediaAllowed: false,
        },
      },
    }, true));
    assert.equal((await users.doc(minorUid).get()).get('passportPhotoUrl'), undefined);
  });

  await check('R89', 'submitContactIntakeFeedback rejects unknown statuses, minors, and arbitrary client-invented intake ids', async () => {
    const adult = 'r89-adult';
    const other = 'r89-other';
    const minor = 'r89-minor';
    await users.doc(adult).set(base(adult, 'joueur'));
    await users.doc(other).set(base(other, 'recruteur'));
    await users.doc(minor).set(base(minor, 'joueur', {isMinorProfile: true}));
    await db.collection('conversations').doc('r89-conv').set({
      utilisateurIds: [adult, other],
      createdVia: 'guided_first_contact',
    });

    await assert.rejects(
      contactIntakes.submitContactIntakeFeedback.run(request(adult, {
        contactIntakeId: 'r89-intake',
        conversationId: 'r89-conv',
        status: 'not_a_real_status',
      })),
      (err) => err.code === 'invalid-argument',
    );
    await assert.rejects(
      contactIntakes.submitContactIntakeFeedback.run(request(minor, {
        contactIntakeId: 'r89-intake',
        conversationId: 'r89-conv',
        status: 'discussion_started',
      })),
      (err) => err.code === 'permission-denied',
    );
    await assert.rejects(
      contactIntakes.submitContactIntakeFeedback.run(request(adult, {
        contactIntakeId: 'invented-client-id',
        conversationId: 'r89-conv',
        status: 'discussion_started',
      })),
      (err) => err.code === 'not-found',
    );
  });

  await check('R90', 'sendOfferFanout and sendEventFanout reject closed status and firebase.json sets no-store on slashless auth routes', async () => {
    const clubUid = 'r90-club';
    await users.doc(clubUid).set(base(clubUid, 'club'));
    await db.collection('offres').doc('r90-closed-offer').set({
      titre: 'Closed Offer',
      statut: 'fermee',
      recruteur: {uid: clubUid},
    });
    await db.collection('events').doc('r90-closed-event').set({
      titre: 'Closed Event',
      statut: 'ferme',
      organisateur: {uid: clubUid},
    });

    await assert.rejects(
      actions.sendOfferFanout.run(request(clubUid, {
        offerId: 'r90-closed-offer', title: 'Offre', body: 'Contact 76123456',
      })),
      (err) => err.code === 'failed-precondition',
    );
    await assert.rejects(
      actions.sendEventFanout.run(request(clubUid, {
        eventId: 'r90-closed-event', title: 'Event', body: 'Contact mail@example.com',
      })),
      (err) => err.code === 'failed-precondition',
    );

    const firebaseConfig = JSON.parse(readFileSync('firebase.json', 'utf8'));
    const headers = firebaseConfig.hosting?.headers ?? [];
    for (const source of ['/reset', '/verify']) {
      const entry = headers.find((h) => h.source === source);
      assert.ok(entry, `Missing security header entry for ${source}`);
      assert.ok(entry.headers.some((h) => h.key === 'Cache-Control' && h.value.includes('no-store')));
    }
  });
  await check('R92', 'A club-enrolled adult can submit, be approved, lose the badge and submit again', async () => {
    const uid = 'review-cycle-player';
    const address = 'review-cycle@example.invalid';
    authUsers.set(address, {uid, email: address, emailVerified: true, disabled: false});
    const user = users.doc(uid);
    await user.set(base(uid, 'joueur', {createdByAdmin: false, profileSubmissionRequired: true,
      profileSubmittedAt: null, profileVerified: false, profileVerificationStatus: 'unverified', currentClubName: 'FC Test'}));
    const client = env.authenticatedContext(uid, {email_verified:true}).firestore();
    const submit = () => setDoc(doc(client, 'users', uid),
      {profileSubmittedAt: serverTimestamp(), profileVerificationStatus: 'pending'}, {merge:true});
    const decide = (verified) => accounts.updateManagedAccountProfile.run(request('audit-admin', {
      uid, patch: {profileVerified: verified, profileVerificationStatus: verified ? 'verified' : 'unverified'},
    }, true));
    const visible = async () => {
      await projection.syncPublicProfile(uid);
      // A withheld profile is still a document now (see withheldProjection()
      // in functions/src/public_profile_projection.ts) -- what this test
      // actually asks is whether the real, published projection is there.
      return (await db.collection('public_profiles').doc(uid).get())
        .get('profileState') === 'published';
    };
    await submit();
    assert.equal(await visible(), false);
    await decide(true);
    assert.equal(await visible(), true);
    await decide(false);
    assert.equal(await visible(), false);
    await submit();
    assert.equal((await user.get()).get('profileVerificationStatus'), 'pending');
    assert.equal(await visible(), false);
  });
  await check('R93', 'The support inbox uses the ordinary password setup invitation', async () => {
    const uid = 'adfoot-support';
    const address = 'support@adfoot.org';
    authUsers.set(address, {uid, email: address, emailVerified: true, disabled: false});
    await users.doc(uid).set(base(uid, 'fan', {createdByAdmin:false}));
    const result = await accounts.resendManagedAccountInvite.run(request('audit-admin', {uid}, true));
    assert.equal(result.data.uid, uid);
    assert.ok(result.data.passwordSetupLink);
    assert.ok((await users.doc(uid).get()).get('lastInviteAt'));
  });
  await check('R94', 'An admin cannot disable or delete the account that holds mediated messaging', async () => {
    const uid = 'adfoot-support';
    const address = 'support@adfoot.org';
    authUsers.set(address, {uid, email: address, emailVerified: true, disabled: false});
    await users.doc(uid).set(base(uid, 'fan', {createdByAdmin: false}));
    await assert.rejects(
      accounts.disableManagedAccountAuth.run(request('audit-admin', {uid}, true)),
      (error) => {
        assert.equal(error.code, 'failed-precondition');
        return true;
      },
    );
    await assert.rejects(
      accounts.deleteManagedAccount.run(request('audit-admin', {uid}, true)),
      (error) => {
        assert.equal(error.code, 'failed-precondition');
        return true;
      },
    );
    // The account is untouched -- not merely refused with side effects left
    // behind.
    const current = await users.doc(uid).get();
    assert.equal(current.exists, true);
    assert.equal(current.get('authDisabled'), false);
  });
  await check('R95', 'Deleting a managed player also deletes their own declarations', async () => {
    const clubUid = 'pass-managed-solo-club';
    await users.doc(clubUid).set(base(clubUid, 'club', {
      clubEnrollment: {validUntil: future, agreementRef: 'AUDIT', managedPlayerLimit: 5},
    }));
    const declared = await managedPlayers.declareManagedPlayer.run(request(clubUid, {
      nom: 'Joueur solo', birthDate: '1999-01-01',
      declaredFacts: {positionCodes: ['ST'], nationalities: ['ML']},
    }));
    const {managedPlayerUid, declarationId} = declared.data;
    const getStub = mock.method(auth, 'getUser', async () => {
      const error = new Error('no user'); error.code = 'auth/user-not-found'; throw error;
    });
    const deleteStub = mock.method(auth, 'deleteUser', async () => {
      const error = new Error('no user'); error.code = 'auth/user-not-found'; throw error;
    });
    try {
      await accounts.deleteManagedAccount.run(request('audit-admin', {uid: managedPlayerUid}, true));
    } finally { getStub.mock.restore(); deleteStub.mock.restore(); }
    assert.equal((await users.doc(managedPlayerUid).get()).exists, false);
    assert.equal(
      (await db.collection('managed_player_declarations').doc(declarationId).get()).exists,
      false,
      'the deleted managed player declaration must not survive',
    );
  });
  await check('R96', 'Deleting the owning club archives, rather than orphans, its remaining managed players', async () => {
    const clubUid = 'pass-managed-closing-club';
    await users.doc(clubUid).set(base(clubUid, 'club', {
      clubEnrollment: {validUntil: future, agreementRef: 'AUDIT', managedPlayerLimit: 5},
    }));
    const declared = await managedPlayers.declareManagedPlayer.run(request(clubUid, {
      nom: 'Joueur restant', birthDate: '1999-01-01',
      declaredFacts: {positionCodes: ['ST'], nationalities: ['ML']},
    }));
    const {managedPlayerUid, declarationId} = declared.data;
    await videos.doc('pass-managed-closing-video').set({
      uid: managedPlayerUid, playerUid: managedPlayerUid, status: 'ready', publicFeedVisible: true,
    });
    const getStub = mock.method(auth, 'getUser', async () => {
      const error = new Error('no user'); error.code = 'auth/user-not-found'; throw error;
    });
    const deleteStub = mock.method(auth, 'deleteUser', async () => {
      const error = new Error('no user'); error.code = 'auth/user-not-found'; throw error;
    });
    try {
      await accounts.deleteManagedAccount.run(request('audit-admin', {uid: clubUid}, true));
    } finally { getStub.mock.restore(); deleteStub.mock.restore(); }

    const player = await users.doc(managedPlayerUid).get();
    assert.equal(player.exists, true, 'the managed player stays a record after its club closes');
    assert.equal(player.get('managedPlayerArchived'), true);
    assert.equal(player.get('authDisabled'), true);
    assert.equal(player.get('estActif'), false);
    assert.equal(
      (await videos.doc('pass-managed-closing-video').get()).get('publicFeedVisible'),
      false,
    );
    assert.equal(
      (await db.collection('managed_player_declarations').doc(declarationId).get()).exists,
      true,
      'the declaration history itself is kept',
    );
  });
  await check('R97', 'Deleting a stale contact_intake record alone must not take down the shared support conversation with it', async () => {
    const requester = 'pass-intake-shared-requester';
    const target = 'pass-intake-shared-target';
    const supportUid = 'adfoot-support';
    await db.collection('config').doc('messaging').set({mediatedOnly: true, supportUids: [supportUid]});
    try {
      const conversationRef = db.collection('conversations').doc('pass-shared-support-conversation');
      await conversationRef.set({utilisateurIds: [requester, supportUid], createdVia: 'guided_first_contact'});
      await conversationRef.collection('messages').doc('m1').set({
        expediteurId: requester, destinataireId: supportUid, contenu: 'Bonjour', dateEnvoi: new Date(),
      });
      const staleIntakeRef = db.collection('contact_intakes').doc('pass-stale-intake');
      await staleIntakeRef.set({
        requesterUid: requester, targetUid: target, status: 'new', agencyFollowUpStatus: 'closed',
        conversationId: conversationRef.id, contactReason: 'trial', introMessage: 'Vieille demande',
      });

      await contactIntakes.adminDeleteContactIntake.run(
        request('audit-admin', {contactIntakeId: staleIntakeRef.id}, true),
      );

      assert.equal((await staleIntakeRef.get()).exists, false, 'the stale intake record itself must still be removed');
      assert.equal((await conversationRef.get()).exists, true, 'the shared support thread must survive');
      assert.equal(
        (await conversationRef.collection('messages').doc('m1').get()).exists,
        true,
        'messages unrelated to the cleaned-up request must survive',
      );
    } finally {
      await db.collection('config').doc('messaging').delete();
    }
  });
  await check('R98', 'Explicitly deleting a conversation shared with support is refused outright', async () => {
    const requester = 'pass-intake-shared-requester-2';
    const target = 'pass-intake-shared-target-2';
    const supportUid = 'adfoot-support';
    await db.collection('config').doc('messaging').set({mediatedOnly: true, supportUids: [supportUid]});
    try {
      const conversationRef = db.collection('conversations').doc('pass-shared-support-conversation-2');
      await conversationRef.set({utilisateurIds: [requester, supportUid], createdVia: 'guided_first_contact'});
      await conversationRef.collection('messages').doc('m1').set({
        expediteurId: requester, destinataireId: supportUid, contenu: 'Bonjour', dateEnvoi: new Date(),
      });
      const intakeRef = db.collection('contact_intakes').doc('pass-active-intake');
      await intakeRef.set({
        requesterUid: requester, targetUid: target, status: 'new', agencyFollowUpStatus: 'new',
        conversationId: conversationRef.id, contactReason: 'trial', introMessage: 'Demande active',
      });

      await assert.rejects(
        contactIntakes.adminDeleteContactIntakeConversation.run(
          request('audit-admin', {contactIntakeId: intakeRef.id}, true),
        ),
        (error) => {
          assert.equal(error.code, 'failed-precondition');
          return true;
        },
      );

      assert.equal((await conversationRef.get()).exists, true, 'refused: the conversation must be untouched');
      assert.equal((await conversationRef.collection('messages').doc('m1').get()).exists, true);
      assert.equal((await intakeRef.get()).exists, true, 'the intake record itself is untouched by the refused action');
    } finally {
      await db.collection('config').doc('messaging').delete();
    }
  });
  await check('R99', 'Approving a managed player\'s declaration is refused once the structure has already archived them', async () => {
    const clubUid = 'pass-managed-archived-race-club';
    await users.doc(clubUid).set(base(clubUid, 'club', {
      clubEnrollment: {validUntil: future, agreementRef: 'AUDIT', managedPlayerLimit: 5},
    }));
    const declared = await managedPlayers.declareManagedPlayer.run(request(clubUid, {
      nom: 'Joueur archive avant examen', birthDate: '2010-01-01',
      declaredFacts: {positionCodes: ['ST'], nationalities: ['ML']},
    }));
    const {managedPlayerUid, declarationId} = declared.data;
    const playerBefore = await users.doc(managedPlayerUid).get();
    assert.equal(playerBefore.get('isMinorProfile'), true, 'fixture must be a minor to exercise the reactivation path');

    // The structure stops managing the player while admin review is still
    // pending -- archiveManagedPlayer mirrors onto the latest declaration
    // and withdraws the pending declaration.
    await managedPlayers.archiveManagedPlayer.run(request(clubUid, {playerUid: managedPlayerUid}));
    assert.equal(
      (await db.collection('managed_player_declarations').doc(declarationId).get()).get('status'),
      'withdrawn',
      'archiving must withdraw a pending declaration',
    );

    const reviewArchivedDeclaration = () => assert.rejects(
      managedPlayers.reviewManagedPlayerDeclaration.run(request('audit-admin', {
        declarationId,
        decision: 'approve',
        guardianConsent: {
          guardianName: 'Parent Audit', relationship: 'parent', method: 'oral_confirmation',
          mediaAllowed: true, confirmed: true,
        },
      }, true)),
      (error) => {
        assert.equal(error.code, 'failed-precondition');
        return true;
      },
    );
    await reviewArchivedDeclaration();
    await db.collection('managed_player_declarations').doc(declarationId).update({status: 'pending_review'});
    await reviewArchivedDeclaration();

    const playerAfter = await users.doc(managedPlayerUid).get();
    assert.equal(playerAfter.get('authDisabled'), true, 'a refused approval must not reactivate the archived player');
    assert.equal(playerAfter.get('estActif'), false);
    assert.equal(playerAfter.get('minorProfileApproved'), false, 'a refused approval must not grant guardian consent either');
  });

  await check('R100', 'Private event registration, scoped reads, selection, closing date and account erasure', async () => {
    const {migrateOpportunity, opportunityParticipation} = require('../../functions/lib/opportunity_participation.js');
    await db.doc('config/opportunity_privacy').set({enabled: true});
    const owner = 'r100-club', alice = 'r100-alice', bob = 'r100-bob';
    await users.doc(owner).set(base(owner, 'club'));
    for (const id of [alice, bob]) await users.doc(id).set(base(id));
    const event = db.collection('events').doc('r100');
    await event.set({organisateur: {uid: owner}, statut: 'ouvert', estPublic: true, capaciteMax: 2,
      dateFin: future, participants: [{uid: alice, nom: 'Alice'}], viewedBy: [alice], views: 1});
    await migrateOpportunity(event, 'events');
    const call = (uid, action, extra = {}, admin = false) => opportunityParticipation.run(request(uid, {
      kind: 'events', ids: [event.id], action, ...extra,
    }, admin));
    assert.equal((await event.get()).get('participants'), undefined);
    assert.equal((await event.get()).get('viewedBy'), undefined);
    assert.deepEqual((await call(bob, 'read'))[event.id], []);
    const relations = event.collection('participation_state').doc('relations');
    const original = (await relations.get()).data();
    await relations.update({parentCreatedAt: new Date(0)});
    await assert.rejects(call(owner, 'read'), {code: 'failed-precondition'});
    const other = db.doc('events/r100-other');
    await other.set({organisateur: {uid: owner}, statut: 'ouvert', participants: [{uid: alice}]});
    await migrateOpportunity(other, 'events');
    const mixed = await call(owner, 'read', {ids: [event.id, other.id], allowPartial: true});
    assert.equal(mixed[event.id], null);
    assert.equal(mixed[other.id][0].uid, alice);
    await assert.rejects(call(bob, 'join'), {code: 'failed-precondition'});
    await assert.rejects(call(bob, 'view'), {code: 'failed-precondition'});
    assert.equal((await event.get()).get('participantCount'), 1);
    assert.deepEqual((await relations.get()).get('members'), original.members);
    await relations.set(original);
    await relations.update({members: [{...original.members[0], email: 'private@example.invalid'}]});
    assert.deepEqual((await call(owner, 'read'))[event.id], original.members);
    await event.update({participantCount: 2});
    const mismatch = await call(owner, 'read', {ids: [event.id, other.id], allowPartial: true});
    assert.equal(mismatch[event.id], null);
    assert.equal(mismatch[other.id][0].uid, alice);
    await assert.rejects(call(bob, 'join'), {code: 'failed-precondition'});
    await relations.update({members: [...original.members, ...original.members]});
    await assert.rejects(call(owner, 'read'), {code: 'failed-precondition'});
    await event.update({participantCount: 1});
    await relations.set(original);
    await users.doc(owner).update({accountErasurePending: true});
    await assert.rejects(call(bob, 'join'), {code: 'failed-precondition'});
    await users.doc(owner).update({accountErasurePending: false});
    await call(bob, 'join');
    await call(bob, 'join');
    await Promise.all([call(bob, 'view'), call(bob, 'view')]);
    await call(alice, 'view');
    const created = (await event.get()).createTime;
    const viewers = event.collection('participation_views').doc(created.seconds + '_' + created.nanoseconds).collection('viewers');
    assert.equal((await viewers.doc(bob).get()).exists, true);
    assert.equal((await viewers.doc(alice).get()).exists, false);
    assert.equal((await event.get()).get('views'), 2);
    assert.equal((await event.get()).get('participantCount'), 2);
    assert.equal((await call(bob, 'read'))[event.id].length, 1);
    assert.equal((await call(owner, 'read'))[event.id].length, 2);
    assert.equal((await call('audit-admin', 'read', {}, true))[event.id].length, 2);
    await call(bob, 'leave');
    await event.update({estPublic: false});
    await call(owner, 'select', {participantUid: bob});
    await users.doc(bob).update({authDisabled: true});
    await call(owner, 'unselect', {participantUid: bob});
    assert.equal((await event.get()).get('participantCount'), 1);
    await users.doc(bob).update({authDisabled: false});
    await event.update({estPublic: true, capaciteMax: null, maxParticipants: '1'});
    await assert.rejects(call(bob, 'join'), {code: 'failed-precondition'});
    await event.update({maxParticipants: 'invalid'});
    await assert.rejects(call(bob, 'join'), {code: 'failed-precondition'});
    await event.update({maxParticipants: '2'});
    await call(bob, 'join');
    await call(bob, 'leave');
    await event.update({estPublic: true, dateFin: new Date(0)});
    await assert.rejects(call(bob, 'join'), {code: 'failed-precondition'});
    const batch = db.batch();
    for (let i = 0; i < 101; i++) batch.set(db.collection('offres').doc('r100-' + String(i).padStart(3, '0')),
      {recruteur: {uid: owner}, candidats: [{uid: alice}, {uid: bob}], viewedBy: [alice, bob]});
    await batch.commit();
    const owned = db.collection('offres').doc('r100-owned');
    const ownAttachment = 'offerAttachments/' + owned.id + '/brief.pdf';
    await owned.set({recruteur: {uid: alice}, candidats: [{uid: bob}]});
    await migrateOpportunity(owned, 'offres');
    await storage.bucket().file(ownAttachment).save(Buffer.from('r100'));
    await accounts.purgeAccountData(alice);
    assert.equal((await owned.get()).exists, false);
    assert.equal((await owned.collection('participation_state').doc('relations').get()).exists, false);
    assert.equal((await storage.bucket().file(ownAttachment).exists())[0], false);
    const last = await db.collection('offres').doc('r100-100').get();
    assert.deepEqual(last.get('candidats'), [{uid: bob}]);
    assert.deepEqual(last.get('viewedBy'), [bob]);
    const state = await event.collection('participation_state').doc('relations').get();
    assert.deepEqual(state.get('members'), []);
    assert.deepEqual(state.get('viewedBy'), []);
    assert.equal((await viewers.doc(bob).get()).exists, true);
    const single = db.doc('events/r100-single');
    await single.set({organisateur:{uid:owner}, statut:'ouvert', capaciteMax:1, participants:[]});
    await migrateOpportunity(single, 'events');
    const otherPlayer = 'r100-other-player';
    await users.doc(otherPlayer).set(base(otherPlayer));
    const raced = await Promise.allSettled([bob, otherPlayer].map((id) => call(id, 'join', {ids:[single.id]})));
    assert.equal(raced.filter((outcome) => outcome.status === 'fulfilled').length, 1);
    assert.equal((await single.get()).get('participantCount'), 1);
    await accounts.purgeAccountData(bob);
    assert.equal((await viewers.doc(bob).get()).exists, false);
    const removed = await event.get();
    await event.delete();
    const {cleanupEventRelations} = require('../../functions/lib/opportunity_participation.js');
    await cleanupEventRelations.run({data: removed});
    assert.equal((await relations.get()).exists, false);
    assert.equal(removed.get('participantCount'), 0);
    await db.doc('config/opportunity_privacy').delete();
  });
  await check('R101', 'Token rotation, account switching and sign-out preserve the other installation', async () => {
    const u = 'r101-owner', other = 'r101-other';
    for (const id of [u, other]) await users.doc(id).set(base(id));
    const phone = 'test-phone-r101-0001', tablet = 'test-tablet-r101-0002';
    const save = (uid, installationId, token) => actions.saveUserFcmToken.run(request(uid, {installationId, token}));
    const clear = (uid, installationId, token) => actions.clearUserFcmToken.run(request(uid, {installationId, token}));
    const {getUserPushTokens} = require('../../functions/lib/push_delivery.js');
    await save(u, phone, 'r101-a');
    await save(u, tablet, 'r101-b');
    await save(u, phone, 'r101-renewed');
    await clear(u, phone, 'r101-a');
    assert.deepEqual((await getUserPushTokens(u)).sort(), ['r101-b', 'r101-renewed']);
    await save(other, phone, 'r101-new-account-token');
    assert.deepEqual(await getUserPushTokens(u), ['r101-b']);
    await clear(other, phone);
    assert.deepEqual(await getUserPushTokens(other), []);
    assert.deepEqual(await getUserPushTokens(u), ['r101-b']);
  });
  await check('R102', 'Revocation rotates the original, orphan rendition and thumbnail once per revision', async () => {
    const {revokeVideoLinks} = require('../../functions/lib/video_media_revocation.js');
    const {buildStorageDownloadUrl} = require('../../functions/lib/storage_download_url.js');
    const id = 'r102-video', bucket = storage.bucket();
    const paths = [`videos/${id}.mp4`, `mp4/${id}/low.mp4`, `thumbnails/thumbnail_${id}.jpg`];
    for (const path of paths) await bucket.file(path).save(Buffer.from('r102'), {
      metadata: {metadata: {firebaseStorageDownloadTokens: 'r102-original'}},
    });
    const url = buildStorageDownloadUrl(bucket.name, paths[0], 'r102-original');
    await videos.doc(id).set({status: 'under_review', videoUrl: url});
    const stamp = (await videos.doc(id).get()).updateTime;
    await revokeVideoLinks(id, stamp);
    const newUrl = (await videos.doc(id).get()).get('videoUrl');
    assert.notEqual(newUrl, url);
    for (const path of paths) {
      const [info] = await bucket.file(path).getMetadata();
      assert.notEqual(info.metadata.firebaseStorageDownloadTokens, 'r102-original');
    }
    await revokeVideoLinks(id, stamp);
    assert.equal((await videos.doc(id).get()).get('videoUrl'), newUrl);
  });
  await check('R103', 'A resumed campaign retries only transient recipients and records its partial result', async () => {
    const {drainPushCampaigns} = require('../../functions/lib/fanout_campaigns.js');
    const {messaging} = require('../../functions/lib/firebase.js');
    const prefix = 'zzzz-r103';
    await db.doc('public_profiles/' + prefix + '-managed').set({
      isSearchable: true, isMinorProfile: false, isManagedProfile: true,
    });
    await db.doc('user_push_tokens/' + prefix + '-managed').set({token: 'stale'});
    for (const key of ['ok', 'transient', 'removed']) {
      const id = prefix + '-' + key;
      await db.collection('public_profiles').doc(id).set({isSearchable: true, isMinorProfile: false});
      await users.doc(id).set(base(id));
      await db.collection('user_push_tokens').doc(id).set({token: key});
    }
    const ref = db.collection('push_campaigns').doc(prefix);
    await users.doc('r103-sender').set(base('r103-sender', 'club'));
    const source = db.doc('events/r103-event');
    await source.set({statut: 'ouvert', organisateur: {uid: 'r103-sender'}});
    await ref.set({status: 'queued', cursor: prefix, title: 'Essai', body: 'Essai', senderUid: 'r103-sender',
      contextType: 'event', contextData: source.id, sourceCreatedAt: (await source.get()).createTime});
    const batches = [];
    const stub = mock.method(messaging, 'sendEachForMulticast', async ({tokens}) => {
      batches.push([...tokens].sort());
      const responses = tokens.map((token) => {
        if (token === 'removed') return {success: false, error: {code: 'messaging/registration-token-not-registered'}};
        if (token === 'transient' && batches.length === 1) return {success: false, error: {code: 'messaging/server-unavailable'}};
        return {success: true};
      });
      const successCount = responses.filter((r) => r.success).length;
      return {responses, successCount, failureCount: responses.length - successCount};
    });
    try {
      await drainPushCampaigns.run({});
      assert.equal((await ref.get()).get('status'), 'queued');
      await drainPushCampaigns.run({});
      assert.deepEqual(batches, [['ok', 'removed', 'transient'], ['transient']]);
      const data = (await ref.get()).data();
      assert.equal(data.outcome, 'partial');
      assert.equal(data.sent, 2);
      assert.equal(data.failed, 1);
      assert.equal(data.targeted, 3);
    } finally { stub.mock.restore(); }
  });
  await check('R104', 'Suspending an operator closes administrative access for its existing session', async () => {
    const {assertAdminCaller} = require('../../functions/lib/admin_account_support.js');
    const uid = 'r104-operator';
    await users.doc(uid).set(base(uid, 'admin'));
    const session = request(uid, {}, true);
    assert.equal(await assertAdminCaller(session), uid);
    await assert.rejects(assertAdminCaller(request(uid, {})), {code: 'permission-denied'});
    await users.doc(uid).update({accountErasurePending: true});
    await assert.rejects(assertAdminCaller(session), {code: 'permission-denied'});
    await users.doc(uid).update({accountErasurePending: false});
    await users.doc(uid).update({authDisabled: true});
    await assert.rejects(assertAdminCaller(session), {code: 'permission-denied'});
    await users.doc(uid).update({role: 'fan', authDisabled: false});
    await assert.rejects(assertAdminCaller(session), {code: 'permission-denied'});
  });
  await check('R105', 'Paused migration rewinds the affected collection and preserves withdrawals on resume', async () => {
    const {migrateNewEventRelations, migrateExistingOpportunityRelations} = require('../../functions/lib/opportunity_participation.js');
    const control = db.doc('config/opportunity_privacy');
    const player = 'r105-player';
    const current = db.doc('events/000-r105-current');
    const legacy = db.doc('events/000-r105-legacy');
    await users.doc(player).set(base(player));
    await current.set({participants: [], inscrits: [{uid: player}], viewedBy: [player, player]});
    await legacy.set({inscrits: [{uid: player}], candidats: [{uid: 'r100-bob'}]});
    await control.set({enabled: false, eventsCursor: 'z', eventsComplete: true, offresComplete: true});
    await migrateNewEventRelations.run({data: await current.get()});
    assert.equal((await current.get()).get('privateParticipation'), undefined);
    const paused = await control.get();
    assert.equal(paused.get('eventsCursor'), null);
    assert.equal(paused.get('eventsComplete'), false);
    assert.equal(paused.get('offresComplete'), true);
    await control.update({enabled: true});
    await migrateExistingOpportunityRelations.run({});
    assert.equal((await current.get()).get('participantCount'), 0);
    const relations = await current.collection('participation_state').doc('relations').get();
    assert.deepEqual(relations.get('members'), []);
    assert.deepEqual(relations.get('viewedBy'), [player]);
    assert.equal((await legacy.get()).get('participantCount'), 1);
    const legacyState = await legacy.collection('participation_state').doc('relations').get();
    assert.deepEqual(legacyState.get('members').map((row) => row.uid), [player]);
    await control.delete();
  });
} finally {
  for (const stub of stubs) stub.mock.restore();
  await env.cleanup();
  await db.terminate();
}
console.log(JSON.stringify({scope: 'demo-adfoot emulators only; Auth/email and provisioning purge mocked; R17 uses the real media purge', results}, null, 2));
if (results.some((result) => !result.passed)) process.exitCode = 1;
