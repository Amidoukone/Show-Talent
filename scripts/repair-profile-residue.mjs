// One-off follow-up to public_profiles_follow_cleanup_v1. Simulation by
// default. The backup contains only the fields being removed and their paths.
import {readFile, mkdir, writeFile} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {initializeApp, cert} from 'firebase-admin/app';
import {getFirestore, FieldValue} from 'firebase-admin/firestore';

const followKeys = ['followersList', 'followingsList'];
const markerKeys = new Set(['uid', 'role', 'profileState', 'profileWithholdReason',
  'isMinorProfile', 'allowMessages', 'updatedAt']);

export function emptyFollowFields(data) {
  const present = followKeys.filter(key => Object.hasOwn(data, key));
  if (present.some(key => !Array.isArray(data[key]) || data[key].length)) {
    throw new Error('Legacy follow data needs manual review');
  }
  return Object.fromEntries(present.map(key => [key, []]));
}

export function isArchivedMarker(uid, user, card) {
  return user.isManagedProfile === true && user.managedPlayerArchived === true &&
    user.authDisabled === true && user.isSearchable !== true &&
    card.uid === uid && card.profileState === 'withheld' &&
    card.profileWithholdReason === 'account_disabled' &&
    card.allowMessages === false && Object.keys(card).every(key => markerKeys.has(key));
}

// Production has a separate, narrower operation. A count alone would allow
// a different group of profiles to be modified after the dry run.
export function verifyProductionPlan(plan, reviewedDigest) {
  if (plan.length !== 5 || plan.some(({doc, fields, owner}) =>
    owner || doc.ref.path !== 'users/' + doc.id ||
    !Object.keys(fields).length || Object.entries(fields).some(([key, value]) =>
      !followKeys.includes(key) || !Array.isArray(value) || value.length))) {
    throw new Error('Only five reviewed profiles with empty legacy lists are eligible');
  }
  const ids = plan.map(({doc}) => doc.id).sort();
  if (new Set(ids).size !== 5 ||
      createHash('sha256').update(JSON.stringify(ids)).digest('hex') !== reviewedDigest) {
    throw new Error('Inventory changed since review');
  }
}

async function main() {
  const [projectId, key, ...args] = process.argv.slice(2);
  const staging = projectId === 'adfoot-staging';
  const digest = /^--apply-reviewed-empty-lists=([a-f0-9]{64})$/.exec(args[0])?.[1];
  if ((!staging && projectId !== 'adfoot-production') || process.env.FIRESTORE_EMULATOR_HOST ||
      args.length > 1 || (args.length && (staging ? args[0] !== '--apply=adfoot-staging' : !digest))) {
    throw new Error('Invalid project or repair scope');
  }
  const account = JSON.parse(await readFile(key, 'utf8'));
  if (account.project_id !== projectId) throw new Error('Project mismatch');
  const db = getFirestore(initializeApp({credential: cert(account), projectId}));
  const plan = [];
  const users = await db.collection('users').select(...followKeys, 'isManagedProfile',
    'managedPlayerArchived', 'authDisabled', 'isSearchable').get();
  let markers = 0;
  for (const user of users.docs) {
    const fields = emptyFollowFields(user.data());
    if (Object.keys(fields).length) plan.push({doc: user, fields});
    if (!staging || !user.get('managedPlayerArchived')) continue;
    const card = await db.doc('public_profiles/' + user.id).get();
    if (!card.exists) continue;
    if (!isArchivedMarker(user.id, user.data(), card.data())) throw new Error('Unexpected projection');
    plan.push({doc: card, owner: user, fields: card.data()});
    markers++;
  }
  const profiles = plan.length - markers;
  console.log(JSON.stringify({projectId, profiles, markers, simulation: !args.length}));
  if (!args.length || !plan.length) return;
  if (!staging) verifyProductionPlan(plan, digest);
  else if (profiles !== 7 || markers !== 1) {
    throw new Error('Inventory changed since review');
  }
  const dir = resolve('artifacts', 'repair-69');
  await mkdir(dir, {recursive: true});
  const backup = resolve(dir, projectId + '-' + Date.now() + '.json');
  const content = JSON.stringify(plan.map(({doc, fields}) => ({
    path: doc.ref.path, updateTime: doc.updateTime, fields,
  })));
  await writeFile(backup, content, {flag: 'wx', mode: 0o600});
  if (await readFile(backup, 'utf8') !== content) throw new Error('Incomplete backup');
  await db.runTransaction(async tx => {
    const checkpoint = await tx.get(db.doc('migration_state/public_profiles_follow_cleanup_v1'));
    if (checkpoint.get('completed') !== true) throw new Error('Missing migration checkpoint');
    const originals = new Map();
    for (const {doc, owner} of plan) {
      originals.set(doc.ref.path, doc);
      if (owner) originals.set(owner.ref.path, owner);
    }
    const snapshots = await tx.getAll(...Array.from(originals.values(), doc => doc.ref));
    for (const current of snapshots) {
      if (!current.exists || !current.updateTime.isEqual(originals.get(current.ref.path).updateTime)) {
        throw new Error('Concurrent update, no repair performed');
      }
    }
    for (const {doc, fields, owner} of plan) {
      if (owner) tx.delete(doc.ref);
      else tx.update(doc.ref, Object.fromEntries(Object.keys(fields).map(k => [k, FieldValue.delete()])));
    }
  });
  console.log('Committed. Backup: ' + backup);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) await main();
