/* eslint-disable linebreak-style */
/* eslint-disable max-len */
/* eslint-disable require-jsdoc */

import {videoObjectPaths} from "./storage_download_url";
import type {UserRecord} from "firebase-admin/auth";
import {erasePrivateParticipation} from "./opportunity_participation";
import {FieldPath, Timestamp} from "firebase-admin/firestore";
import {HttpsError, onCall} from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";

import {canReviewSubmittedAccount, isSupportInvitationTarget} from "./admin_account_permissions";
import {auth, db, fieldValue, storage} from "./firebase";
import {withheldProjection} from "./public_profile_projection";
import {cvObjectPath} from "./cv_view";
import {deleteAccountAuthOrQueue} from "./account_auth_deletion";
import {readProfileAccess, writeProfileAccess} from "./profile_access_sync";
import {
  ENROLLER_ROLE, MAX_ENROLLMENT_VALIDITY_MS, OPEN_LINK_STATUSES,
  readClubEnrollmentRight,
} from "./club_enrollment";
import {cascadeClubEnrollmentRevocation} from "./club_links";
import {
  LOW_CPU_CALLABLE_OPTIONS,
  assertAdminCaller,
  assertAdminProvisionedRole,
  cloneCallableRecord,
  getOptionalString,
  getPlainObject,
  generateHostedEmailVerificationLink,
  generateHostedPasswordResetLink,
  getString,
  isManagedRole,
  isPrivilegedClaims,
  isUserNotFound,
  normalizeRole,
  privateAdminNotesRef,
  privateContactRef,
  privateGuardianConsentRef,
} from "./admin_account_support";
import {EMAIL_SECRETS, sendAccountInviteEmail} from "./email_delivery";
import {MIN_BIRTH_YEAR} from "./user_search_fields";
import {
  isBelowMinimumPlayerAge,
  isUnderEighteen,
  MINOR_CONSENT_POLICY_VERSION,
  parseManagedBirthDate,
  validateGuardianConsent,
} from "./minor_consent";
import {
  AGE_CATEGORY_CODES,
  CLUB_LEVEL_CODES,
  CONTRACT_STATUS_CODES,
  MAX_AGENT_COUNTRIES,
  MAX_NATIONALITIES,
  MAX_POSITION_CODES,
  POSITION_CODES,
  STRONG_FOOT_CODES,
  toCode,
  toCodeList,
  toCountryCode,
  toCountryCodeList,
  toSeasonHistory,
  toSeasonRecord,
} from "./football_vocabulary";

type ManagedTargetContext = {
  uid: string;
  userRef: FirebaseFirestore.DocumentReference;
  userData: Record<string, unknown>;
  userRecord: UserRecord | null;
  role: string;
  createdByAdmin: boolean;
};

type ManagedAccountSummary = {
  uid: string;
  email: string;
  role: string;
  createdByAdmin: boolean;
  estActif: boolean;
  authDisabled: boolean;
};

function readBoolean(data: Record<string, unknown>, key: string): boolean {
  return data[key] === true;
}

function getTargetUid(data: unknown): string {
  const uid = getString(data, "uid");
  if (!uid) {
    throw new HttpsError("invalid-argument", "uid est requis.");
  }
  return uid;
}

async function loadManagedTarget(uid: string): Promise<ManagedTargetContext> {
  const userRef = db.collection("users").doc(uid);
  const userSnap = await userRef.get();

  if (!userSnap.exists) {
    throw new HttpsError("not-found", "Compte utilisateur introuvable.");
  }

  const userData = userSnap.data() ?? {};
  const role = normalizeRole(getString(userData, "role"));
  const createdByAdmin = userData["createdByAdmin"] === true;

  let userRecord: UserRecord | null = null;
  try {
    userRecord = await auth.getUser(uid);
  } catch (error) {
    if (!isUserNotFound(error)) {
      logger.error("managed target auth lookup failed", error);
      throw error;
    }
  }

  return {
    uid,
    userRef,
    userData,
    userRecord,
    role,
    createdByAdmin,
  };
}

function assertManagedTarget(target: ManagedTargetContext): void {
  if (!target.createdByAdmin && !isManagedRole(target.role)) {
    throw new HttpsError(
      "failed-precondition",
      "Ce compte n’est pas un compte géré par l’administration.",
    );
  }
}

function assertSafeAdminMutation(
  target: ManagedTargetContext,
  adminUid: string,
): void {
  if (target.uid == adminUid) {
    throw new HttpsError(
      "failed-precondition",
      "Vous ne pouvez pas administrer votre propre compte avec cette action.",
    );
  }

  if (target.role == "admin") {
    throw new HttpsError(
      "permission-denied",
      "Les comptes d administration ne peuvent pas etre modifies ici.",
    );
  }

  if (isPrivilegedClaims(target.userRecord?.customClaims)) {
    throw new HttpsError(
      "permission-denied",
      "Les comptes avec claims admin ne peuvent pas etre modifies ici.",
    );
  }
}

/** Blocks disabling, deleting or re-roling the provisioned support inbox.
 *
 * Unlike assertSafeAdminMutation, this guard does not run for every managed
 * mutation: resendManagedAccountInvite and updateManagedAccountProfile must
 * still be able to target this account (see isSupportInvitationTarget /
 * canReviewSubmittedAccount). Only the three actions below are irreversible
 * or silently platform-wide -- mediatedMessagingEnabled() requires one
 * config/messaging supportUids entry to still resolve to an active, 'fan'
 * account, and nothing else in the product surfaces that failure.
 * @param {ManagedTargetContext} target Loaded account the admin is acting on.
 */
function assertNotProtectedSupportTarget(target: ManagedTargetContext): void {
  if (isSupportInvitationTarget(target.uid, target.role, target.userRecord?.email)) {
    throw new HttpsError(
      "failed-precondition",
      "Ce compte tient la messagerie médiatisée (config/messaging). " +
        "Le désactiver ou le supprimer ici fermerait la messagerie pour " +
        "tout le monde ; voir le runbook de production pour le procéder.",
    );
  }
}

function computeAccountActiveState(
  target: ManagedTargetContext,
  options?: {
    authDisabled?: boolean;
  },
): boolean {
  const authDisabled = options?.authDisabled ?? target.userRecord?.disabled === true;
  const emailVerified =
    target.userRecord?.emailVerified ?? readBoolean(target.userData, "emailVerified");

  return !authDisabled && emailVerified;
}

function buildManagedAccountSummary(
  target: ManagedTargetContext,
  options?: {
    estActif?: boolean;
    authDisabled?: boolean;
  },
): ManagedAccountSummary {
  const email = target.userRecord?.email ??
    getString(target.userData, "email");
  const authDisabled = options?.authDisabled ?? target.userRecord?.disabled === true;
  const estActif = options?.estActif ?? computeAccountActiveState(target, {
    authDisabled,
  });

  return {
    uid: target.uid,
    email,
    role: target.role,
    createdByAdmin: target.createdByAdmin,
    estActif,
    authDisabled,
  };
}

function asRecord(value: unknown): Record<string, unknown> | null {
  if (
    typeof value === "object" &&
    value !== null &&
    !Array.isArray(value)
  ) {
    return value as Record<string, unknown>;
  }
  return null;
}

async function deleteStoragePathIfPresent(uid: string, path: string): Promise<void> {
  try {
    await storage.bucket().file(path).delete({ignoreNotFound: true});
  } catch (error) {
    if (Number((error as {code?: unknown}).code) === 404) return;
    logger.error("Account media removal must be retried", {uid, path, error});
    throw new HttpsError("unavailable", "Suppression des fichiers incomplete. Reessayez.");
  }
}

async function deleteDocsInChunks(
  refs: readonly FirebaseFirestore.DocumentReference[],
): Promise<void> {
  const chunkSize = 400;
  for (let index = 0; index < refs.length; index += chunkSize) {
    const batch = db.batch();
    const chunk = refs.slice(index, index + chunkSize);
    for (const ref of chunk) {
      batch.delete(ref);
    }
    await batch.commit();
  }
}

async function accountVideos(uid: string) {
  const [authored, featured] = await Promise.all([
    db.collection("videos").where("uid", "==", uid).get(),
    db.collection("videos").where("playerUid", "==", uid).get(),
  ]);
  return [...new Map([...authored.docs, ...featured.docs]
    .map((doc) => [doc.id, doc])).values()];
}

async function deleteManagedVideos(uid: string): Promise<void> {
  const videos = await accountVideos(uid);
  const refs: FirebaseFirestore.DocumentReference[] = [];

  for (const doc of videos) {
    refs.push(doc.ref);
    const paths = await videoObjectPaths(doc.id);
    for (const path of paths) {
      await deleteStoragePathIfPresent(uid, path);
    }
  }

  if (refs.length > 0) {
    await deleteDocsInChunks(refs);
  }
}

/** Removes tokenized media links when a managed player becomes a minor. */
/**
 * @param {string} uid Managed player UID.
 * @param {Record<string, unknown>} userData Current root profile data.
 * @return {Promise<void>} Resolves after all known public assets are removed.
 */
export async function purgeMinorPublicMedia(
  uid: string,
  userData: Record<string, unknown>,
): Promise<void> {
  const videos = await accountVideos(uid);
  const paths = new Set<string>([`profilePhotos/${uid}`]);
  for (const video of videos) {
    for (const path of await videoObjectPaths(video.id)) paths.add(path);
  }
  const cvPath = cvObjectPath(userData.cvUrl, uid, storage.bucket().name);
  if (cvPath) paths.add(cvPath);
  // A previous attempt may already have cleared cvUrl before Storage failed.
  // Enumerating the owner's namespace makes the retry complete as well.
  const [cvFiles] = await storage.bucket().getFiles({prefix: `cvs/${uid}/`});
  for (const file of cvFiles) paths.add(file.name);
  const [passportFiles] = await storage.bucket().getFiles({
    prefix: `identityDocuments/${uid}/passport_`,
  });
  for (const file of passportFiles) paths.add(file.name);

  // Firebase download tokens bypass Storage Rules, so delete the objects too.
  await Promise.all([...paths].map((path) =>
    storage.bucket().file(path).delete({ignoreNotFound: true})
  ));
  if (videos.length > 0) {
    await deleteDocsInChunks(videos.map((video) => video.ref));
  }
}

export async function completePendingMinorMediaPurge(
  uid: string,
  purge = purgeMinorPublicMedia,
  previousData: Record<string, unknown> = {},
): Promise<void> {
  const profile = await db.collection("users").doc(uid).get();
  if (!profile.exists) throw new HttpsError("not-found", "Profil introuvable.");
  if (profile.get("minorMediaPurgePending") !== true) return;
  await purge(uid, {...profile.data(), ...previousData});
  // A more recent withdrawal or profile edit requires a fresh review.
  await profile.ref.update({
    minorMediaPurgePending: false,
    minorMediaPurgedAt: fieldValue.serverTimestamp(),
  }, {lastUpdateTime: profile.updateTime!});
}

async function deleteOwnedDocs(
  collectionName: string,
  ownerField: string,
  uid: string,
): Promise<void> {
  const snapshot = await db
    .collection(collectionName)
    .where(ownerField, "==", uid)
    .get();

  const refs = snapshot.docs.map((doc) => doc.ref);
  if (refs.length > 0) {
    await deleteDocsInChunks(refs);
  }
}

// Older receipts duplicated account IDs. Restrict deletion to this subtree:
// conversation messages also use the "messages" collection group.
async function eraseLegacyReceipts(uid: string) {
  for (const field of ["senderUid", "recipientUid"]) {
    const query = db.collectionGroup("messages").where(field, "==", uid)
      .orderBy(FieldPath.documentId()).select().limit(250);
    let cursor: FirebaseFirestore.QueryDocumentSnapshot | undefined;
    for (;;) {
      const page: FirebaseFirestore.QuerySnapshot = await (
        cursor ? query.startAfter(cursor) : query
      ).get();
      const refs = page.docs.filter((doc) =>
        doc.ref.parent.parent?.parent.path === "push_message_receipts",
      ).map((doc) => doc.ref);
      if (refs.length) await deleteDocsInChunks(refs);
      if (page.size < 250) break;
      cursor = page.docs[page.size - 1];
    }
  }
}

async function deleteManagedConversations(uid: string): Promise<void> {
  const snapshot = await db
    .collection("conversations")
    .where("utilisateurIds", "array-contains", uid)
    .get();

  for (const conversationDoc of snapshot.docs) {
    const messages = await conversationDoc.ref.collection("messages").get();
    const messageRefs = messages.docs.map((doc) => doc.ref);
    if (messageRefs.length > 0) {
      await deleteDocsInChunks(messageRefs);
    }
    await db.recursiveDelete(db.collection("push_message_receipts").doc(conversationDoc.id));
    await conversationDoc.ref.delete();
  }
}

async function cleanupFollowReferences(uid: string): Promise<void> {
  const userRef = db.collection("users").doc(uid);
  const [outgoingEdges, incomingEdges] = await Promise.all([
    userRef.collection("following").get(),
    userRef.collection("followers").get(),
  ]);
  const relationTargets = new Set<string>();
  const relationFollowers = new Set<string>();

  // Consuming the source edge and decrementing the other side's counter in
  // the same transaction is what makes this resumable: a retry re-reads
  // `following`/`followers` fresh, and a relation already consumed here no
  // longer appears in that read, so it cannot be decremented a second time.
  // Without this, a partial failure that forces purgeAccountData to be
  // re-run finds the same "active" edges again and applies another -1.
  for (const edge of outgoingEdges.docs) {
    const targetUid = edge.id;
    relationTargets.add(targetUid);
    const targetRef = db.collection("users").doc(targetUid);
    const sourceEdgeRef = edge.ref;
    await db.runTransaction(async (tx) => {
      const [sourceEdge, targetSnap] = await Promise.all([
        tx.get(sourceEdgeRef),
        tx.get(targetRef),
      ]);
      if (!sourceEdge.exists) return;
      tx.delete(targetRef.collection("followers").doc(uid));
      tx.delete(sourceEdgeRef);
      if (sourceEdge.get("active") === true && targetSnap.exists) {
        tx.update(targetRef, {
          followers: fieldValue.increment(-1),
          updatedAt: fieldValue.serverTimestamp(),
        });
      }
    });
  }

  for (const edge of incomingEdges.docs) {
    const followerUid = edge.id;
    relationFollowers.add(followerUid);
    const followerRef = db.collection("users").doc(followerUid);
    const sourceEdgeRef = edge.ref;
    await db.runTransaction(async (tx) => {
      const [sourceEdge, followerSnap] = await Promise.all([
        tx.get(sourceEdgeRef),
        tx.get(followerRef),
      ]);
      if (!sourceEdge.exists) return;
      tx.delete(followerRef.collection("following").doc(uid));
      tx.delete(sourceEdgeRef);
      if (sourceEdge.get("active") === true && followerSnap.exists) {
        tx.update(followerRef, {
          followings: fieldValue.increment(-1),
          updatedAt: fieldValue.serverTimestamp(),
        });
      }
    });
  }

  // Compatibility while the one-time array migration is still running.
  const followersSnapshot = await db
    .collection("users")
    .where("followersList", "array-contains", uid)
    .get();

  for (const doc of followersSnapshot.docs) {
    // FieldValue.increment is commutative and applied server-side, unlike
    // a computed followers = count - 1 from a snapshot read here: that
    // read-then-write pattern loses updates if a followUser/unfollowUser
    // transaction (see follow_actions.ts) commits against the same doc
    // between this read and this write.
    await doc.ref.update({
      followersList: fieldValue.arrayRemove(uid),
      ...(relationTargets.has(doc.id) ? {} : {
        followers: fieldValue.increment(-1),
      }),
      updatedAt: fieldValue.serverTimestamp(),
    });
  }

  const followingsSnapshot = await db
    .collection("users")
    .where("followingsList", "array-contains", uid)
    .get();

  for (const doc of followingsSnapshot.docs) {
    await doc.ref.update({
      followingsList: fieldValue.arrayRemove(uid),
      ...(relationFollowers.has(doc.id) ? {} : {
        followings: fieldValue.increment(-1),
      }),
      updatedAt: fieldValue.serverTimestamp(),
    });
  }
}

// Historical participants are maps, so Firestore cannot query their nested UID
// with array-contains. Project just the relevant fields and page by document ID.
async function eraseOpportunityReferences(uid: string, collection: string, fields: string[]) {
  const query = db.collection(collection).orderBy(FieldPath.documentId())
    .select(...fields, "viewedBy", "privateParticipation").limit(100);
  const user = db.collection("users").doc(uid);
  const progress = user.collection("server_jobs").doc("opportunity_erasure");
  let cursor: string | undefined = (await progress.get()).get(collection);
  for (;;) {
    const page = await (cursor ? query.startAfter(cursor) : query).get();
    await Promise.all(page.docs.map(async (doc) => {
      if (doc.get("privateParticipation") === true) {
        await erasePrivateParticipation(doc.ref, uid);
        return;
      }
      const patch: FirebaseFirestore.UpdateData<FirebaseFirestore.DocumentData> = {};
      for (const field of fields) {
        const entries: unknown = doc.get(field);
        if (!Array.isArray(entries)) continue;
        const owned = entries.filter((entry) => entry === uid || entry?.uid === uid);
        if (owned.length) patch[field] = fieldValue.arrayRemove(...owned);
      }
      if (Array.isArray(doc.get("viewedBy")) && doc.get("viewedBy").includes(uid)) {
        patch.viewedBy = fieldValue.arrayRemove(uid);
      }
      if (Object.keys(patch).length) {
        try {
          await doc.ref.update(patch, {lastUpdateTime: doc.updateTime!});
        } catch (error) {
          const code = (error as {code?: number}).code;
          if (code === 9) {
            // Retry the scan with a fresh snapshot after a concurrent change.
            throw new HttpsError("unavailable", "Effacement à reprendre.");
          }
          if (code !== 5) throw error;
        }
      }
    }));
    if (page.size < 100) return;
    cursor = page.docs[page.docs.length - 1].id;
    const lastId = cursor;
    await db.runTransaction(async (tx) => {
      const [profile, checkpoint] = await tx.getAll(user, progress);
      if (profile.exists && (!checkpoint.get(collection) || checkpoint.get(collection) < lastId)) {
        tx.set(progress, {[collection]: lastId}, {merge: true});
      }
    });
  }
}

/**
 * Erases every document and storage object an account owns, then the account
 * document itself. Does NOT touch Firebase Auth — callers decide that.
 *
 * Shared by the admin path (deleteManagedAccount) and the user-initiated path
 * (deleteOwnAccount in account_deletion_actions.ts). It has to live on the
 * server for both: cleanupFollowReferences() writes to *other* users'
 * documents, which Security Rules forbid to any client
 * (`allow update: if isOwner(userId)`). The mobile app used to attempt that
 * cascade itself and swallow the resulting permission-denied, so a user who
 * deleted their own account stayed in everybody else's followersList with
 * their follower counts left over-counted.
 *
 * @param {string} uid Account whose data is being erased.
 * @return {Promise<void>} Resolves once every owned document is gone.
 */
export async function purgeAccountData(uid: string): Promise<void> {
  const user = db.collection("users").doc(uid);
  await db.runTransaction(async (tx) => {
    if (!(await tx.get(user)).exists) return;
    tx.update(user, {
      accountErasurePending: true,
      profilePublic: false,
      isSearchable: false,
    });
    tx.delete(db.collection("public_profiles").doc(uid));
  });
  await Promise.all([
    deleteOwnedDocs("push_campaigns", "senderUid", uid),
    eraseLegacyReceipts(uid),
    eraseOpportunityReferences(uid, "offres", ["candidats", "participants", "applications"]),
    eraseOpportunityReferences(uid, "events", ["participants", "inscrits", "candidats"]),
  ]);
  await deleteManagedVideos(uid);
  const bucket = storage.bucket();
  const [offers, events] = await Promise.all([
    db.collection("offres").where("recruteur.uid", "==", uid).get(),
    db.collection("events").where("organisateur.uid", "==", uid).get(),
  ]);
  for (const offer of offers.docs) {
    await Promise.all([
      bucket.deleteFiles({prefix: `offerAttachments/${offer.id}/`}),
      bucket.deleteFiles({prefix: `offres/${offer.id}/`}),
    ]);
    await db.recursiveDelete(offer.ref);
  }
  for (const event of events.docs) {
    await Promise.all([
      deleteStoragePathIfPresent(uid, `eventFlyers/${event.id}`),
      bucket.deleteFiles({prefix: `eventFlyers/${event.id}/`}),
    ]);
    await db.recursiveDelete(event.ref);
  }
  await deleteManagedConversations(uid);
  await Promise.all([
    deleteOwnedDocs("contact_intakes", "requesterUid", uid),
    deleteOwnedDocs("contact_intakes", "targetUid", uid),
    deleteOwnedDocs("contact_leak_reports", "ownerUid", uid),
    deleteOwnedDocs("blocks", "blockerUid", uid),
    deleteOwnedDocs("blocks", "blockedUid", uid),
  ]);
  await cleanupFollowReferences(uid);
  await deleteOwnedDocs("player_club_links", "playerUid", uid);
  // Closing a club also closes its links without erasing a different club.
  const clubLinks = await db.collection("player_club_links")
    .where("clubUid", "==", uid).get();
  for (const link of clubLinks.docs) {
    await db.runTransaction(async (tx) => {
      const playerRef = db.collection("users")
        .doc(String(link.get("playerUid")));
      const player = await tx.get(playerRef);
      if (player.get("clubAffiliation.linkId") === link.id) {
        tx.update(playerRef, {
          clubAffiliation: fieldValue.delete(),
          currentClubName: fieldValue.delete(),
          ...(isProfileCurrentlyVerified(player.data() ?? {}) ? {
            profileVerified: false,
            profileVerificationStatus: "pending",
            profileVerificationUpdatedAt: fieldValue.serverTimestamp(),
            profileVerificationUpdatedBy: "system",
            profileVerificationInvalidatedAt: fieldValue.serverTimestamp(),
            profileVerificationInvalidatedBy: "system",
            profileVerificationInvalidationReason: "club_account_deleted",
          } : {}),
          updatedAt: fieldValue.serverTimestamp(),
        });
      }
      tx.delete(link.ref);
    });
  }
  // Un joueur gere n'a pas de player_club_links : sa propre quarantaine
  // vit dans managed_player_declarations, a nettoyer de la meme facon
  // quand c'est lui qui est supprime.
  await deleteOwnedDocs(
    "managed_player_declarations", "managedPlayerUid", uid,
  );
  // Fermer une structure met aussi fin a la gestion de ses joueurs geres :
  // sans ce geste, leur document resterait avec un managedByClubUid
  // pointant vers un compte qui n'existe plus, et plus personne -- ni la
  // structure disparue, ni une autre -- ne pourrait plus jamais le
  // retirer. Archive comme archiveManagedPlayer le ferait, pas une
  // suppression : la fiche du joueur reste un enregistrement d'Adfoot,
  // meme quand la structure qui l'a declaree disparait. L'historique de
  // ses declarations reste donc intact, lui.
  const managedPlayers = await db.collection("users")
    .where("managedByClubUid", "==", uid)
    .where("isManagedProfile", "==", true)
    .get();
  for (const managedPlayer of managedPlayers.docs) {
    const managedPlayerUid = managedPlayer.id;
    await db.runTransaction(async (tx) => {
      const playerRef = db.collection("users").doc(managedPlayerUid);
      const player = await tx.get(playerRef);
      if (!player.exists || player.get("managedPlayerArchived") === true) {
        return;
      }
      // Meme mirroir que archiveManagedPlayer, et pour la meme raison : la
      // structure (une autre, si celle-ci ferme) n'a que cette collection
      // pour savoir qu'un joueur gere a ete retire.
      const latestDeclaration = await tx.get(
        db.collection("managed_player_declarations")
          .where("managedPlayerUid", "==", managedPlayerUid)
          .orderBy("declaredAt", "desc")
          .limit(1),
      );
      const related = await readProfileAccess(tx, managedPlayerUid);
      const updates = {
        managedPlayerArchived: true,
        managedPlayerArchivedAt: fieldValue.serverTimestamp(),
        managedPlayerArchivedBy: "system",
        profilePublic: false,
        isSearchable: false,
        authDisabled: true,
        estActif: false,
        updatedAt: fieldValue.serverTimestamp(),
      };
      tx.update(playerRef, updates);
      tx.delete(db.collection("public_profiles").doc(managedPlayerUid));
      writeProfileAccess(
        tx, managedPlayerUid, {...player.data(), ...updates}, related,
      );
      if (!latestDeclaration.empty) {
        const declarationDoc = latestDeclaration.docs[0];
        tx.update(declarationDoc.ref, {
          managedPlayerArchived: true,
          // Meme garde-fou que archiveManagedPlayer, et pour la meme raison
          // : sans lui, une declaration encore "pending_review" au moment ou
          // sa structure ferme reste eternellement "en attente" cote
          // portail, qui refuse par ailleurs de l'examiner une fois
          // archivee.
          ...(declarationDoc.get("status") === "pending_review" ?
            {status: "withdrawn"} : {}),
          updatedAt: fieldValue.serverTimestamp(),
        });
      }
    });
  }
  // Erasure removes private identity objects too; ordinary proof retention
  // applies to reviews, not to a completed account-erasure request.
  await Promise.all([
    storage.bucket().deleteFiles({prefix: `identityDocuments/${uid}/`}),
    storage.bucket().deleteFiles({prefix: `cvs/${uid}/`}),
    storage.bucket().deleteFiles({prefix: `clubAgreements/${uid}/`}),
    storage.bucket().file(`profilePhotos/${uid}`)
      .delete({ignoreNotFound: true}),
  ]);
  await deleteOwnedDocs("contract_proof_purges", "uid", uid);

  // Deleting a document does NOT delete its subcollections in Firestore, so
  // users/{uid}/private/contact (phone, birthDate, email) and
  // private/adminNotes used to outlive the account they belong to --
  // indefinitely, and unreachable from any UI. That is a data-retention
  // defect on the exact fields that were moved into this subcollection
  // *because* they are the sensitive ones. Delete them explicitly, before
  // the parent doc, so a failure here aborts the deletion loudly instead of
  // leaving the personal data behind with the profile already gone.
  await Promise.all([
    privateContactRef(uid).delete(),
    privateAdminNotesRef(uid).delete(),
    privateGuardianConsentRef(uid).delete(),
    db.collection("user_push_tokens").doc(uid).delete(),
    db.collection("public_profiles").doc(uid).delete(),
    db.collection("contact_intake_limits").doc(uid).delete(),
    db.collection("cv_view_limits").doc(uid).delete(),
    db.collection("passport_view_limits").doc(uid).delete(),
    db.collection("log_call_limits").doc(`logClientEvents_${uid}`).delete(),
    db.collection("log_call_limits").doc(`videoActionLog_${uid}`).delete(),
    db.collection("push_call_limits").doc(`directPush_${uid}`).delete(),
    db.collection("push_call_limits").doc(`fanout_${uid}`).delete(),
  ]);

  await db.recursiveDelete(db.collection("users").doc(uid));
}

// Mirrors ownerProfileTrustFieldsChanged() in firestore.rules and
// _trustSensitiveProfileKeys in the mobile app's profile_repository.dart.
// Admin SDK writes bypass Security Rules, so that invariant (editing a
// trust-sensitive field on an already-verified profile invalidates the
// verification) has to be reimplemented here explicitly, or an admin edit
// could silently leave a stale "verified" badge on materially changed data.
export const TRUST_SENSITIVE_PROFILE_FIELDS = [
  "nom",
  "phone",
  "languages",
  "bio",
  "birthDate",
  "position",
  "team",
  "clubActuel",
  "nombreDeMatchs",
  "buts",
  "assistances",
  "performances",
  "nomClub",
  "ligue",
  "entreprise",
  "nombreDeRecrutements",
  "country",
  "city",
  "region",
  "openToOpportunities",
  "nationalities",
  "positionCodes",
  "strongFoot",
  "heightCm",
  "weightKg",
  "contractStatus",
  "contractEndDate",
  "currentClubName",
  "currentClubLevel",
  "currentSeason",
  "seasonHistory",
  "clubLevel",
  "clubAgeCategories",
  "clubFederationId",
  "agentLicenceNumber",
  "agentLicenceCountry",
  "agentCountries",
  "playerProfile",
  "clubProfile",
  "agentProfile",
  "eventOrganizerProfile",
  "photoProfil",
  "cvUrl",
];

export function isProfileCurrentlyVerified(
  data: Record<string, unknown>,
): boolean {
  return data["profileVerified"] === true ||
    data["profileVerificationStatus"] === "verified";
}

function trimmedString(value: unknown): string {
  return typeof value === "string" ? value.trim() : "";
}

// Mirrors AppUser.isMvpProfileComplete (lib/models/user.dart, both apps).
function isMvpProfileComplete(
  role: string,
  data: Record<string, unknown>,
): boolean {
  const nom = trimmedString(data["nom"]);
  if (!nom) {
    return false;
  }

  switch (role) {
  case "joueur":
    return trimmedString(data["currentClubName"]).length > 0 ||
      trimmedString(data["team"]).length > 0 ||
      trimmedString(data["clubActuel"]).length > 0;
  case "club":
    return trimmedString(data["ligue"]).length > 0;
  case "recruteur":
  case "agent":
    return trimmedString(data["entreprise"]).length > 0;
  default:
    return true;
  }
}

/**
 * Reads a birth date sent by the administration portal.
 *
 * Accepts an ISO-8601 string, epoch milliseconds, a `Date` or a `Timestamp`,
 * and returns the `Timestamp` to store -- the shape the mobile client already
 * writes, so `users/{uid}/private/contact.birthDate` keeps a single type.
 *
 * Whether a date is usable at all is delegated to `toBirthYear`, the function
 * the trigger uses to derive `birthYear`. That delegation is the whole point:
 * a date accepted here but refused there would leave the profile with no year,
 * hence out of every recruiter search, with nothing saying why.
 *
 * @param {unknown} value Raw `birthDate` from the portal.
 * @return {Timestamp | null} The value to store, or null when unusable.
 */
function toManagedBirthDate(value: unknown): Timestamp | null {
  const date = parseManagedBirthDate(value);
  if (!date) return null;
  if (isBelowMinimumPlayerAge(date)) {
    throw new HttpsError(
      "failed-precondition",
      "Adfoot accueille les joueurs à partir de 13 ans.",
    );
  }
  return Timestamp.fromDate(date);
}

function sanitizeManagedProfilePatch(
  patch: Record<string, unknown>,
): Record<string, unknown> {
  const stringFields = [
    "phone",
    "photoProfil",
    "bio",
    "country",
    "city",
    "region",
    "nomClub",
    "ligue",
    "entreprise",
    "team",
    "clubActuel",
    // `position` en texte libre a disparu avec la refonte : il est remplace
    // par `positionCodes`, valide plus bas contre la liste fermee.
    "currentClubName",
  ];

  const booleanFields = [
    "profilePublic",
    "allowMessages",
    "openToOpportunities",
    "profileVerified",
  ];

  const nonNegativeIntFields = [
    "nombreDeMatchs",
    "buts",
    "assistances",
    "nombreDeRecrutements",
  ];

  // `clubProfile`, `agentProfile` et `playerProfile` portaient du texte libre
  // et ne sont plus lus par personne. Les garder ecrivables laisserait
  // l'administration remplir des champs morts en croyant corriger une fiche.
  const mapFields: string[] = [];

  const updates: Record<string, unknown> = {};

  const rawName = patch["nom"];
  if (typeof rawName === "string" && rawName.trim()) {
    updates["nom"] = rawName.trim();
  }

  for (const field of stringFields) {
    const value = patch[field];
    if (value === null) {
      updates[field] = null;
      continue;
    }
    if (typeof value === "string") {
      updates[field] = value.trim();
    }
  }

  for (const field of booleanFields) {
    const value = patch[field];
    if (typeof value === "boolean") {
      updates[field] = value;
    }
  }

  for (const field of nonNegativeIntFields) {
    const value = patch[field];
    if (value === null) {
      updates[field] = null;
      continue;
    }
    if (typeof value === "number" && Number.isFinite(value) && value >= 0) {
      updates[field] = Math.trunc(value);
    }
  }

  const rawVerificationStatus = patch["profileVerificationStatus"];
  if (typeof rawVerificationStatus === "string") {
    const normalized = rawVerificationStatus.trim().toLowerCase();
    if (["verified", "unverified", "pending", "rejected"].includes(normalized)) {
      updates["profileVerificationStatus"] = normalized;
    }
  }

  const rawVerificationNote = patch["profileVerificationNote"];
  if (rawVerificationNote === null) {
    updates["profileVerificationNote"] = null;
  } else if (typeof rawVerificationNote === "string") {
    const normalized = rawVerificationNote.trim();
    if (normalized) {
      updates["profileVerificationNote"] = normalized.slice(0, 500);
    }
  }

  const rawLanguages = patch["languages"];
  if (Array.isArray(rawLanguages)) {
    updates["languages"] = rawLanguages
      .map((entry) => entry?.toString().trim() ?? "")
      .filter((entry) => entry.length > 0);
  }

  for (const field of mapFields) {
    const value = patch[field];
    if (value === null) {
      updates[field] = null;
      continue;
    }
    const record = asRecord(value);
    if (record) {
      updates[field] = cloneCallableRecord(record);
    }
  }

  // `birthDate` ne vit pas sur la fiche publique mais dans
  // users/{uid}/private/contact ; la transaction plus bas l'y route, comme
  // `phone`. Le portail ne pouvait pas le corriger, et c'est le champ dont
  // l'absence rend un dossier introuvable : `birthYear` en est derive, et
  // `computeIsSearchable` refuse une annee nulle.
  //
  // Une date refusee leve, la ou les autres champs invalides sont ignores en
  // silence. La difference est voulue : un echec silencieux laisserait
  // l'administration croire la fiche reparee alors qu'elle reste invisible,
  // ce qui est exactement le defaut que cette correction existe pour fermer.
  if ("birthDate" in patch) {
    const rawBirthDate = patch["birthDate"];
    if (rawBirthDate === null) {
      updates["birthDate"] = null;
    } else {
      const birthDate = toManagedBirthDate(rawBirthDate);
      if (!birthDate) {
        throw new HttpsError(
          "invalid-argument",
          `Date de naissance illisible ou hors bornes : l’année doit être comprise entre ${MIN_BIRTH_YEAR} et l’année en cours.`,
        );
      }
      updates["birthDate"] = birthDate;
    }
  }

  applyFootballFields(patch, updates);

  return updates;
}

/**
 * Les faits footballistiques corrigeables par l'administration.
 *
 * Chacun est valide contre la liste fermee correspondante, et c'est le seul
 * endroit ou cette validation existe pour le portail : le SDK Admin contourne
 * firestore.rules, donc rien d'autre n'empeche d'ecrire « Defense » dans un
 * champ que le mobile lit comme nul.
 *
 * `birthYear` et `isSearchable` n'y sont pas : ils sont derives par
 * `user_search_fields.ts` et une valeur ecrite a la main serait ecrasee a la
 * premiere ecriture suivante -- ce qui se lirait comme un bug plutot que comme
 * la regle.
 *
 * @param {Record<string, unknown>} patch The raw patch from the admin portal.
 * @param {Record<string, unknown>} updates The sanitised patch being built.
 */
function applyFootballFields(
  patch: Record<string, unknown>,
  updates: Record<string, unknown>,
): void {
  const codeLists: Array<[string, readonly string[], number]> = [
    ["positionCodes", POSITION_CODES, MAX_POSITION_CODES],
    ["clubAgeCategories", AGE_CATEGORY_CODES, AGE_CATEGORY_CODES.length],
  ];

  for (const [field, codes, max] of codeLists) {
    if (field in patch) {
      updates[field] = toCodeList(codes, patch[field], max);
    }
  }

  const singleCodes: Array<[string, readonly string[]]> = [
    ["strongFoot", STRONG_FOOT_CODES],
    ["contractStatus", CONTRACT_STATUS_CODES],
    ["currentClubLevel", CLUB_LEVEL_CODES],
    ["clubLevel", CLUB_LEVEL_CODES],
  ];

  for (const [field, codes] of singleCodes) {
    if (field in patch) {
      updates[field] = toCode(codes, patch[field]);
    }
  }

  if ("contractEndDate" in patch) {
    const raw = patch["contractEndDate"];
    if (raw === null || raw === "") {
      updates["contractEndDate"] = null;
    } else {
      const parsed = parseManagedBirthDate(raw);
      if (!parsed) {
        throw new HttpsError(
          "invalid-argument",
          "Date de fin de contrat invalide.",
        );
      }
      updates["contractEndDate"] = Timestamp.fromDate(
        new Date(Date.UTC(
          parsed.getUTCFullYear(),
          parsed.getUTCMonth(),
          parsed.getUTCDate(),
        )),
      );
    }
  }

  // La saison en cours et le parcours.
  //
  // Ni l'une ni l'autre n'etait corrigeable par l'administration : un dossier
  // dont les statistiques etaient fausses n'avait aucun recours, alors que
  // c'est precisement ce qu'un recruteur signale. Chaque champ passe par la
  // meme validation que le reste -- le SDK Admin ne voit pas firestore.rules.
  if ("currentSeason" in patch) {
    updates["currentSeason"] = toSeasonRecord(patch["currentSeason"]);
  }

  if ("seasonHistory" in patch) {
    updates["seasonHistory"] = toSeasonHistory(patch["seasonHistory"]);
  }

  if ("nationalities" in patch) {
    updates["nationalities"] = toCountryCodeList(
      patch["nationalities"],
      MAX_NATIONALITIES,
    );
  }

  if ("agentCountries" in patch) {
    updates["agentCountries"] = toCountryCodeList(
      patch["agentCountries"],
      MAX_AGENT_COUNTRIES,
    );
  }

  if ("agentLicenceCountry" in patch) {
    updates["agentLicenceCountry"] = toCountryCode(patch["agentLicenceCountry"]);
  }

  for (const field of ["agentLicenceNumber", "clubFederationId"]) {
    const value = patch[field];
    if (value === null) {
      updates[field] = null;
    } else if (typeof value === "string") {
      updates[field] = value.trim() || null;
    }
  }

  // Bornes humaines : une taille hors de cet intervalle ne decrit aucun
  // joueur, et l'accepter fausserait un filtre par gabarit.
  const bounded: Array<[string, number, number]> = [
    ["heightCm", 120, 230],
    ["weightKg", 30, 150],
  ];

  for (const [field, min, max] of bounded) {
    const value = patch[field];
    if (value === null) {
      updates[field] = null;
      continue;
    }
    if (typeof value === "number" && Number.isFinite(value)) {
      const rounded = Math.trunc(value);
      if (rounded >= min && rounded <= max) {
        updates[field] = rounded;
      }
    }
  }
}

export const disableManagedAccountAuth = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const uid = getTargetUid(request.data);
    const reason = getOptionalString(request.data, "reason");

    const target = await loadManagedTarget(uid);
    assertSafeAdminMutation(target, adminUid);
    assertNotProtectedSupportTarget(target);

    if (!target.userRecord) {
      throw new HttpsError(
        "not-found",
        "Le compte Auth associe est introuvable.",
      );
    }

    const alreadyDisabled = target.userRecord.disabled === true;

    await db.runTransaction(async (disableBatch) => {
      const current = await disableBatch.get(target.userRef);
      const related = await readProfileAccess(disableBatch, uid);
      if (!current.exists) {
        throw new HttpsError("not-found", "Compte introuvable.");
      }
      disableBatch.set(target.userRef, {
        estActif: false,
        authDisabled: true,
        authDisabledBy: adminUid,
        authDisabledAt: fieldValue.serverTimestamp(),
        updatedAt: fieldValue.serverTimestamp(),
      }, {merge: true});
      disableBatch.set(privateContactRef(uid), {
        authDisabledReason: reason ?? fieldValue.delete(),
      }, {merge: true});
      // Masquer immediatement, dans la meme transaction, plutot que
      // d'attendre le trigger asynchrone -- voir le commentaire plus bas
      // sur l'ordre des ecritures. Un adulte desactive est withheld (voir
      // withheldProjection() dans public_profile_projection.ts) ; un mineur
      // reste une absence pure, exactement comme avant ce lot : sa
      // publication exige deja minorProfileApproved, une decision
      // d'administration plus forte que ce simple interrupteur.
      const currentData = current.data() ?? {};
      if (currentData["isMinorProfile"] === true) {
        disableBatch.delete(db.collection("public_profiles").doc(uid));
      } else {
        disableBatch.set(db.collection("public_profiles").doc(uid), {
          ...withheldProjection(
            uid, "account_disabled", getString(currentData, "role"),
          ),
          updatedAt: fieldValue.serverTimestamp(),
        });
      }
      writeProfileAccess(disableBatch, uid, {
        ...current.data(), estActif: false, authDisabled: true,
      }, related);
    });

    // Meme ordre que enableManagedAccountAuth : la transaction Firestore
    // commite avant la mutation Auth, pour qu'un document supprime entre la
    // lecture initiale et la transaction echoue sans laisser l'identite Auth
    // desactivee orpheline.
    if (!alreadyDisabled) {
      await auth.updateUser(uid, {disabled: true});
    }

    return {
      success: true,
      code: alreadyDisabled ?
        "managed_account_auth_already_disabled" :
        "managed_account_auth_disabled",
      message: alreadyDisabled ?
        "Le compte Auth était déjà désactivé." :
        "Le compte Auth a été désactivé.",
      data: buildManagedAccountSummary(target, {
        estActif: false,
        authDisabled: true,
      }),
    };
  },
);

async function assertMinorAccessApproved(uid: string, data: FirebaseFirestore.DocumentData) {
  const contact = await privateContactRef(uid).get();
  const birth = parseManagedBirthDate(contact.get("birthDate"));
  if (data.isMinorProfile || data.minorProtectionRequired || (birth && isUnderEighteen(birth))) {
    const guardian = await privateGuardianConsentRef(uid).get();
    if (data.minorProfileApproved !== true || guardian.get("status") !== "admin_recorded") {
      throw new HttpsError("failed-precondition", "Enregistrez d’abord l’accord parental.");
    }
  }
}

export const enableManagedAccountAuth = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const uid = getTargetUid(request.data);

    const target = await loadManagedTarget(uid);
    assertSafeAdminMutation(target, adminUid);

    if (!target.userRecord) {
      throw new HttpsError(
        "not-found",
        "Le compte Auth associe est introuvable.",
      );
    }

    const alreadyEnabled = target.userRecord.disabled !== true;
    const estActif = computeAccountActiveState(target, {
      authDisabled: false,
    });

    await db.runTransaction(async (enableBatch) => {
      const current = await enableBatch.get(target.userRef);
      if (!current.exists) {
        throw new HttpsError("not-found", "Compte introuvable.");
      }
      const currentData = current.data() ?? {};
      const contact = await enableBatch.get(privateContactRef(uid));
      const guardian = await enableBatch.get(privateGuardianConsentRef(uid));
      const birth = parseManagedBirthDate(contact.get("birthDate"));
      const isMinor = currentData.isMinorProfile === true ||
        currentData.minorProtectionRequired === true ||
        (birth != null && isUnderEighteen(birth));
      if (isMinor &&
        (currentData.minorProfileApproved !== true ||
          guardian.get("status") !== "admin_recorded")) {
        throw new HttpsError(
          "failed-precondition",
          "Enregistrez d’abord l’accord parental.",
        );
      }
      const related = await readProfileAccess(enableBatch, uid);
      enableBatch.set(target.userRef, {
        estActif,
        authDisabled: false,
        authDisabledBy: fieldValue.delete(),
        authDisabledAt: fieldValue.delete(),
        updatedByAdmin: adminUid,
        updatedAt: fieldValue.serverTimestamp(),
      }, {merge: true});
      enableBatch.set(privateContactRef(uid), {
        authDisabledReason: fieldValue.delete(),
      }, {merge: true});
      writeProfileAccess(enableBatch, uid, {
        ...currentData, estActif, authDisabled: false,
      }, related);
    });

    if (!alreadyEnabled) {
      await auth.updateUser(uid, {disabled: false});
    }

    return {
      success: true,
      code: alreadyEnabled ?
        "managed_account_auth_already_enabled" :
        "managed_account_auth_enabled",
      message: alreadyEnabled ?
        "Le compte Auth était déjà actif." :
        "Le compte Auth a été réactivé.",
      data: buildManagedAccountSummary(target, {
        estActif,
        authDisabled: false,
      }),
    };
  },
);

export const resendManagedAccountInvite = onCall(
  {...LOW_CPU_CALLABLE_OPTIONS, secrets: EMAIL_SECRETS},
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const uid = getTargetUid(request.data);

    const target = await loadManagedTarget(uid);
    assertSafeAdminMutation(target, adminUid);
    if (!isSupportInvitationTarget(uid, target.role, target.userRecord?.email)) {
      assertManagedTarget(target);
    }

    const email = target.userRecord?.email;
    if (!email) {
      throw new HttpsError(
        "failed-precondition",
        "Le compte cible ne contient pas d’e-mail exploitable.",
      );
    }

    if (target.userData.minorMediaPurgePending === true) {
      try {
        await completePendingMinorMediaPurge(uid);
      } catch (error) {
        logger.error("invite deferred during minor media purge", {uid, error});
        throw new HttpsError("failed-precondition",
          "Le traitement des médias reste en attente. Réessayez le renvoi de l’invitation.");
      }
    }
    await assertMinorAccessApproved(uid, target.userData);
    if (target.userRecord?.disabled || target.userData.authDisabled === true) {
      throw new HttpsError("failed-precondition", "Activez le compte avant de renvoyer l’invitation.");
    }
    const passwordSetupLink = await generateHostedPasswordResetLink(email);
    const emailVerificationLink =
      target.userRecord?.emailVerified === true ?
        null :
        await generateHostedEmailVerificationLink(email);

    await db.runTransaction(async (tx) => {
      const current = await tx.get(target.userRef);
      if (!current.exists) throw new HttpsError("not-found", "Profil introuvable.");
      if (current.get("authDisabled") === true ||
          ((current.get("isMinorProfile") || current.get("minorProtectionRequired")) &&
           current.get("minorProfileApproved") !== true)) {
        throw new HttpsError("failed-precondition", "Invitation suspendue.");
      }
      if (current.get("minorMediaPurgePending") === true) {
        throw new HttpsError("failed-precondition",
          "Le traitement des médias est en attente. Réessayez le renvoi de l’invitation.");
      }
      tx.update(target.userRef, {
        invitedBy: adminUid,
        invitedAt: fieldValue.serverTimestamp(),
        lastInviteAt: fieldValue.serverTimestamp(),
        updatedAt: fieldValue.serverTimestamp(),
      });
    });

    // Same contract as provisioning: the links are returned whatever the
    // relay does, so "renvoyer l'invitation" degrades to what it does today
    // rather than failing.
    const invite = await sendAccountInviteEmail({
      to: email,
      displayName:
        target.userRecord?.displayName ?? getString(target.userData, "nom"),
      passwordSetupLink,
      emailVerificationLink,
      resend: true,
    });

    return {
      success: true,
      code: "managed_account_invite_resent",
      message: invite.sent ?
        "Invitation envoyée par e-mail." :
        "Liens d invitation regeneres.",
      data: {
        ...buildManagedAccountSummary(target),
        // loadManagedTarget above throws "not-found" otherwise: this
        // callable only ever runs against an account that already exists,
        // unlike provisionManagedAccount which can go either way. The admin
        // portal keys its "Activation" vs "Réactivation" wording on this
        // flag (see ManagedAccountProvisionResult on the admin side).
        existingUser: true,
        passwordSetupLink,
        emailVerificationLink,
        inviteEmailSent: invite.sent,
        inviteEmailReason: invite.reason ?? null,
      },
    };
  },
);

export const changeManagedAccountRole = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const uid = getTargetUid(request.data);
    const nextRole = assertAdminProvisionedRole(
      getString(request.data, "newRole") || getString(request.data, "role"),
    );

    const target = await loadManagedTarget(uid);
    assertSafeAdminMutation(target, adminUid);
    assertManagedTarget(target);

    // provisionManagedAccount enforces this at creation time, but a role
    // change bypassed it entirely: a fan/club account with no birthDate on
    // file could become "joueur" with the under-12 floor never checked.
    // Reuses the existing profile's birthDate rather than asking the admin
    // portal for a new one — set it via updateManagedAccountProfile first
    // if it is missing.
    const previousRole = await db.runTransaction(async (tx) => {
      const current = await tx.get(target.userRef);
      const contact = await tx.get(privateContactRef(uid));
      if (!current.exists) {
        throw new HttpsError("not-found", "Compte introuvable.");
      }
      const role = normalizeRole(String(current.get("role") ?? ""));
      if (role === nextRole) return role;
      if (current.get("isManagedProfile") === true ||
          current.get("accountErasurePending") === true) {
        throw new HttpsError("failed-precondition",
          "Ce profil ne peut pas changer de rôle.");
      }
      if (role === "club") {
        const roster = await tx.get(db.collection("users")
          .where("managedByClubUid", "==", uid)
          .where("isManagedProfile", "==", true)
          .where("managedPlayerArchived", "==", false).limit(1));
        if (!roster.empty) {
          throw new HttpsError("failed-precondition",
            "Ce club gère encore des joueurs. Vérifiez son effectif.");
        }
      }
      const openLinks = await tx.get(db.collection("player_club_links")
        .where(role === "club" ? "clubUid" : "playerUid", "==", uid)
        .where("status", "in", OPEN_LINK_STATUSES).limit(1));
      if (!openLinks.empty) {
        throw new HttpsError("failed-precondition",
          "Clore les rattachements en cours avant de changer le role.");
      }
      if (nextRole === "joueur") {
        const birthDate = parseManagedBirthDate(contact.get("birthDate"));
        if (!birthDate) {
          throw new HttpsError(
            "failed-precondition",
            "Une date de naissance valide est requise avant de passer ce " +
            "compte en joueur. Renseignez-la via \"Modifier le profil\" " +
            "puis réessayez.",
          );
        }
        if (isBelowMinimumPlayerAge(birthDate)) {
          throw new HttpsError(
            "failed-precondition",
            "Adfoot accueille les joueurs à partir de 13 ans.",
          );
        }
      }

      const related = await readProfileAccess(tx, uid);
      const updates = {
        role: nextRole,
        ...(isProfileCurrentlyVerified(current.data() ?? {}) ? {
          profileVerified: false,
          profileVerificationStatus: "pending",
          profileVerificationUpdatedAt: fieldValue.serverTimestamp(),
          profileVerificationUpdatedBy: adminUid,
          profileVerificationInvalidatedAt: fieldValue.serverTimestamp(),
          profileVerificationInvalidatedBy: adminUid,
          profileVerificationInvalidationReason: "profile_updated_by_admin",
        } : {}),
        ...(nextRole !== "club" ? {clubEnrollment: fieldValue.delete()} : {}),
        createdByAdmin: true,
        roleChangedBy: adminUid,
        roleChangedAt: fieldValue.serverTimestamp(),
        updatedAt: fieldValue.serverTimestamp(),
      };
      tx.update(target.userRef, updates);
      writeProfileAccess(tx, uid, {...current.data(), ...updates}, related);
      return role;
    });
    const roleChanged = previousRole !== nextRole;

    return {
      success: true,
      code: roleChanged ?
        "managed_account_role_changed" :
        "managed_account_role_unchanged",
      message: roleChanged ?
        "Rôle du compte mis à jour." :
        "Le compte possède déjà ce rôle.",
      data: {
        ...buildManagedAccountSummary(target),
        previousRole,
        role: nextRole,
      },
    };
  },
);

/**
 * Mirror the current permission on the approved card used by the club,
 * including when a newer sports correction is still pending.
 * @param {FirebaseFirestore.Transaction} tx Profile transaction.
 * @param {string} uid Managed player's identifier.
 * @param {boolean} allowed Current permission for video uploads.
 */
async function syncManagedMediaPermission(
  tx: FirebaseFirestore.Transaction, uid: string, allowed: boolean,
) {
  const approvals = await tx.get(db.collection("managed_player_declarations")
    .where("managedPlayerUid", "==", uid)
    .where("status", "==", "approved")
    .select("declaredAt", "mediaAllowed"));
  const latest = approvals.docs.sort((a, b) =>
    (b.get("declaredAt")?.toMillis() ?? 0) - (a.get("declaredAt")?.toMillis() ?? 0) ||
    b.id.localeCompare(a.id))[0];
  if (latest && latest.get("mediaAllowed") !== allowed) {
    tx.update(latest.ref, {mediaAllowed: allowed, updatedAt: fieldValue.serverTimestamp()});
  }
}

export const updateManagedAccountProfile = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const uid = getTargetUid(request.data);
    const rawPatch =
      getPlainObject(request.data, "patch") ??
      getPlainObject(request.data, "data");

    if (!rawPatch) {
      throw new HttpsError(
        "invalid-argument",
        "Un objet patch ou data est requis.",
      );
    }

    const target = await loadManagedTarget(uid);
    assertSafeAdminMutation(target, adminUid);
    if (!canReviewSubmittedAccount(target.role, target.userData, rawPatch)) {
      assertManagedTarget(target);
    }

    const sanitizedPatch = sanitizeManagedProfilePatch(rawPatch);
    if (
      target.role === "joueur" &&
      Object.prototype.hasOwnProperty.call(sanitizedPatch, "birthDate") &&
      sanitizedPatch.birthDate === null
    ) {
      throw new HttpsError(
        "failed-precondition",
        "Une date de naissance est requise pour sécuriser le profil joueur.",
      );
    }
    const guardianConsent = rawPatch.guardianConsent == null ? null :
      validateGuardianConsent(rawPatch.guardianConsent);
    if (Object.keys(sanitizedPatch).length === 0 && !guardianConsent) {
      throw new HttpsError(
        "invalid-argument",
        "Aucun champ profil autorisé n’a été fourni.",
      );
    }

    // The read that the profileVerified/invalidation decision below depends
    // on happens inside the transaction (tx.get()), not via the
    // loadManagedTarget() snapshot taken above — otherwise a concurrent
    // write landing between that earlier read and this function's commit
    // (another admin action, or the owner editing their own profile) could
    // make the decision on stale data while still committing unconditionally.
    // sanitizedPatch is rebuilt into a fresh `updates` object on every
    // attempt so a transaction retry (Firestore retries on contention)
    // starts from the original patch instead of a previous attempt's
    // already-mutated state.
    const updatedFields = await db.runTransaction(async (tx) => {
      const freshSnap = await tx.get(target.userRef);
      if (!freshSnap.exists) {
        throw new HttpsError("not-found", "Compte utilisateur introuvable.");
      }
      const freshContactSnap = await tx.get(privateContactRef(uid));
      const related = await readProfileAccess(tx, uid);
      const freshData = freshSnap.exists ? freshSnap.data() ?? {} : {};
      const currentRole = normalizeRole(getString(freshData, "role"));
      if (currentRole !== target.role) {
        throw new HttpsError("failed-precondition",
          "Le role a change. Rechargez le profil avant de le modifier.");
      }
      if (freshData.createdByAdmin !== true && !isManagedRole(currentRole) &&
          !canReviewSubmittedAccount(currentRole, freshData, rawPatch)) {
        throw new HttpsError("failed-precondition",
          "Cette décision de certification ne correspond plus au dossier.");
      }
      const updates: Record<string, unknown> = {...sanitizedPatch};
      const nextBirthDate = "birthDate" in updates ? updates.birthDate :
        freshContactSnap.data()?.birthDate;
      const parsedBirthDate = parseManagedBirthDate(nextBirthDate);
      const isMinor = parsedBirthDate != null ?
        isUnderEighteen(parsedBirthDate) :
        freshData.isMinorProfile === true ||
          freshData.minorProtectionRequired === true;
      const birthDateChanged = "birthDate" in updates;
      if (guardianConsent && !isMinor) {
        throw new HttpsError(
          "failed-precondition",
          "L’accord parental ne peut être enregistré que pour un joueur mineur.",
        );
      }
      if (isMinor && birthDateChanged && !guardianConsent) {
        throw new HttpsError(
          "failed-precondition",
          "Enregistrez la réception de l’accord parental avant de modifier la date.",
        );
      }
      if (isMinor && guardianConsent) {
        updates["minorProfileApproved"] = true;
        updates["isMinorProfile"] = true;
        updates["allowMessages"] = false;
        updates["minorMediaConsentApproved"] = guardianConsent.mediaAllowed;
        updates["minorConsentWithdrawnAt"] = fieldValue.delete();
        updates["minorConsentWithdrawnByAdminUid"] = fieldValue.delete();
        if (
          guardianConsent.mediaAllowed !== true &&
          freshData.minorMediaConsentApproved === true
        ) {
          updates["minorMediaPurgePending"] = true;
        }
      } else if (isMinor) {
        updates["isMinorProfile"] = true;
        updates["allowMessages"] = false;
      } else if (birthDateChanged && !isMinor) {
        updates["minorProfileApproved"] = false;
        updates["isMinorProfile"] = false;
      }
      if (isMinor && (
        freshData.minorMediaPurgePending === true ||
        updates["minorMediaPurgePending"] === true ||
        (freshData.isMinorProfile !== true &&
          freshData.minorMediaConsentApproved !== true)
      )) {
        updates["photoProfil"] = "";
        updates["cvUrl"] = fieldValue.delete();
        updates["passportPhotoUrl"] = fieldValue.delete();
        updates["videosPubliees"] = [];
        updates["minorMediaPurgePending"] = true;
      }

      if (
        updates["profileVerified"] === false &&
        updates["profileVerificationStatus"] === "verified"
      ) {
        throw new HttpsError(
          "invalid-argument",
          "Statut de verification incoherent avec profileVerified=false.",
        );
      }
      if (updates["profileVerificationStatus"] === "verified") {
        updates["profileVerified"] = true;
      } else if (
        typeof updates["profileVerificationStatus"] === "string" &&
        !("profileVerified" in updates)
      ) {
        updates["profileVerified"] = false;
      }

      const adminExplicitlySetVerification =
        "profileVerified" in updates || "profileVerificationStatus" in updates;
      if (
        !adminExplicitlySetVerification &&
        isProfileCurrentlyVerified(freshData) &&
        Object.keys(updates).some((key) =>
          TRUST_SENSITIVE_PROFILE_FIELDS.includes(key)
        )
      ) {
        updates["profileVerified"] = false;
        updates["profileVerificationStatus"] = "pending";
        updates["profileVerificationInvalidatedAt"] =
          fieldValue.serverTimestamp();
        updates["profileVerificationInvalidatedBy"] = adminUid;
        updates["profileVerificationInvalidationReason"] =
          "profile_updated_by_admin";
      }

      if (updates["profileVerified"] === true) {
        if (freshData.isManagedProfile === true &&
            (freshData.profileSubmittedAt == null || freshData.managedPlayerArchived === true)) {
          throw new HttpsError("failed-precondition",
            "Validez d’abord la déclaration active dans Joueurs gérés.");
        }
        // Mirrors AppUser.canBeProfileVerifiedByAdmin on the client: that
        // check only gates which button the admin UI shows, and Admin SDK
        // writes bypass Security Rules entirely, so without this the
        // callable itself would happily verify an incomplete or inactive
        // profile if called directly.
        if (freshData.authDisabled === true || freshData.estActif === false ||
          !computeAccountActiveState({...target, userData: freshData})) {
          throw new HttpsError(
            "failed-precondition",
            "Le compte doit être actif (email vérifié, non désactivé) avant d’être certifié.",
          );
        }
        if (isMinor) {
          throw new HttpsError(
            "failed-precondition",
            "Un profil de joueur mineur ne peut pas être certifié avant ses 18 ans.",
          );
        }
        if (!isMvpProfileComplete(currentRole, {...freshData, ...updates})) {
          throw new HttpsError(
            "failed-precondition",
            "Le profil ne contient pas encore les informations minimales requises pour être certifié.",
          );
        }

        updates["profileVerificationStatus"] = "verified";
        updates["profileVerifiedBy"] = adminUid;
        updates["profileVerifiedAt"] = fieldValue.serverTimestamp();
        updates["profileVerificationUpdatedBy"] = adminUid;
        updates["profileVerificationUpdatedAt"] = fieldValue.serverTimestamp();
        updates["profileVerificationInvalidatedAt"] = fieldValue.delete();
        updates["profileVerificationInvalidatedBy"] = fieldValue.delete();
        updates["profileVerificationInvalidationReason"] = fieldValue.delete();
      } else if (updates["profileVerified"] === false) {
        updates["profileVerificationStatus"] =
          updates["profileVerificationStatus"] ?? "unverified";
        updates["profileVerifiedBy"] = fieldValue.delete();
        updates["profileVerifiedAt"] = fieldValue.delete();
        updates["profileVerificationUpdatedBy"] = adminUid;
        updates["profileVerificationUpdatedAt"] = fieldValue.serverTimestamp();
      }

      const mainDocUpdates = {...updates};
      const contactUpdates: Record<string, unknown> = {};
      const adminNotesUpdates: Record<string, unknown> = {};

      if ("phone" in mainDocUpdates) {
        contactUpdates["phone"] = mainDocUpdates["phone"];
        delete mainDocUpdates["phone"];
      }
      // Meme trajet que `phone`, et pour la meme raison : la date complete est
      // une donnee de contact. Seule l'annee, derivee par le trigger, atteint
      // la fiche publique. La laisser dans mainDocUpdates la publierait.
      if ("birthDate" in mainDocUpdates) {
        contactUpdates["birthDate"] = mainDocUpdates["birthDate"];
        delete mainDocUpdates["birthDate"];
      }
      if ("profileVerificationNote" in mainDocUpdates) {
        adminNotesUpdates["profileVerificationNote"] =
          mainDocUpdates["profileVerificationNote"];
        delete mainDocUpdates["profileVerificationNote"];
      }

      if (freshData.isManagedProfile === true && (guardianConsent || birthDateChanged)) {
        await syncManagedMediaPermission(tx, uid, !isMinor ||
          (guardianConsent?.mediaAllowed ?? freshData.minorMediaConsentApproved === true));
      }
      tx.set(target.userRef, {
        ...mainDocUpdates,
        updatedByAdmin: adminUid,
        updatedAt: fieldValue.serverTimestamp(),
      }, {merge: true});
      if (Object.keys(contactUpdates).length > 0) {
        tx.set(privateContactRef(uid), contactUpdates, {merge: true});
      }
      if (Object.keys(adminNotesUpdates).length > 0) {
        tx.set(privateAdminNotesRef(uid), adminNotesUpdates, {merge: true});
      }
      if (isMinor && guardianConsent) {
        tx.set(privateGuardianConsentRef(uid), {
          ...guardianConsent,
          status: "admin_recorded",
          consentScope: {
            footballProfileVisibleToVerifiedRecruiters: true,
            contactMediatedByAdmin: true,
            mediaAllowed: guardianConsent.mediaAllowed,
          },
          recordedByAdminUid: adminUid,
          recordedAt: fieldValue.serverTimestamp(),
          policyVersion: MINOR_CONSENT_POLICY_VERSION,
          withdrawnAt: fieldValue.delete(),
          withdrawnByAdminUid: fieldValue.delete(),
          withdrawalSource: fieldValue.delete(),
        }, {merge: true});
      }
      if (birthDateChanged && isMinor) {
        // Remove any previous adult projection in the same commit as the
        // private date and protection markers; the trigger rebuilds only the
        // limited scout projection after this transaction commits.
        tx.delete(db.collection("public_profiles").doc(uid));
      }
      writeProfileAccess(tx, uid, {
        ...freshData, ...updates, isMinorProfile: isMinor,
      }, related);

      return updates;
    });

    if (updatedFields["minorMediaPurgePending"] === true) {
      await purgeMinorPublicMedia(uid, target.userData);
      await target.userRef.update({
        minorMediaPurgePending: false,
        minorMediaPurgedAt: fieldValue.serverTimestamp(),
      });
    }

    if (typeof updatedFields["nom"] === "string" && target.userRecord) {
      await auth.updateUser(uid, {displayName: updatedFields["nom"]});
    }

    return {
      success: true,
      code: "managed_account_profile_updated",
      message: "Profil du compte géré mis à jour.",
      data: {
        ...buildManagedAccountSummary(target),
        updatedFields: Object.keys(updatedFields),
      },
    };
  },
);

/** Applies a parent/guardian withdrawal received through Adfoot support. */
export const withdrawManagedMinorConsent = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const uid = getTargetUid(request.data);
    const target = await loadManagedTarget(uid);
    assertSafeAdminMutation(target, adminUid);
    assertManagedTarget(target);
    if (target.role !== "joueur") {
      throw new HttpsError(
        "failed-precondition",
        "Le retrait parental ne concerne que les comptes joueur.",
      );
    }

    let userDataToPurge: Record<string, unknown> = target.userData;
    await db.runTransaction(async (tx) => {
      const userSnap = await tx.get(target.userRef);
      const contactSnap = await tx.get(privateContactRef(uid));
      const related = await readProfileAccess(tx, uid);
      const consentRef = privateGuardianConsentRef(uid);
      if (!userSnap.exists) {
        throw new HttpsError("not-found", "Le compte joueur est introuvable.");
      }
      const userData = userSnap.data() ?? {};
      userDataToPurge = userData;
      const birthDate = parseManagedBirthDate(contactSnap.data()?.birthDate);
      const isMinor = birthDate ? isUnderEighteen(birthDate) :
        userData.isMinorProfile === true ||
        userData.minorProtectionRequired === true;
      if (!isMinor) {
        throw new HttpsError(
          "failed-precondition",
          "Le compte n'est pas soumis aux protections parentales.",
        );
      }

      if (userData.isManagedProfile === true) {
        await syncManagedMediaPermission(tx, uid, false);
      }
      tx.set(target.userRef, {
        minorProfileApproved: false,
        minorMediaConsentApproved: false,
        isMinorProfile: true,
        allowMessages: false,
        photoProfil: "",
        cvUrl: fieldValue.delete(),
        passportPhotoUrl: fieldValue.delete(),
        videosPubliees: [],
        minorMediaPurgePending: true,
        minorConsentWithdrawnAt: fieldValue.serverTimestamp(),
        minorConsentWithdrawnByAdminUid: adminUid,
        updatedByAdmin: adminUid,
        updatedAt: fieldValue.serverTimestamp(),
      }, {merge: true});
      tx.set(consentRef, {
        status: "withdrawn",
        consentScope: {
          footballProfileVisibleToVerifiedRecruiters: false,
          contactMediatedByAdmin: true,
          mediaAllowed: false,
        },
        withdrawnAt: fieldValue.serverTimestamp(),
        withdrawnByAdminUid: adminUid,
        withdrawalSource: "parent_or_guardian_request",
      }, {merge: true});
      tx.delete(db.collection("public_profiles").doc(uid));
      writeProfileAccess(tx, uid, {...userData, isMinorProfile: true}, related);
    });

    await purgeMinorPublicMedia(uid, userDataToPurge);
    await target.userRef.update({
      minorMediaPurgePending: false,
      minorMediaPurgedAt: fieldValue.serverTimestamp(),
    });

    return {
      success: true,
      code: "managed_minor_consent_withdrawn",
      message: "Les autorisations parentales ont été retirées et les médias purgés.",
      data: {uid, minorProfileApproved: false, minorMediaConsentApproved: false},
    };
  },
);

export const deleteManagedAccount = onCall(
  {...LOW_CPU_CALLABLE_OPTIONS, timeoutSeconds: 300},
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const uid = getTargetUid(request.data);

    const target = await loadManagedTarget(uid);
    assertSafeAdminMutation(target, adminUid);
    assertNotProtectedSupportTarget(target);

    logger.info("account deletion started", {
      uid,
      role: target.role,
      deletedBy: adminUid,
    });

    await purgeAccountData(uid);

    const authDeleted = await deleteAccountAuthOrQueue(uid);

    return {
      success: true,
      code: authDeleted ? "managed_account_deleted" : "managed_account_deleted_auth_pending",
      message: authDeleted ? "Compte supprime." :
        "Donnees supprimees. Finalisation du compte en cours.",
      data: {
        uid,
        role: target.role,
        deletedBy: adminUid,
        authDeleted,
      },
    };
  },
);


/* -------------------------------------------------------------------------- */
/* DROITS D'ACCÈS ENREGISTRÉS PAR L'ADMINISTRATION                             */
/* -------------------------------------------------------------------------- */

/**
 * Les deux populations de joueurs, plus l'absence de dossier.
 *
 * Adfoot porte deux économies opposées : les joueurs sous contrat avec
 * l'agence, qui ne paient jamais rien — ni inscription ni accompagnement —, et
 * les joueurs extérieurs, libres de tout lien, qui paient les services qu'ils
 * utilisent. Les clubs et recruteurs s'abonnent.
 *
 * "none" n'est pas une troisième population : c'est l'absence de dossier, ce
 * que porte aujourd'hui chaque compte existant et ce qui doit continuer de se
 * comporter exactement comme aujourd'hui.
 */
const MEMBERSHIP_TIERS = new Set(["none", "adfoot", "external"]);

/** Durée maximale accordable en un appel : cinq ans. */
const MAX_MEMBERSHIP_VALIDITY_MS = 5 * 365 * 24 * 60 * 60 * 1000;

/**
 * Lit la date d'échéance facultative.
 *
 * @param {unknown} raw Chaîne ISO, millisecondes epoch, ou rien.
 * @return {Date | null} L'échéance, ou null pour un droit sans terme.
 */
function parseMembershipValidUntil(raw: unknown): Date | null {
  if (raw === undefined || raw === null || raw === "") return null;

  let parsed: Date | null = null;
  if (typeof raw === "number" && Number.isFinite(raw)) {
    parsed = new Date(raw);
  } else if (typeof raw === "string") {
    const candidate = new Date(raw.trim());
    if (!Number.isNaN(candidate.getTime())) parsed = candidate;
  }

  if (!parsed || Number.isNaN(parsed.getTime())) {
    throw new HttpsError(
      "invalid-argument",
      "validUntil doit être une date ISO ou un timestamp en millisecondes.",
    );
  }

  const now = Date.now();
  if (parsed.getTime() <= now) {
    throw new HttpsError(
      "invalid-argument",
      "validUntil doit être dans le futur. Pour retirer un droit, " +
        "utilisez tier: \"none\".",
    );
  }
  if (parsed.getTime() - now > MAX_MEMBERSHIP_VALIDITY_MS) {
    throw new HttpsError(
      "invalid-argument",
      "validUntil ne peut pas dépasser cinq ans.",
    );
  }

  return parsed;
}

/**
 * Lit le terme d'une habilitation a enroler, qui est obligatoire.
 *
 * Contrairement a l'abonnement, qui accepte un droit sans terme, une
 * habilitation sans date n'existe pas : elle adosse un accord signe, qui en a
 * une, et un droit que personne ne revisite finit par survivre a l'accord
 * qu'il represente.
 *
 * @param {unknown} raw Date ISO ou horodatage en millisecondes.
 * @return {Date} Terme valide.
 */
/**
 * Plafond de joueurs geres que ce club peut declarer sans compte.
 *
 * Distinct du droit d'enroler lui-meme : un club habilite a enroler des
 * joueurs a compte n'a pas automatiquement celui de declarer des joueurs
 * geres, qui engage Adfoot differemment (aucun titulaire ne peut jamais
 * confirmer ni consentir a sa place). Le plafond vient du meme accord
 * signe que le reste de l'habilitation, donc il vit dans le meme objet
 * clubEnrollment plutot que dans un second, et il se renouvelle avec elle.
 *
 * Omis a un renouvellement, il est preserve et non remis a zero : un
 * administrateur qui prolonge juste le terme ne doit pas, sans le savoir,
 * retirer la capacite de declarer de nouveaux joueurs geres.
 *
 * @param {unknown} raw Valeur fournie, ou absente.
 * @param {number} fallback Plafond actuel, lu dans la transaction.
 * @return {number} Plafond a ecrire.
 */
function parseManagedPlayerLimit(raw: unknown, fallback: number): number {
  if (raw === undefined || raw === null) return fallback;
  const parsed = Number(raw);
  if (!Number.isFinite(parsed) || !Number.isInteger(parsed) ||
    parsed < 0 || parsed > 5000) {
    throw new HttpsError(
      "invalid-argument",
      "managedPlayerLimit doit etre un entier entre 0 et 5000.",
    );
  }
  return parsed;
}

function parseEnrollmentValidUntil(raw: unknown): Date {
  if (raw === undefined || raw === null || raw === "") {
    throw new HttpsError(
      "invalid-argument",
      "validUntil est requis : une habilitation a toujours un terme.",
    );
  }

  let parsed: Date | null = null;
  if (typeof raw === "number" && Number.isFinite(raw)) {
    parsed = new Date(raw);
  } else if (typeof raw === "string") {
    const candidate = new Date(raw.trim());
    if (!Number.isNaN(candidate.getTime())) parsed = candidate;
  }

  if (!parsed || Number.isNaN(parsed.getTime())) {
    throw new HttpsError(
      "invalid-argument",
      "validUntil doit etre une date ISO ou un horodatage en millisecondes.",
    );
  }

  const now = Date.now();
  if (parsed.getTime() <= now) {
    throw new HttpsError(
      "invalid-argument",
      "validUntil doit etre dans le futur. Pour retirer le droit, " +
        "appelez avec granted: false.",
    );
  }
  if (parsed.getTime() - now > MAX_ENROLLMENT_VALIDITY_MS) {
    throw new HttpsError(
      "invalid-argument",
      "validUntil ne peut pas depasser cinq ans.",
    );
  }

  return parsed;
}

/**
 * Enregistre — ou retire — les droits d'accès d'un compte.
 *
 * Callable dédié plutôt qu'un champ ajouté à updateManagedAccountProfile :
 * ce dernier porte l'invariant d'invalidation du profil vérifié, et
 * enregistrer un paiement ne doit pas coûter son badge à un joueur. Même
 * raisonnement que pour l'acceptation des CGU.
 *
 * **Ce callable ne déplace aucun argent et ne connaît aucun prix.** Le
 * paiement a lieu hors plateforme, en espèces à l'agence, et ceci ne fait que
 * refléter la décision de l'administration pour
 * que l'application puisse en tenir compte. L'application mobile n'affiche
 * aucun prix, n'offre aucun moyen de payer et ne renvoie vers aucun : c'est ce
 * qui maintient vraie la déclaration Play Console « aucun achat intégré ».
 * Ne pas ajouter de montant à cette charge utile : le jour où un prix vit dans
 * la plateforme, cette déclaration cesse d'être vraie.
 */
export const setManagedAccountMembership = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const uid = getTargetUid(request.data);

    const tier = (getString(request.data, "tier") || "").trim().toLowerCase();
    if (!MEMBERSHIP_TIERS.has(tier)) {
      throw new HttpsError(
        "invalid-argument",
        "tier doit valoir \"adfoot\", \"external\" ou \"none\".",
      );
    }

    const reference = getString(request.data, "reference").slice(0, 120);
    const validUntil = tier === "none" ?
      null :
      parseMembershipValidUntil(
        (request.data as Record<string, unknown> | undefined)?.validUntil,
      );

    const target = await loadManagedTarget(uid);
    assertSafeAdminMutation(target, adminUid);
    assertManagedTarget(target);

    if (tier === "none") {
      // Effacé, et non ramené à une forme "expirée" : un compte sans dossier
      // doit être indiscernable d'un compte qui n'en a jamais eu, sinon chaque
      // garde-fou devrait apprendre un troisième état dont il n'a pas besoin.
      await db.runTransaction(async (tx) => {
        const current = await tx.get(target.userRef);
        if (!current.exists) {
          throw new HttpsError("not-found", "Compte introuvable.");
        }
        tx.update(target.userRef, {
          membership: fieldValue.delete(),
          membershipUpdatedAt: fieldValue.serverTimestamp(),
          membershipUpdatedBy: adminUid,
          updatedAt: fieldValue.serverTimestamp(),
        });
      });

      return {
        success: true,
        code: "managed_account_membership_cleared",
        message: "Droits retirés.",
        data: {...buildManagedAccountSummary(target), tier: "none"},
      };
    }

    await db.runTransaction(async (tx) => {
      const current = await tx.get(target.userRef);
      if (!current.exists) {
        throw new HttpsError("not-found", "Compte introuvable.");
      }
      tx.update(target.userRef, {
        membership: {
          tier,
          startedAt: fieldValue.serverTimestamp(),
          validUntil: validUntil ? Timestamp.fromDate(validUntil) : null,
          ...(reference ? {reference} : {}),
        },
        membershipUpdatedAt: fieldValue.serverTimestamp(),
        membershipUpdatedBy: adminUid,
        updatedAt: fieldValue.serverTimestamp(),
      });
    });

    return {
      success: true,
      code: "managed_account_membership_set",
      message: validUntil ?
        `Droits enregistrés jusqu'au ${validUntil.toISOString().slice(0, 10)}.` :
        "Droits enregistrés, sans terme.",
      data: {
        ...buildManagedAccountSummary(target),
        tier,
        validUntil: validUntil ? validUntil.toISOString() : null,
      },
    };
  },
);

/* -------------------------------------------------------------------------- */
/* HABILITATION A ENROLER DES JOUEURS                                         */
/* -------------------------------------------------------------------------- */

/**
 * Accorde ou retire a un club le droit de declarer ses joueurs.
 *
 * Callable distinct de setManagedAccountMembership, et la distinction est le
 * fond du sujet, pas un detail de rangement.
 *
 * L'enrolement ne s'achete pas. Un club qui declare quarante joueurs fait le
 * travail de saisie a la place d'Adfoot, et facturer ce service-la serait
 * facturer un fournisseur. L abonnement professionnel achete autre chose :
 * publier des opportunites, chercher, recevoir des mises en relation. Un club
 * peut donc declarer son effectif gratuitement et pour toujours, et payer le
 * jour ou il veut recruter.
 *
 * Ces deux habilitations ne doivent jamais se conditionner l'une l'autre, ce
 * qui est aussi la raison pour laquelle ce callable ne lit ni n ecrit
 * membership.
 *
 * Le droit ne vient jamais du role : voir club_enrollment.ts, ou
 * assertEnrollerCaller l'exige explicitement. Tous les clubs n'auront pas
 * le meme accord, donc l'habilitation porte la reference de celui qui a
 * ete signe,
 * et elle a un terme.
 *
 * Comme pour labonnement, aucun montant nentre ici. Laccord est un document
 * interne, televerse par le portail dans clubAgreements/, et
 * l'application mobile n'en dit rien a personne.
 */
export const setClubEnrollmentRight = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const uid = getTargetUid(request.data);

    const granted = (request.data as Record<string, unknown> | undefined)?.
      ["granted"] === true;

    const target = await loadManagedTarget(uid);
    assertSafeAdminMutation(target, adminUid);
    assertManagedTarget(target);

    if (target.role !== ENROLLER_ROLE) {
      throw new HttpsError(
        "failed-precondition",
        "Seul un compte club peut etre habilite a declarer des joueurs.",
      );
    }

    // Une seule porte pour retirer le droit, et c'est revokeClubEnrollment.
    //
    // Ce callable a d'abord accepte `granted: false`, ce qui donnait deux
    // chemins de retrait dont un seul applique la cascade sur ce que le club a
    // declare pendant qu'il etait habilite. Deux chemins dont l'un oublie
    // l'essentiel est exactement le genre de choix qui se paie une fois en
    // production : l'operateur prend celui qui ne cascade pas, les
    // declarations non confirmees continuent de vivre, et personne ne voit
    // l'ecart avant qu'un joueur apparaisse rattache a un club sans accord.
    if (!granted) {
      throw new HttpsError(
        "invalid-argument",
        "Pour retirer l'habilitation, utilisez revokeClubEnrollment : le " +
          "retrait doit aussi traiter ce que le club a deja declare.",
      );
    }

    const agreementRef = getString(request.data, "agreementRef")
      .trim()
      .slice(0, 120);
    if (!agreementRef) {
      throw new HttpsError(
        "invalid-argument",
        "agreementRef est requis : l'habilitation doit pointer vers " +
          "l'accord signe avec ce club.",
      );
    }

    const validUntil = parseEnrollmentValidUntil(
      (request.data as Record<string, unknown> | undefined)?.["validUntil"],
    );

    const managedPlayerLimit = await db.runTransaction(async (tx) => {
      const club = await tx.get(target.userRef);
      if (club.get("role") !== ENROLLER_ROLE ||
        club.get("clubEnrollmentRevocation.state") === "pending") {
        throw new HttpsError("failed-precondition",
          "Le club doit avoir terminé tout retrait avant une habilitation.");
      }
      const limit = parseManagedPlayerLimit(
        (request.data as Record<string, unknown> | undefined)?.
          ["managedPlayerLimit"],
        readClubEnrollmentRight(club.data()).managedPlayerLimit,
      );
      tx.update(target.userRef, {
        clubEnrollmentRevocation: fieldValue.delete(),
        clubEnrollment: {
          grantedAt: fieldValue.serverTimestamp(),
          grantedBy: adminUid,
          agreementRef,
          validUntil: Timestamp.fromDate(validUntil),
          managedPlayerLimit: limit,
        },
        clubEnrollmentUpdatedAt: fieldValue.serverTimestamp(),
        clubEnrollmentUpdatedBy: adminUid,
        updatedAt: fieldValue.serverTimestamp(),
      });
      return limit;
    });

    logger.info("club enrollment right granted", {
      uid,
      adminUid,
      validUntil: validUntil.toISOString(),
    });

    return {
      success: true,
      code: "club_enrollment_granted",
      message:
        `Habilitation accordee jusqu'au ${validUntil.toISOString().slice(0, 10)}.`,
      data: {
        ...buildManagedAccountSummary(target),
        granted: true,
        agreementRef,
        validUntil: validUntil.toISOString(),
        managedPlayerLimit,
      },
    };
  },
);

/**
 * Retire a un club son habilitation, et traite ce qu'il a deja declare.
 *
 * C'est le levier qui rend la delegation sure. Habiliter dix clubs a creer des
 * comptes sans pouvoir revenir dessus serait un cheque en blanc ; pouvoir
 * retirer l'habilitation d'un seul geste, et voir cette decision s'appliquer a
 * ce qui a ete declare, en fait une delegation surveillee.
 *
 * Le detail des trois traitements est dans
 * cascadeClubEnrollmentRevocation, et le resume tient en trois phrases. Une
 * declaration non confirmee est annulee, elle n'a jamais commence. Une
 * affiliation confirmee n'est pas defaite, le joueur l'ayant acceptee, mais
 * elle est signalee pour reexamen et la fiche cesse d'etre presentee comme
 * adossee a un club habilite. Une contestation est laissee a
 * l'administration, qui l'examinait deja.
 *
 * Le compte du club n'est pas touche, et celui des joueurs encore moins : ils
 * appartiennent aux joueurs. Ce callable retire un droit, il ne supprime
 * personne.
 */
export const revokeClubEnrollment = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const uid = getTargetUid(request.data);
    const reason = getString(request.data, "reason").trim().slice(0, 500);

    const target = await loadManagedTarget(uid);
    assertSafeAdminMutation(target, adminUid);
    assertManagedTarget(target);

    if (target.role !== ENROLLER_ROLE) {
      throw new HttpsError(
        "failed-precondition",
        "Seul un compte club porte une habilitation a declarer des joueurs.",
      );
    }

    const operationId = await db.runTransaction(async (tx) => {
      const club = await tx.get(target.userRef);
      if (club.get("role") !== ENROLLER_ROLE) {
        throw new HttpsError("failed-precondition", "Ce compte a changé.");
      }
      const previous = club.get("clubEnrollmentRevocation.id");
      if (previous && !club.get("clubEnrollment")) return String(previous);
      const id = db.collection("users").doc().id;
      const stamp = fieldValue.serverTimestamp();
      tx.update(target.userRef, {
        clubEnrollment: fieldValue.delete(),
        clubEnrollmentUpdatedAt: stamp, clubEnrollmentUpdatedBy: adminUid,
        clubEnrollmentRevokedAt: stamp, clubEnrollmentRevokedBy: adminUid,
        clubEnrollmentRevokedReason: reason || null, updatedAt: stamp,
        clubEnrollmentRevocationPendingAt: stamp,
        clubEnrollmentRevocation: {id, state: "pending", cursor: null,
          counts: {cancelled: 0, flaggedForReview: 0, leftContested: 0}},
      });
      return id;
    });
    let cascade;
    try {
      cascade = await cascadeClubEnrollmentRevocation(uid, operationId);
    } catch (error) {
      if (error instanceof HttpsError) throw error;
      logger.error("club revocation cascade interrupted", {uid, error});
      cascade = {cascadePending: true};
    }
    if (cascade.cascadePending) {
      return {success: true, code: "club_enrollment_revocation_pending",
        message: "Habilitation retirée. Le traitement des rattachements " +
          "est en attente de reprise.",
        data: {...buildManagedAccountSummary(target), granted: false, ...cascade}};
    }

    logger.info("club enrollment revoked", {uid, adminUid, ...cascade});

    return {
      success: true,
      code: "club_enrollment_revoked",
      message:
        `Habilitation retiree. ${cascade.cancelled} declaration(s) annulee(s), ` +
        `${cascade.flaggedForReview} affiliation(s) a reexaminer.`,
      data: {
        ...buildManagedAccountSummary(target),
        granted: false,
        ...cascade,
      },
    };
  },
);
