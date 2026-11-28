import {randomBytes} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {cert, initializeApp, deleteApp} from 'firebase-admin/app';
import {getAuth} from 'firebase-admin/auth';
import {FieldValue, getFirestore} from 'firebase-admin/firestore';

const [environment, credentialFile, mode] = process.argv.slice(2);
if (!['staging', 'production'].includes(environment) || !credentialFile ||
    !['--check', '--apply'].includes(mode)) throw new Error('Expected environment, credentials file and --check or --apply');
const projectId = 'adfoot-' + environment;
const credential = JSON.parse(await readFile(credentialFile, 'utf8'));
if (credential.project_id !== projectId || process.env.FIRESTORE_EMULATOR_HOST ||
    process.env.FIREBASE_AUTH_EMULATOR_HOST) throw new Error('Unexpected Firebase target');
const app = initializeApp({credential: cert(credential), projectId});
const auth = getAuth(app);
const db = getFirestore(app);
const uid = 'adfoot-support';
const email = 'support@adfoot.org';
const profile = db.doc('users/' + uid);
const policy = db.doc('config/messaging');
try {
  let account = await auth.getUserByEmail(email).catch(error => {
    if (error.code !== 'auth/user-not-found') throw error;
    return null;
  });
  if (account && (account.uid !== uid || account.disabled || Object.keys(account.customClaims ?? {}).length)) {
    throw new Error('Existing identity requires operator review');
  }
  if (mode === '--apply') {
    if (!account) account = await auth.createUser({uid, email, displayName: 'Adfoot Support',
      password: randomBytes(48).toString('base64url'), emailVerified: true});
    await db.runTransaction(async tx => {
      const current = await tx.get(profile);
      if (current.exists && (current.get('role') !== 'fan' || current.get('isMinorProfile') !== false ||
          current.get('authDisabled') || current.get('estActif') === false)) throw new Error('Unexpected support profile');
      if (!current.exists) {
        tx.create(profile, {uid, nom: 'Adfoot Support', role: 'fan', emailVerified: true,
          authDisabled: false, estActif: true, isMinorProfile: false, profilePublic: true,
          allowMessages: true, profileSubmittedAt: FieldValue.serverTimestamp(),
          dateInscription: FieldValue.serverTimestamp()});
        tx.set(profile.collection('private').doc('contact'), {email}, {merge: true});
      }
    });
    // Activate only after the deployed projection trigger made the inbox reachable.
    const projection = db.doc('public_profiles/' + uid);
    for (let attempt = 0; attempt < 30; attempt++) {
      if ((await projection.get()).get('allowMessages') === true) break;
      if (attempt === 29) throw new Error('Support projection not ready');
      await new Promise(resolve => setTimeout(resolve, 2000));
    }
    await policy.set({mediatedOnly: true, supportUids: [uid]}, {merge: true});
  }
  const config = await policy.get();
  console.log({projectId, accountReady: !!account, mediatedOnly: config.get('mediatedOnly') === true,
    routesToSupport: config.get('supportUids')?.includes(uid) === true});
} finally {
  await deleteApp(app);
}
