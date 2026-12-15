// One-off migration for pre-build-69 public profiles. Read-only by default.
import {readFile} from 'node:fs/promises';
import {resolve} from 'node:path';
import {createRequire} from 'node:module';
import {planProjectionRepair, validatePlan} from './projection-maintenance.mjs';

const [environment, keyPath, mode, ...extra] = process.argv.slice(2);
if (!['staging', 'production'].includes(environment) || !keyPath ||
    (mode && mode !== '--apply') || extra.length || process.env.FIRESTORE_EMULATOR_HOST) {
  throw new Error('Expected staging|production credentials.json [--apply]');
}
const projectId = 'adfoot-' + environment;
const account = JSON.parse(await readFile(keyPath, 'utf8'));
if (account.project_id !== projectId || account.type !== 'service_account') throw new Error('Wrong credentials');
process.env.GOOGLE_APPLICATION_CREDENTIALS = resolve(keyPath);
process.env.GCLOUD_PROJECT = projectId;
process.env.FIREBASE_CONFIG = JSON.stringify({projectId});
const require = createRequire(import.meta.url);
const {db, fieldValue} = require('../functions/lib/firebase.js');
const {buildPublicProfileProjection, projectionIsCurrent} = require('../functions/lib/public_profile_projection.js');
const {deriveBirthYearAndMinorStatus} = require('../functions/lib/user_search_fields.js');
const apply = mode === '--apply';
try {
  const result = await db.runTransaction(async tx => {
    const users = await tx.get(db.collection('users').limit(51));
    if (users.size > 50 || users.empty) throw new Error('Unexpected migration population');
    const refs = users.docs.map(user => db.collection('public_profiles').doc(user.id));
    const profiles = await tx.getAll(...refs);
    const contacts = await tx.getAll(...users.docs.map(user =>
      user.ref.collection('private').doc('contact')), {fieldMask: ['birthDate']});
    const counts = {metadata: 0, withheld: 0};
    const plan = [];
    for (const [index, user] of users.docs.entries()) {
      const data = user.data();
      const birthDate = contacts[index].data()?.birthDate;
      const age = deriveBirthYearAndMinorStatus(birthDate);
      const minor = age?.isMinor === true || (age == null && (birthDate != null ||
        data.isMinorProfile === true || data.minorProtectionRequired === true));
      if (data.isMinorProfile !== minor) throw new Error('Inconsistent minor protection marker');
      const expected = buildPublicProfileProjection(user.id, data, minor);
      const action = planProjectionRepair(profiles[index].data(), expected, projectionIsCurrent);
      if (action) {
        counts[action.kind]++;
        plan.push({ref: refs[index], ...action});
      }
    }
    validatePlan(counts, {metadata: 6, withheld: environment === 'production' ? 1 : 3});
    if (apply) {
      for (const {kind, fields, ref} of plan) {
        if (kind === 'metadata') tx.update(ref, {...fields, updatedAt: fieldValue.serverTimestamp()});
        else tx.create(ref, {...fields, updatedAt: fieldValue.serverTimestamp()});
      }
    }
    return {counts, written: apply ? plan.length : 0};
  }, apply ? {maxAttempts: 1} : {readOnly: true});
  console.log(JSON.stringify({projectId, apply, ...result}));
} finally {
  await db.terminate();
}
