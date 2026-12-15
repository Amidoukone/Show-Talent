// Read only. Emit counts, never names, identifiers, dates or contact details.
import {readFile} from 'node:fs/promises';
import {cert, initializeApp} from 'firebase-admin/app';
import {getFirestore} from 'firebase-admin/firestore';

const [projectId, keyPath] = process.argv.slice(2);
if (!['adfoot-staging', 'adfoot-production'].includes(projectId) || !keyPath) {
  throw new Error('Expected project ID and matching service account path');
}
const account = JSON.parse(await readFile(keyPath, 'utf8'));
if (account.project_id !== projectId) throw new Error('Wrong project');
const db = getFirestore(initializeApp({credential: cert(account), projectId}));
const profiles = await db.collection('users').where('isManagedProfile', '==', true)
  .select('managedPlayerArchived', 'managedByClubUid', 'authDisabled',
    'profileSubmittedAt', 'accountErasurePending', 'minorConsentWithdrawnAt',
    'isMinorProfile', 'minorMediaConsentApproved', 'isSearchable').get();
const cards = await db.collection('managed_player_declarations')
  .select('managedPlayerUid', 'clubUid', 'status', 'declaredAt', 'declaredFacts',
    'managedPlayerArchived', 'mediaAllowed').get();
const byPlayer = new Map();
for (const card of cards.docs) {
  const uid = card.get('managedPlayerUid');
  if (!byPlayer.has(uid)) byPlayer.set(uid, []);
  byPlayer.get(uid).push(card.data());
}
const anomalies = {};
const report = (name) => { anomalies[name] = (anomalies[name] ?? 0) + 1; };
for (const profile of profiles.docs) {
  const uid = profile.id;
  const data = profile.data();
  const rows = byPlayer.get(uid) ?? [];
  byPlayer.delete(uid);
  if (!rows.length) report('missingDeclaration');
  if (rows.some(row => !row.declaredAt || !row.clubUid || row.clubUid !== data.managedByClubUid)) {
    report('inconsistentDeclaration');
  }
  const pending = rows.filter(row => row.status === 'pending_review');
  if (pending.length > 1) report('duplicatePending');
  if (pending.some(row => !row.declaredFacts?.positionCodes?.length ||
      !row.declaredFacts?.nationalities?.length)) report('incompletePending');
  const archived = data.managedPlayerArchived === true;
  if (archived !== rows.some(row => row.managedPlayerArchived === true)) report('archiveMismatch');
  if (archived && pending.length) report('archivedPending');
  if (archived || data.authDisabled || data.accountErasurePending ||
      data.minorConsentWithdrawnAt || !data.profileSubmittedAt) {
    if (data.isSearchable === true) report('unexpectedSearchFlag');
    const projection = await db.doc('public_profiles/' + uid).get();
    if (projection.exists) {
      const state = projection.get('profileState') === 'withheld' ? 'Withheld' : 'Public';
      if (archived || !data.profileSubmittedAt || data.accountErasurePending ||
          data.isMinorProfile || state !== 'Withheld') {
        const reason = archived ? 'archived' : !data.profileSubmittedAt ? 'unsubmitted' : 'inactive';
        report(reason + state + 'Projection');
      }
      if (projection.get('isSearchable') === true) report('unexpectedSearchResult');
    }
    for (const field of ['uid', 'playerUid']) {
      const videos = await db.collection('videos').where(field, '==', uid)
        .select('playerUid', 'publicFeedVisible').get();
      if (videos.docs.some(v => (v.get('playerUid') || uid) === uid && v.get('publicFeedVisible') === true)) {
        report('unexpectedPublicVideo');
        break;
      }
    }
  }
  if (!archived && data.isMinorProfile && !data.minorMediaConsentApproved) {
    const approved = rows.filter(row => row.status === 'approved')
      .sort((a, b) => (b.declaredAt?.seconds ?? 0) - (a.declaredAt?.seconds ?? 0))[0];
    if (approved && approved.mediaAllowed !== false) report('mediaButtonMismatch');
  }
}
if (byPlayer.size) anomalies.orphanDeclarations = byPlayer.size;
console.log(JSON.stringify({projectId, profiles: profiles.size, declarations: cards.size, anomalies}));
if (Object.keys(anomalies).length) process.exitCode = 1;
