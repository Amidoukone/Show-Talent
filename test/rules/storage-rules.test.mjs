/**
 * Authorization tests for storage.rules, run against the real rules engine.
 *
 * firestore.rules has had this since it was hardened; storage.rules never did,
 * and it is the file that guards the two objects a member uploads by hand: an
 * avatar served publicly from this project's domain, and a CV.
 *
 * The gap this closes is specific. On 2026-08-29 the profile-photo rule gained
 * a size ceiling and a content-type check, and the deployed ruleset was
 * updated the same day — but the four videos and every avatar in production
 * predate that deploy, so no real client write has ever been evaluated against
 * it. A tightening whose legitimate path is untested is indistinguishable from
 * an outage until someone tries to change their photo.
 *
 * Every deny case is therefore paired with the allow case it must not break.
 *
 * Run:  npm run rules:test:storage
 * (starts the Storage *and* Firestore emulators — storage.rules calls
 * firestore.get() for the profile document, so both must be up.)
 */

import path, { dirname } from 'path';
import { fileURLToPath } from 'url';
import { readFileSync } from 'fs';
import {
  initializeTestEnvironment,
  assertSucceeds,
  assertFails,
} from '@firebase/rules-unit-testing';
import { doc, setDoc } from 'firebase/firestore';
import {
  ref, uploadBytes, getBytes, deleteObject,
} from 'firebase/storage';

const REPO = path.resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');

const PLAYER = 'RuLh6bcq6fhHYCD4chuu6ryI8Cl2';
const RECRUITER = '1CpBpamIhJR5Agz5wG5fnX6jMsl2';
const PRIVATE_PLAYER = 'zDuzNuDD4LYFMKv0bBhTrNT08sb2';
const DISABLED = 'wQwEeVMa5reprTpScRlm7rWy6Ol1';
const MINOR = 'minor_storage_1';
const MINOR_MEDIA = 'minor_storage_media_1';
const UNVERIFIED_SCOUT = 'unverified_storage_scout';
const PROVEN_PLAYER = 'proven_storage_player';

const VIDEO = 'video_1';

/** A byte payload of the requested size. Content is irrelevant to the rules. */
function bytes(size) {
  return new Uint8Array(size);
}

const JPEG = { contentType: 'image/jpeg' };
const PDF = { contentType: 'application/pdf' };

const results = [];
async function check(name, expectation, fn) {
  try {
    await (expectation === 'allow' ? assertSucceeds(fn()) : assertFails(fn()));
    results.push({ name, expectation, ok: true });
  } catch (error) {
    results.push({
      name,
      expectation,
      ok: false,
      error: String(error.message || error).slice(0, 160),
    });
  }
}

const env = await initializeTestEnvironment({
  projectId: 'demo-adfoot',
  firestore: {
    host: '127.0.0.1',
    port: 8080,
    rules: readFileSync(`${REPO}/firestore.rules`, 'utf8'),
  },
  storage: {
    host: '127.0.0.1',
    port: 9199,
    rules: readFileSync(`${REPO}/storage.rules`, 'utf8'),
  },
});

function profile(uid, role, overrides = {}) {
  return {
    uid,
    nom: 'N-' + uid.slice(0, 4),
    role,
    estActif: true,
    authDisabled: false,
    emailVerified: true,
    profilePublic: true,
    isMinorProfile: false,
    profileSubmittedAt: new Date(),
    ...overrides,
  };
}

await env.withSecurityRulesDisabled(async (ctx) => {
  const db = ctx.firestore();
  await setDoc(doc(db, 'users', 'admin_1'), profile('admin_1', 'admin'));
  await setDoc(doc(db, 'users', 'erasing_admin'),
    profile('erasing_admin', 'admin', {accountErasurePending: true}));
  await setDoc(doc(db, 'users', PLAYER), profile(PLAYER, 'joueur'));
  await setDoc(doc(db, 'users', RECRUITER), profile(RECRUITER, 'recruteur'));
  await setDoc(
    doc(db, 'users', PRIVATE_PLAYER),
    profile(PRIVATE_PLAYER, 'joueur', { profilePublic: false }),
  );
  await setDoc(
    doc(db, 'users', DISABLED),
    profile(DISABLED, 'joueur', { authDisabled: true }),
  );
  await setDoc(doc(db, 'users', MINOR), profile(MINOR, 'joueur', {
    isMinorProfile: true,
    minorProfileApproved: true,
    minorMediaConsentApproved: false,
  }));
  await setDoc(doc(db, 'users', MINOR_MEDIA), profile(MINOR_MEDIA, 'joueur', {
    isMinorProfile: true,
    minorProfileApproved: true,
    minorMediaConsentApproved: true,
  }));
  await setDoc(doc(db, 'users', RECRUITER), profile(RECRUITER, 'recruteur', {
    profileVerified: true,
    profileVerificationStatus: 'verified',
  }));
  await setDoc(doc(db, 'users', UNVERIFIED_SCOUT), profile(UNVERIFIED_SCOUT, 'recruteur'));
  // Un joueur dont la piece de statut contractuel a ete approuvee : c'est le
  // seul etat ou la piece cesse d'etre la sienne a retirer.
  await setDoc(doc(db, 'users', PROVEN_PLAYER), profile(PROVEN_PLAYER, 'joueur', {
    contractStatus: 'free',
    contractStatusProof: { status: 'approved', approvedContractStatus: 'free' },
  }));
  await setDoc(doc(db, 'videos', VIDEO), { uid: PLAYER, status: 'ready' });
  await setDoc(doc(db, 'videos', 'minor_video'), { uid: MINOR, status: 'ready' });
  await setDoc(doc(db, 'videos', 'minor_media_video'), { uid: MINOR_MEDIA, status: 'ready' });

  // Objects that read/delete cases need to find.
  const storage = ctx.storage();
  await uploadBytes(ref(storage, `profilePhotos/${PLAYER}`), bytes(1024), JPEG);
  await uploadBytes(ref(storage, `profilePhotos/${MINOR}`), bytes(1024), JPEG);
  await uploadBytes(ref(storage, `profilePhotos/${MINOR_MEDIA}`), bytes(1024), JPEG);
  await uploadBytes(
    ref(storage, `cvs/${PLAYER}/cv_1.pdf`),
    bytes(1024),
    PDF,
  );
  await uploadBytes(
    ref(storage, `cvs/${PRIVATE_PLAYER}/cv_1.pdf`),
    bytes(1024),
    PDF,
  );
  await uploadBytes(
    ref(storage, `identityDocuments/${PLAYER}/passport_1.jpg`),
    bytes(1024),
    JPEG,
  );
  await uploadBytes(
    ref(storage, `identityDocuments/${PRIVATE_PLAYER}/passport_1.jpg`),
    bytes(1024),
    JPEG,
  );
  await uploadBytes(
    ref(storage, `identityDocuments/${PLAYER}/contractProofs/contract_1.pdf`),
    bytes(1024),
    PDF,
  );
  await uploadBytes(
    ref(storage, `identityDocuments/${PROVEN_PLAYER}/contractProofs/contract_1.pdf`),
    bytes(1024),
    PDF,
  );
  await uploadBytes(ref(storage, `videos/${VIDEO}.mp4`), bytes(1024));
  await uploadBytes(ref(storage, `videos/minor_video.mp4`), bytes(1024));
  await uploadBytes(ref(storage, `videos/minor_media_video.mp4`), bytes(1024));
  await uploadBytes(
    ref(storage, `thumbnails/thumbnail_${VIDEO}.jpg`),
    bytes(1024),
    JPEG,
  );
  await uploadBytes(ref(storage, `mp4/${VIDEO}/480.mp4`), bytes(1024));
});

const player = env.authenticatedContext(PLAYER).storage();
const recruiter = env.authenticatedContext(RECRUITER).storage();
const verifiedRecruiter = env.authenticatedContext(RECRUITER).storage();
const disabled = env.authenticatedContext(DISABLED).storage();
const admin = env
  .authenticatedContext('admin_1', { admin: true })
  .storage();
const anonymous = env.unauthenticatedContext().storage();

for (const [id, flags, video] of [
  ['archived_player', {managedPlayerArchived: true}, {}],
  ['pending_managed', {isManagedProfile: true, profileSubmittedAt: null, profileVerified: true}, {}],
  ['withdrawn_consent', {}, {playerConsentRequired: true, playerConsentDecision: 'refused', playerConsentAt: new Date()}],
]) {
  await env.withSecurityRulesDisabled(async ctx => {
    await setDoc(doc(ctx.firestore(), 'users', id), profile(id, 'joueur', flags));
    await setDoc(doc(ctx.firestore(), 'videos', id), {uid: PLAYER, playerUid: id, status: 'ready', ...video});
    await uploadBytes(ref(ctx.storage(), 'videos/' + id + '.mp4'), bytes(1024));
  });
  await check('media public interdit ' + id, 'deny', () =>
    getBytes(ref(anonymous, 'videos/' + id + '.mp4')));
}

/* ---------------- Profile photo ---------------- */

// The legitimate path first. lib/services/users/profile_repository.dart sends
// SettableMetadata(contentType: 'image/jpeg'), and this is the case that says
// the 2026-08-29 tightening did not break changing your photo.
await check("le proprietaire remplace sa photo de profil", 'allow', () =>
  uploadBytes(ref(player, `profilePhotos/${PLAYER}`), bytes(1024 * 512), JPEG));

await check("une photo de profil de 9 Mo", 'deny', () =>
  uploadBytes(
    ref(player, `profilePhotos/${PLAYER}`),
    bytes(9 * 1024 * 1024),
    JPEG,
  ));

await check("un PDF depose comme photo de profil", 'deny', () =>
  uploadBytes(ref(player, `profilePhotos/${PLAYER}`), bytes(1024), PDF));

await check("un fichier sans type depose comme photo de profil", 'deny', () =>
  uploadBytes(ref(player, `profilePhotos/${PLAYER}`), bytes(1024), {
    contentType: 'application/octet-stream',
  }));

await check("un tiers ecrit la photo d'un autre", 'deny', () =>
  uploadBytes(ref(recruiter, `profilePhotos/${PLAYER}`), bytes(1024), JPEG));

await check("un compte desactive ecrit sa propre photo", 'deny', () =>
  uploadBytes(ref(disabled, `profilePhotos/${DISABLED}`), bytes(1024), JPEG));

// The avatar is world-readable on purpose: it is rendered next to a name in
// the feed, in a share page, in the admin portal.
await check("la photo de profil est lisible sans compte", 'allow', () =>
  getBytes(ref(anonymous, `profilePhotos/${PLAYER}`)));

await check("la photo mineure sans accord média reste inaccessible", 'deny', () =>
  getBytes(ref(anonymous, `profilePhotos/${MINOR}`)));
await check("la photo mineure avec accord est réservée au recruteur vérifié", 'allow', () =>
  getBytes(ref(verifiedRecruiter, `profilePhotos/${MINOR_MEDIA}`)));
await check("la vidéo mineure sans accord média est inaccessible", 'deny', () =>
  getBytes(ref(verifiedRecruiter, `videos/minor_video.mp4`)));
await check("la vidéo mineure avec accord reste privée aux recruteurs vérifiés", 'allow', () =>
  getBytes(ref(verifiedRecruiter, `videos/minor_media_video.mp4`)));
await check("une personne non vérifiée ne lit pas la vidéo mineure consentie", 'deny', () =>
  getBytes(ref(env.authenticatedContext(UNVERIFIED_SCOUT).storage(), `videos/minor_media_video.mp4`)));

await check("le proprietaire supprime sa photo", 'allow', () =>
  deleteObject(ref(player, `profilePhotos/${PLAYER}`)));

/* ---------------- CV ---------------- */

await check("un joueur depose son CV", 'allow', () =>
  uploadBytes(ref(player, `cvs/${PLAYER}/cv_2.pdf`), bytes(1024 * 64), PDF));

await check("un CV de 6 Mo", 'deny', () =>
  uploadBytes(
    ref(player, `cvs/${PLAYER}/cv_3.pdf`),
    bytes(6 * 1024 * 1024),
    PDF,
  ));

await check("un nom de fichier hors convention", 'deny', () =>
  uploadBytes(ref(player, `cvs/${PLAYER}/dossier.pdf`), bytes(1024), PDF));

// Only a player has a CV. A recruiter uploading one to their own path would
// be storing a document the product never shows.
await check("un recruteur depose un CV sur son propre chemin", 'deny', () =>
  uploadBytes(ref(recruiter, `cvs/${RECRUITER}/cv_1.pdf`), bytes(1024), PDF));

await check("un tiers depose un CV sur le chemin d'un joueur", 'deny', () =>
  uploadBytes(ref(recruiter, `cvs/${PLAYER}/cv_9.pdf`), bytes(1024), PDF));

// profilePublic is what the setting screen toggles, and reading a CV is the
// one place where it is enforced server-side.
await check("un recruteur verifie lit le CV d'un profil public", 'allow', () =>
  getBytes(ref(recruiter, `cvs/${PLAYER}/cv_1.pdf`)));

// Le CV porte le telephone et l'e-mail en clair, deux donnees retirees de
// toute surface publique. Son audience suit donc celle du passeport depuis le
// 2026-11-18 : un recruteur non verifie n'y accede plus, alors qu'il y
// accedait librement sur un profil majeur jusque-la.
await check("un recruteur non verifie ne lit pas le CV d'un profil public", 'deny', () =>
  getBytes(ref(env.authenticatedContext(UNVERIFIED_SCOUT).storage(), `cvs/${PLAYER}/cv_1.pdf`)));

// Un joueur n'est pas un recruteur verifie : il ne lit plus le CV public d'un
// autre joueur. Le profil du lecteur est masque, ce qui ne change rien ici --
// c'est son role, pas sa visibilite, que la regle oppose.
await check("un joueur ne lit pas le CV public d'un autre joueur", 'deny', () =>
  getBytes(ref(env.authenticatedContext(PRIVATE_PLAYER).storage(), `cvs/${PLAYER}/cv_1.pdf`)));

await check("un recruteur lit le CV d'un profil masque", 'deny', () =>
  getBytes(ref(recruiter, `cvs/${PRIVATE_PLAYER}/cv_1.pdf`)));

await check("un CV n'est pas lisible sans compte", 'deny', () =>
  getBytes(ref(anonymous, `cvs/${PLAYER}/cv_1.pdf`)));

// The claim, and only the claim. Before 2026-08-29 a Firestore `role` field
// reading "admin" was accepted here, which firestore.rules explicitly refuses
// to treat as sufficient.
await check("un operateur admin lit le CV d'un profil masque", 'allow', () =>
  getBytes(ref(admin, `cvs/${PRIVATE_PLAYER}/cv_1.pdf`)));
await check("un administrateur en cours de suppression ne lit plus les CV", 'deny', () =>
  getBytes(ref(env.authenticatedContext('erasing_admin', {admin: true}).storage(),
    `cvs/${PRIVATE_PLAYER}/cv_1.pdf`)));

/* ---------------- Passport photo ---------------- */

// Same visibility and upload gate as the CV, by product decision -- a
// passport is a government ID, shown to the same audience (owner, admin, a
// verified recruiter/club on a public profile), never a tokenized download
// URL. See ownerPassportPhotoUrlChangeIsSafe (firestore.rules) and
// canReadPassportPhoto/mayUploadPassportPhoto (storage.rules).

await check("un joueur depose son passeport", 'allow', () =>
  uploadBytes(ref(player, `identityDocuments/${PLAYER}/passport_2.jpg`), bytes(1024 * 64), JPEG));

await check("un passeport de 9 Mo", 'deny', () =>
  uploadBytes(
    ref(player, `identityDocuments/${PLAYER}/passport_3.jpg`),
    bytes(9 * 1024 * 1024),
    JPEG,
  ));

await check("un PDF depose comme passeport", 'deny', () =>
  uploadBytes(ref(player, `identityDocuments/${PLAYER}/passport_4.jpg`), bytes(1024), PDF));

await check("un nom de fichier de passeport hors convention", 'deny', () =>
  uploadBytes(ref(player, `identityDocuments/${PLAYER}/piece.jpg`), bytes(1024), JPEG));

// Only a player has this field. A recruiter uploading one to their own path
// would be storing a document the product never shows.
await check("un recruteur depose un passeport sur son propre chemin", 'deny', () =>
  uploadBytes(ref(recruiter, `identityDocuments/${RECRUITER}/passport_1.jpg`), bytes(1024), JPEG));

await check("un tiers depose un passeport sur le chemin d'un joueur", 'deny', () =>
  uploadBytes(ref(recruiter, `identityDocuments/${PLAYER}/passport_9.jpg`), bytes(1024), JPEG));

await check("le proprietaire relit son propre passeport", 'allow', () =>
  getBytes(ref(player, `identityDocuments/${PLAYER}/passport_1.jpg`)));

await check("un recruteur verifie lit le passeport d'un profil public", 'allow', () =>
  getBytes(ref(recruiter, `identityDocuments/${PLAYER}/passport_1.jpg`)));

await check("un recruteur non verifie ne lit pas un passeport", 'deny', () =>
  getBytes(ref(env.authenticatedContext(UNVERIFIED_SCOUT).storage(), `identityDocuments/${PLAYER}/passport_1.jpg`)));

await check("un recruteur lit le passeport d'un profil masque", 'deny', () =>
  getBytes(ref(recruiter, `identityDocuments/${PRIVATE_PLAYER}/passport_1.jpg`)));

await check("un passeport n'est pas lisible sans compte", 'deny', () =>
  getBytes(ref(anonymous, `identityDocuments/${PLAYER}/passport_1.jpg`)));

await check("un operateur admin lit le passeport d'un profil masque", 'allow', () =>
  getBytes(ref(admin, `identityDocuments/${PRIVATE_PLAYER}/passport_1.jpg`)));

// Same minor-consent gate as every other media path this player has.
await check("un mineur sans accord média ne depose pas de passeport", 'deny', () =>
  uploadBytes(
    ref(env.authenticatedContext(MINOR).storage(), `identityDocuments/${MINOR}/passport_1.jpg`),
    bytes(1024),
    JPEG,
  ));

await check("un mineur avec accord média depose son passeport", 'allow', () =>
  uploadBytes(
    ref(env.authenticatedContext(MINOR_MEDIA).storage(), `identityDocuments/${MINOR_MEDIA}/passport_1.jpg`),
    bytes(1024),
    JPEG,
  ));

/* ---------------- Piece de statut contractuel ---------------- */

// Meme dossier prive que le passeport, et pourtant pas la meme audience.
//
// Un passeport sert a reconnaitre quelqu'un, et un recruteur verifie a une
// raison de le voir. Un contrat de travail porte un employeur, une duree et
// une remuneration : le recruteur n'a besoin que du verdict, « ce statut a
// ete verifie », et ce verdict s'affiche sur la fiche sans que la piece sorte
// d'ici. Voir canReadContractProof (storage.rules) et
// functions/src/contract_status_proof.ts.

await check("un joueur depose sa piece de statut contractuel", 'allow', () =>
  uploadBytes(
    ref(player, `identityDocuments/${PLAYER}/contractProofs/contract_2.pdf`),
    bytes(1024 * 64),
    PDF,
  ));

await check("une piece de statut de 9 Mo", 'deny', () =>
  uploadBytes(
    ref(player, `identityDocuments/${PLAYER}/contractProofs/contract_3.pdf`),
    bytes(9 * 1024 * 1024),
    PDF,
  ));

await check("un nom de piece de statut hors convention", 'deny', () =>
  uploadBytes(
    ref(player, `identityDocuments/${PLAYER}/contractProofs/attestation.pdf`),
    bytes(1024),
    PDF,
  ));

await check("un recruteur depose une piece de statut sur son chemin", 'deny', () =>
  uploadBytes(
    ref(recruiter, `identityDocuments/${RECRUITER}/contractProofs/contract_1.pdf`),
    bytes(1024),
    PDF,
  ));

await check("un tiers depose une piece sur le chemin d'un joueur", 'deny', () =>
  uploadBytes(
    ref(recruiter, `identityDocuments/${PLAYER}/contractProofs/contract_9.pdf`),
    bytes(1024),
    PDF,
  ));

await check("le proprietaire relit sa piece de statut", 'allow', () =>
  getBytes(ref(player, `identityDocuments/${PLAYER}/contractProofs/contract_1.pdf`)));

// La ligne qui distingue ce dossier du passeport voisin.
await check("un recruteur verifie ne lit pas la piece de statut", 'deny', () =>
  getBytes(ref(recruiter, `identityDocuments/${PLAYER}/contractProofs/contract_1.pdf`)));

await check("une piece de statut n'est pas lisible sans compte", 'deny', () =>
  getBytes(ref(anonymous, `identityDocuments/${PLAYER}/contractProofs/contract_1.pdf`)));

await check("un operateur admin lit la piece de statut", 'allow', () =>
  getBytes(ref(admin, `identityDocuments/${PLAYER}/contractProofs/contract_1.pdf`)));

// Les conditions de consentement du mineur sont volontairement absentes :
// elles existent pour ce qui est publie, et rien de ce dossier ne l'est.
await check("un mineur sans accord média depose sa piece de statut", 'allow', () =>
  uploadBytes(
    ref(
      env.authenticatedContext(MINOR).storage(),
      `identityDocuments/${MINOR}/contractProofs/contract_1.pdf`,
    ),
    bytes(1024),
    PDF,
  ));

await check("le proprietaire ne retire pas une piece soumise avant examen", 'deny', () =>
  deleteObject(ref(player, `identityDocuments/${PLAYER}/contractProofs/contract_1.pdf`)));

// Elle justifie un statut affiche publiquement : la conservation existe pour
// qu'Adfoot puisse montrer ce qu'il a verifie si le statut est contredit.
await check("le proprietaire retire une piece approuvee", 'deny', () =>
  deleteObject(ref(
    env.authenticatedContext(PROVEN_PLAYER).storage(),
    `identityDocuments/${PROVEN_PLAYER}/contractProofs/contract_1.pdf`,
  )));

await check("l'administration retire une piece approuvee", 'allow', () =>
  deleteObject(ref(admin, `identityDocuments/${PROVEN_PLAYER}/contractProofs/contract_1.pdf`)));

/* ---------------- Preuve d'un accord parental ---------------- */

// Administration seule, dans les deux sens -- meme regime que les accords de
// club juste en-dessous : ce n'est pas une piece que son titulaire depose
// lui-meme, et le mineur concerne ne gere pas son propre compte.

await check("un operateur admin televerse une preuve d'accord parental", 'allow', () =>
  uploadBytes(
    ref(admin, `identityDocuments/${MINOR}/guardianConsent/guardian_consent_1.pdf`),
    bytes(2048),
    PDF,
  ));

await check("un operateur admin relit une preuve d'accord parental", 'allow', () =>
  getBytes(ref(admin, `identityDocuments/${MINOR}/guardianConsent/guardian_consent_1.pdf`)));

await check("le mineur concerne ne lit pas sa propre preuve d'accord parental", 'deny', () =>
  getBytes(ref(
    env.authenticatedContext(MINOR).storage(),
    `identityDocuments/${MINOR}/guardianConsent/guardian_consent_1.pdf`,
  )));

await check("le mineur concerne ne televerse pas sa propre preuve d'accord parental", 'deny', () =>
  uploadBytes(
    ref(
      env.authenticatedContext(MINOR).storage(),
      `identityDocuments/${MINOR}/guardianConsent/guardian_consent_2.pdf`,
    ),
    bytes(1024),
    PDF,
  ));

await check("un tiers ne lit pas une preuve d'accord parental", 'deny', () =>
  getBytes(ref(player, `identityDocuments/${MINOR}/guardianConsent/guardian_consent_1.pdf`)));

await check("une preuve d'accord parental n'est pas lisible sans compte", 'deny', () =>
  getBytes(ref(anonymous, `identityDocuments/${MINOR}/guardianConsent/guardian_consent_1.pdf`)));

await check("un nom de preuve d'accord parental hors convention", 'deny', () =>
  uploadBytes(
    ref(admin, `identityDocuments/${MINOR}/guardianConsent/accord.pdf`),
    bytes(1024),
    PDF,
  ));

/* ---------------- Accords signes avec les clubs ---------------- */

// Un acte signe entre deux parties, pas une piece que son proprietaire
// depose. L'administration le televerse et le conserve ; le club en a son
// exemplaire, et l'application mobile n'en parle a personne.

await check("un operateur admin televerse un accord de club", 'allow', () =>
  uploadBytes(ref(admin, `clubAgreements/${RECRUITER}/accord_2026.pdf`), bytes(2048), PDF));

await check("un operateur admin relit un accord de club", 'allow', () =>
  getBytes(ref(admin, `clubAgreements/${RECRUITER}/accord_2026.pdf`)));

await check("le club concerne ne lit pas son propre accord", 'deny', () =>
  getBytes(ref(recruiter, `clubAgreements/${RECRUITER}/accord_2026.pdf`)));

await check("le club concerne ne televerse pas son accord", 'deny', () =>
  uploadBytes(ref(recruiter, `clubAgreements/${RECRUITER}/accord_bis.pdf`), bytes(1024), PDF));

await check("un tiers ne lit pas l accord d un club", 'deny', () =>
  getBytes(ref(player, `clubAgreements/${RECRUITER}/accord_2026.pdf`)));

await check("un accord n est pas lisible sans compte", 'deny', () =>
  getBytes(ref(anonymous, `clubAgreements/${RECRUITER}/accord_2026.pdf`)));

/* ---------------- Video objects ---------------- */

// Uploads go through a signed session minted by createUploadSession, never
// through a client write on this path.
await check("un client ecrit directement une video", 'deny', () =>
  uploadBytes(ref(player, `videos/${VIDEO}.mp4`), bytes(1024)));

await check("un client ecrit directement un rendu 480p", 'deny', () =>
  uploadBytes(ref(player, `mp4/${VIDEO}/480.mp4`), bytes(1024)));

await check("la video est lisible sans compte", 'allow', () =>
  getBytes(ref(anonymous, `videos/${VIDEO}.mp4`)));

await check("un tiers supprime la video d'un autre", 'deny', () =>
  deleteObject(ref(recruiter, `videos/${VIDEO}.mp4`)));

await check("le proprietaire supprime sa miniature", 'allow', () =>
  deleteObject(ref(player, `thumbnails/thumbnail_${VIDEO}.jpg`)));

await check("le proprietaire supprime son rendu 480p", 'allow', () =>
  deleteObject(ref(player, `mp4/${VIDEO}/480.mp4`)));

await check("le proprietaire supprime sa video", 'allow', () =>
  deleteObject(ref(player, `videos/${VIDEO}.mp4`)));

// P1-11 : le joueur sujet d'une video deposee par un club peut retirer ses
// objets Storage, et un compte desactive ne peut plus supprimer d'objets.
const CLUB_VIDEO = 'video_club_delete_1';
await env.withSecurityRulesDisabled(async (context) => {
  await setDoc(doc(context.firestore(), 'videos', CLUB_VIDEO), {
    uid: RECRUITER,
    playerUid: PLAYER,
    status: 'ready',
    playerConsentRequired: true,
    playerConsentAt: new Date(),
  });
  await uploadBytes(
    ref(context.storage(), `videos/${CLUB_VIDEO}.mp4`),
    bytes(256),
  );
  await setDoc(doc(context.firestore(), 'users', 'disabled_uploader'), {
    uid: 'disabled_uploader',
    role: 'joueur',
    authDisabled: true,
  });
  await setDoc(doc(context.firestore(), 'videos', 'video_disabled_owner'), {
    uid: 'disabled_uploader',
    status: 'ready',
  });
  await uploadBytes(
    ref(context.storage(), 'videos/video_disabled_owner.mp4'),
    bytes(256),
  );
});

await check("le joueur sujet supprime la video deposee par son club", 'allow', () =>
  deleteObject(ref(player, `videos/${CLUB_VIDEO}.mp4`)));

await check("un compte desactive ne supprime pas sa video dans Storage", 'deny', () =>
  deleteObject(ref(
    env.authenticatedContext('disabled_uploader').storage(),
    'videos/video_disabled_owner.mp4',
  )));

// Pass 3 : SVG bloque sur les photos de profil, eventFlyers reserve aux comptes actifs,
// et CV/passeport bloques quand la paire est dans `blocks/`.
await check("un SVG est refuse comme photo de profil", 'deny', () =>
  uploadBytes(ref(player, `profilePhotos/${PLAYER}`), bytes(256), {
    contentType: 'image/svg+xml',
  }));

const PASS3_BLOCKED_SCOUT = 'pass3_blocked_scout';
const PASS3_BLOCKED_PLAYER = 'pass3_blocked_player';
const PASS3_EVENT = 'pass3_disabled_event';
await env.withSecurityRulesDisabled(async (ctx) => {
  const db = ctx.firestore();
  await setDoc(doc(db, 'users', PASS3_BLOCKED_SCOUT), profile(PASS3_BLOCKED_SCOUT, 'recruteur', {
    profileVerified: true,
    profileVerificationStatus: 'verified',
  }));
  await setDoc(doc(db, 'users', PASS3_BLOCKED_PLAYER), profile(PASS3_BLOCKED_PLAYER, 'joueur', {
    profileSubmittedAt: new Date(),
  }));
  await setDoc(doc(db, 'blocks', `${PASS3_BLOCKED_PLAYER}_${PASS3_BLOCKED_SCOUT}`), {
    blockerUid: PASS3_BLOCKED_PLAYER,
    blockedUid: PASS3_BLOCKED_SCOUT,
  });
  await setDoc(doc(db, 'events', PASS3_EVENT), {
    organisateur: { uid: DISABLED },
  });
  await uploadBytes(
    ref(ctx.storage(), `cvs/${PASS3_BLOCKED_PLAYER}/cv_1.pdf`),
    bytes(256),
    PDF,
  );
  await uploadBytes(
    ref(ctx.storage(), `identityDocuments/${PASS3_BLOCKED_PLAYER}/passport_1.jpg`),
    bytes(256),
    JPEG,
  );
  await uploadBytes(
    ref(ctx.storage(), `eventFlyers/${PASS3_EVENT}`),
    bytes(256),
    JPEG,
  );
});

const blockedScoutStorage = env.authenticatedContext(PASS3_BLOCKED_SCOUT).storage();
await check("un recruteur bloque ne lit pas le CV du joueur", 'deny', () =>
  getBytes(ref(blockedScoutStorage, `cvs/${PASS3_BLOCKED_PLAYER}/cv_1.pdf`)));
await check("un recruteur bloque ne lit pas le passeport du joueur", 'deny', () =>
  getBytes(ref(blockedScoutStorage, `identityDocuments/${PASS3_BLOCKED_PLAYER}/passport_1.jpg`)));
await check("un compte desactive ne lit pas un flyer d evenement", 'deny', () =>
  getBytes(ref(disabled, `eventFlyers/${PASS3_EVENT}`)));
await check("un compte desactive n ecrit pas un flyer d evenement", 'deny', () =>
  uploadBytes(ref(disabled, `eventFlyers/${PASS3_EVENT}`), bytes(256), JPEG));

/* ---------------- Everything else ---------------- */

await check("un chemin non prevu est ferme en ecriture", 'deny', () =>
  uploadBytes(ref(player, `exports/${PLAYER}.zip`), bytes(1024)));

/* ---------------- Report ---------------- */

let failed = 0;
console.log('');
for (const r of results) {
  const verdict = r.ok ? 'OK  ' : 'ECHEC';
  if (!r.ok) failed += 1;
  console.log(
    `${verdict}  [${r.expectation === 'allow' ? 'autorise' : 'refuse '}]  ${r.name}`,
  );
  if (!r.ok) console.log(`        -> ${r.error}`);
}
console.log('');
console.log(`${results.length - failed}/${results.length} conformes`);

await env.cleanup();
process.exit(failed ? 1 : 0);
