/* eslint-disable linebreak-style */
/* eslint-disable max-len */
/* eslint-disable require-jsdoc */
/* eslint-disable eol-last */

import {accountUnavailable} from "./account_access";
import {createHash, randomUUID} from "crypto";
import {HttpsError, onCall} from "firebase-functions/v2/https";
import {videoSubjectUid} from "./profile_access_sync";
import * as logger from "firebase-functions/logger";
import {db, fieldValue, storage} from "./firebase";
import {UPLOAD_CALLABLE_OPTIONS, logAppCheckState} from "./function_runtime";
import {resolveCallableAuth} from "./callable_auth";
import {resolveThumbnailDownloadUrl} from "./storage_download_url";
import {
  CLUB_LINKS_COLLECTION,
  ENROLLER_ROLE,
  LINK_STATUS,
  readClubEnrollmentRight,
} from "./club_enrollment";
import {hasSubmittedProfileForReview} from "./public_profile_projection";
const ALLOWED_IMAGE_TYPES = ["image/jpeg", "image/png"] as const;
type AllowedImageType = (typeof ALLOWED_IMAGE_TYPES)[number];
const VIDEO_UPLOADS_ENABLED = process.env.VIDEO_UPLOADS_ENABLED !== "false";
const MAX_VIDEO_UPLOADS_PER_DAY = parsePositiveIntEnv(
  process.env.MAX_VIDEO_UPLOADS_PER_DAY,
  10,
);
const MAX_CONCURRENT_VIDEO_UPLOADS = parsePositiveIntEnv(
  process.env.MAX_CONCURRENT_VIDEO_UPLOADS,
  2,
);
const MAX_PENDING_VIDEO_REVIEWS = parsePositiveIntEnv(
  process.env.MAX_PENDING_VIDEO_REVIEWS,
  3,
);
const MAX_PUBLIC_PLAYER_VIDEOS = parsePositiveIntEnv(
  process.env.MAX_PUBLIC_PLAYER_VIDEOS,
  10,
);
const MAX_VIDEO_UPLOAD_FILE_SIZE_BYTES = parsePositiveIntEnv(
  process.env.MAX_VIDEO_UPLOAD_FILE_SIZE_BYTES,
  150 * 1024 * 1024,
);
const MAX_VIDEO_UPLOAD_DURATION_SECONDS = parsePositiveIntEnv(
  process.env.MAX_VIDEO_UPLOAD_DURATION_SECONDS,
  180,
);
// Un depot qui n a jamais atteint finalizeUpload (reseau coupe, appli tuee en
// cours de transfert) reste sur status "processing" pour toujours : rien ne
// le fait plus avancer. Sans ce plafond, ce fantome occupe indefiniment le
// jeton "upload en cours" du sujet -- avec MAX_CONCURRENT_VIDEO_UPLOADS=1 en
// recette, un seul depot avorte et plus personne, ni le joueur ni son club,
// ne peut plus jamais deposer de video pour lui. Le chemin reussi observe en
// recette finalise en 35 secondes ; 15 minutes laisse une marge large meme
// sur le pire cas releve ailleurs (optimiseur a froid, ~4 min) sans jamais
// confondre un depot encore legitimement en cours avec un fantome.
export const ABANDONED_PROCESSING_MINUTES = parsePositiveIntEnv(
  process.env.ABANDONED_VIDEO_PROCESSING_MINUTES,
  15,
);
const VIDEO_UPLOAD_ROLE = "joueur";

/**
 * Plafond journalier propre au compte club qui depose.
 *
 * Le quota principal compte les videos du joueur concerne, ce qui est le
 * bon denominateur : un club de quarante joueurs ne doit pas partager dix
 * depots par jour entre eux. Mais ce choix retire au passage la borne que
 * le quota par compte posait sur le cout : optimizeMp4Video encode chaque
 * video avec deux vCPU, et quarante joueurs a dix videos font quatre cents
 * encodages par jour.
 *
 * Ce plafond-ci est donc une borne de cout, pas une regle de produit. Il
 * est volontairement large : il ne doit jamais gener un club qui filme son
 * week-end, seulement arreter un script.
 */
const MAX_CLUB_VIDEO_UPLOADS_PER_DAY = parsePositiveIntEnv(
  process.env.MAX_CLUB_VIDEO_UPLOADS_PER_DAY,
  40,
);

/* -------------------------------------------------------------------------- */
/* TYPES                                                                       */
/* -------------------------------------------------------------------------- */

interface ThumbnailGuard {
  hash?: string;
  size?: number;
  expiresAt?: number;
  contentType?: string;
}

interface VideoDoc {
  uid?: string;
  playerUid?: string;
  storagePath?: string;
  thumbnailPath?: string;
  // Download URL of the still, once one exists. See resolveThumbnailDownloadUrl.
  thumbnail?: string;
  thumbnailGuard?: ThumbnailGuard;
  status?: string;
  moderationStatus?: string;
  visibility?: string;
  isPublic?: boolean;
  optimized?: boolean;
  createdAt?: unknown;
  finalizedAt?: unknown;
}

interface CallerProfile {
  role?: string;
  authDisabled?: boolean;
  estActif?: boolean;
  emailVerified?: boolean;
  emailVerifiedAt?: unknown;
  isMinorProfile?: boolean;
  minorProfileApproved?: boolean;
  minorMediaConsentApproved?: boolean;
  minorMediaPurgePending?: boolean;
}

type RawMetadata = Record<string, unknown>;

/**
 * Métadonnées upload (robustes) : on déclare explicitement les clés possibles
 * pour éviter tout `any` et rester ESLint-safe.
 */
type UploadMetadata = RawMetadata & {
  // Canonique (nouveau)
  description?: unknown;
  caption?: unknown;

  // Legacy / alias possibles
  songName?: unknown;
  title?: unknown;
  desc?: unknown;

  captionText?: unknown;
  legend?: unknown;
  legende?: unknown;
  "légende"?: unknown;

  // Champs déjà utilisés
  profilePhoto?: unknown;
  storagePath?: unknown;
  thumbnailPath?: unknown;
  thumbnailHash?: unknown;
  thumbnailSize?: unknown;
  thumbnailContentType?: unknown;

  // Stats
  status?: unknown;
  likes?: unknown;
  reports?: unknown;
  reportCount?: unknown;
  shareCount?: unknown;
  optimized?: unknown;

  // Media
  duration?: unknown;
  width?: unknown;
  height?: unknown;
};

interface ParsedMetadata {
  description?: string;
  caption?: string;
  profilePhoto?: string;
  status?: string;
  optimized?: boolean;
  duration?: number;
  width?: number;
  height?: number;
}

/* -------------------------------------------------------------------------- */
/* HELPERS                                                                     */
/* -------------------------------------------------------------------------- */

function parsePositiveIntEnv(
  rawValue: string | undefined,
  fallback: number,
): number {
  const parsed = Number(rawValue);
  if (!Number.isFinite(parsed) || parsed < 1) {
    return fallback;
  }
  return Math.round(parsed);
}

export function timestampToMillis(value: unknown): number {
  if (!value || typeof value !== "object") return 0;
  const candidate = value as {toMillis?: () => number};
  return typeof candidate.toMillis === "function" ? candidate.toMillis() : 0;
}

const VALID_SESSION_ID_REGEX = /^[A-Za-z0-9_-]{6,80}$/;

function assertValidSessionId(raw: string): string {
  if (!VALID_SESSION_ID_REGEX.test(raw)) {
    throw new HttpsError(
      "invalid-argument",
      "Identifiant de session upload invalide.",
    );
  }
  return raw;
}

function isModeratedClosedVideoDoc(doc: VideoDoc | undefined): boolean {
  const status = typeof doc?.status === "string" ? doc.status : "";
  const moderationStatus =
    typeof doc?.moderationStatus === "string" ? doc.moderationStatus : "";
  return ["hidden", "removed", "rejected"].includes(status) ||
    ["hidden", "removed", "rejected"].includes(moderationStatus);
}

function resolveUploadLifecycleState(
  doc: VideoDoc | undefined,
): {status: string; optimized: boolean} {
  const status = typeof doc?.status === "string" ? doc.status : "";

  if (["hidden", "removed", "rejected"].includes(status)) {
    return {status, optimized: doc?.optimized === true};
  }

  // Both of the optimizer's terminal states, not just "ready".
  //
  // finalizeUpload could not reach this case before: the old guard returned
  // early whenever the optimizer had finished, so this function only ever saw
  // a document still mid-flight. Making a first finalize always write opened
  // the path, and "under_review" -- which is exactly what optimizeMp4Video
  // writes when it succeeds -- fell through to the default and pushed a
  // finished video back to processing/not-optimized.
  //
  // Observed in production on a 1.4 MB clip: the optimizer logged
  // "Vidéo prête" at 23:38:58.200, finalizeUpload overwrote it at
  // 23:38:58.992, and the video could no longer be approved. It is the mirror
  // of the race this guard was changed to fix -- on a light clip the
  // optimizer wins, and its result has to survive.
  if (
    (status === "ready" || status === "under_review") &&
    doc?.optimized === true
  ) {
    return {status, optimized: true};
  }

  if (["error", "failed", "failure"].includes(status)) {
    return {status, optimized: false};
  }

  return {status: "processing", optimized: false};
}

/**
 * True when finalizeUpload has already written this session's metadata.
 *
 * It used to read `optimized === true && status in (ready, under_review)` --
 * which is the exact state optimizeMp4Video writes when it finishes, and has
 * nothing to do with whether the *owner's* metadata ever landed. The two are
 * independent, and the upload flow races them: the client uploads the video
 * (starting the optimizer), then the thumbnail, and only then calls
 * finalizeUpload, the sole writer of description, caption and duration.
 *
 * On a light clip the optimizer wins that race, so finalizeUpload declared
 * itself a duplicate, wrote nothing, and returned {ok: true}. Production has
 * two videos from 2026-08-21 that are ready, approved and public with
 * description, caption and duration never written -- legacy aliases included.
 * On a heavy clip the client wins, and the text is there. That is exactly the
 * "the text is missing, but it shows up when the video is heavy" report.
 *
 * The marker is now what finalizeUpload itself writes, so a retry is still a
 * no-op and a first call is never mistaken for one.
 *
 * @param {VideoDoc | undefined} doc Video document for the session.
 * @return {boolean} Whether a previous finalizeUpload already wrote.
 */
function isFinalizedUploadSession(doc: VideoDoc | undefined): boolean {
  return doc?.finalizedAt !== undefined && doc?.finalizedAt !== null;
}

/**
 * True when the video is already published to the feed.
 *
 * finalizeUpload resets moderationStatus/visibility/isPublic, which is correct
 * for a video being submitted and catastrophic for one already approved and
 * public -- a video owner could send their own live video back to pending. The
 * old guard blocked that as a side effect of refusing to run at all; now that
 * a legacy document with no `finalizedAt` can reach the write, the protection
 * has to be stated instead of inherited.
 *
 * @param {VideoDoc | undefined} doc Video document for the session.
 * @return {boolean} Whether the moderation fields must be left untouched.
 */
function isLiveVideoDoc(doc: VideoDoc | undefined): boolean {
  if (doc?.status !== "ready") {
    return false;
  }
  return doc?.moderationStatus === "approved" ||
    doc?.visibility === "public" ||
    doc?.isPublic === true;
}

/**
 * Un depot sur "processing" dont la fenetre de traitement normale est depuis
 * longtemps depassee : la session a ete abandonnee avant finalizeUpload (ou
 * l optimiseur), et plus rien ne la fera jamais avancer.
 *
 * @param {VideoDoc} data Document video.
 * @return {boolean} Vrai si ce depot ne doit plus compter comme actif.
 */
export function isAbandonedProcessingSession(data: VideoDoc): boolean {
  if (data.status !== "processing") return false;
  const createdAtMs = timestampToMillis(data.createdAt);
  return Date.now() - createdAtMs >= ABANDONED_PROCESSING_MINUTES * 60 * 1000;
}

export function isPendingReviewVideo(data: VideoDoc): boolean {
  if (["removed", "rejected", "hidden", "error", "failed", "failure"].includes(data.status ?? "")) {
    return false;
  }

  if ((data as Record<string, unknown>)["playerConsentDecision"] === "refused") {
    return false;
  }

  if (isAbandonedProcessingSession(data)) {
    return false;
  }

  const moderationStatus = data.moderationStatus ?? "";
  return moderationStatus === "pending" ||
    moderationStatus === "under_review" ||
    data.status === "processing" ||
    data.status === "under_review";
}

function isPublicPlayerVideo(data: VideoDoc): boolean {
  if (data.status !== "ready") {
    return false;
  }

  const moderationStatus = data.moderationStatus ?? "";
  return moderationStatus === "" ||
    moderationStatus === "approved" ||
    data.visibility === "public" ||
    data.isPublic === true;
}

/** Qui depose, et sur qui. */
type UploadSubject = {
  /** Compte dont la fiche portera la video. */
  subjectUid: string;
  /** uid du club deposant, null quand le joueur depose lui-meme. */
  clubUid: string | null;
  /**
   * Si cette video attend le consentement du sujet avant publication.
   *
   * Faux pour un depot sur soi-meme (rien a consentir), et pour un joueur
   * gere (personne pour consentir -- sa structure en est l unique titulaire,
   * et la validation admin de sa fiche en tient lieu). Vrai seulement pour
   * le cas historique : un club depose sur un joueur a compte, dont le
   * rattachement est confirme.
   */
  requiresPlayerConsent: boolean;
};

/**
 * Determine sur qui porte le depot, et refuse ce qui ne tient pas.
 *
 * Deux chemins seulement. Un joueur depose sur lui-meme, ce qui est le cas
 * majoritaire et reste inchange. Ou un club habilite depose sur un joueur
 * dont le rattachement est **confirme** : declare ne suffit pas, le joueur
 * ne s etant pas encore prononce sur son rattachement, et publier une video
 * de lui avant qu il ait accepte d etre dans ce club prendrait les choses
 * exactement a l envers.
 *
 * @param {string} callerUid Compte qui appelle.
 * @param {unknown} data Charge utile du callable.
 * @return {Promise<UploadSubject>} Sujet du depot.
 */
async function resolveUploadSubject(
  callerUid: string,
  data: unknown,
): Promise<UploadSubject> {
  const raw = (data as Record<string, unknown> | undefined)?.["playerUid"];
  const playerUid = typeof raw === "string" ? raw.trim() : "";
  if (!playerUid || playerUid === callerUid) {
    return {subjectUid: callerUid, clubUid: null, requiresPlayerConsent: false};
  }

  const clubSnap = await db.collection("users").doc(callerUid).get();
  const clubData = clubSnap.data() ?? {};
  if (clubData["role"] !== ENROLLER_ROLE) {
    throw new HttpsError(
      "permission-denied",
      "Seul un compte club peut deposer une video sur un autre joueur.",
    );
  }

  if (!readClubEnrollmentRight(clubData).active) {
    throw new HttpsError(
      "permission-denied",
      "Votre club n est pas habilite, ou son habilitation a expire.",
    );
  }

  // Un joueur gere n a personne pour confirmer un rattachement : sa
  // structure en est l unique titulaire, de facon directe et exclusive, et
  // aucun player_club_links n existe pour lui.
  const playerSnap = await db.collection("users").doc(playerUid).get();
  if (playerSnap.get("isManagedProfile") === true) {
    if (playerSnap.get("managedByClubUid") !== callerUid) {
      throw new HttpsError(
        "permission-denied",
        "Ce joueur gere n est pas rattache a votre structure.",
      );
    }
    return {
      subjectUid: playerUid,
      clubUid: callerUid,
      requiresPlayerConsent: false,
    };
  }

  const link = await db
    .collection(CLUB_LINKS_COLLECTION)
    .where("clubUid", "==", callerUid)
    .where("playerUid", "==", playerUid)
    .where("status", "==", LINK_STATUS.confirmed)
    .limit(1)
    .get();

  if (link.empty) {
    throw new HttpsError(
      "failed-precondition",
      "Ce joueur n a pas confirme son rattachement a votre club.",
    );
  }

  return {subjectUid: playerUid, clubUid: callerUid, requiresPlayerConsent: true};
}

async function assertUploadCallerEligible(
  uid: string,
  authToken: Record<string, unknown> | undefined,
  subjectUid: string,
): Promise<void> {
  if (!VIDEO_UPLOADS_ENABLED) {
    throw new HttpsError(
      "resource-exhausted",
      "Les uploads vidéo sont temporairement désactivés.",
    );
  }

  const userSnap = await db.collection("users").doc(uid).get();
  if (!userSnap.exists) {
    throw new HttpsError(
      "failed-precondition",
      "Profil utilisateur introuvable.",
    );
  }

  const userData = (userSnap.data() ?? {}) as CallerProfile;
  const byClub = subjectUid !== uid;
  // Le role exige depend du chemin : un joueur depose sur lui-meme, un
  // club sur un de ses joueurs confirmes. resolveUploadSubject a deja
  // verifie l habilitation et le rattachement dans le second cas.
  if (!byClub && userData.role !== VIDEO_UPLOAD_ROLE) {
    throw new HttpsError(
      "permission-denied",
      "Upload réservé aux comptes joueur.",
    );
  }

  if (accountUnavailable(userData)) {
    throw new HttpsError(
      "permission-denied",
      "Compte inactif pour l’upload vidéo.",
    );
  }

  // Les controles de protection portent sur le **sujet** de la video, pas
  // sur le compte qui depose. Les lire sur le deposant donnerait la
  // protection du club a une video de mineur, c est-a-dire aucune, et
  // c est precisement le piege que ce lot ferme.
  const subjectData = byClub ?
    ((await db.collection("users").doc(subjectUid).get()).data() ??
      {}) as CallerProfile :
    userData;

  if (subjectData.role !== VIDEO_UPLOAD_ROLE ||
    accountUnavailable(subjectData)) {
    throw new HttpsError("permission-denied", "Profil joueur inactif.");
  }

  if (
    subjectData.isMinorProfile === true &&
    (subjectData.minorProfileApproved !== true ||
      subjectData.minorMediaPurgePending === true ||
      subjectData.minorMediaConsentApproved !== true)
  ) {
    throw new HttpsError(
      "failed-precondition",
      "Un accord parental distinct sur les médias est requis avant tout upload.",
    );
  }

  const emailVerified =
    authToken?.["email_verified"] === true || userData.emailVerified === true;
  if (!emailVerified) {
    throw new HttpsError(
      "failed-precondition",
      "Email vérifié requis avant upload vidéo.",
    );
  }

  if (userData.estActif === false && emailVerified) {
    await userSnap.ref.set({
      estActif: true,
      emailVerified: true,
      emailVerifiedAt: fieldValue.serverTimestamp(),
      updatedAt: fieldValue.serverTimestamp(),
    }, {merge: true});
  }
}

// Read eligibility again at commit time, after any Storage I/O. Both
// reservation and finalization must honor concurrent revocations/deletions.
async function assertTransactionalUploadEligibility(
  transaction: FirebaseFirestore.Transaction,
  subjectUid: string,
  clubUid: string | null,
): Promise<void> {
  const subject = await transaction.get(db.collection("users").doc(subjectUid));
  if (!subject.exists || subject.get("role") !== VIDEO_UPLOAD_ROLE ||
    accountUnavailable(subject.data()) ||
    (subject.get("isMinorProfile") === true &&
      (subject.get("minorProfileApproved") !== true ||
        subject.get("minorMediaConsentApproved") !== true ||
        subject.get("minorMediaPurgePending") === true))) {
    throw new HttpsError("permission-denied", "Profil joueur indisponible.");
  }
  if (clubUid && subject.get("isManagedProfile") === true) {
    const club = await transaction.get(db.collection("users").doc(clubUid));
    if (subject.get("managedByClubUid") !== clubUid || !club.exists ||
      club.get("role") !== ENROLLER_ROLE || accountUnavailable(club.data()) ||
      !readClubEnrollmentRight(club.data()).active ||
      !hasSubmittedProfileForReview(subject.data() ?? {})) {
      throw new HttpsError("failed-precondition",
        "Ce joueur gere n'est pas encore valide, ou l'habilitation a change.");
    }
    return;
  }
  if (clubUid) {
    const club = await transaction.get(db.collection("users").doc(clubUid));
    const links = await transaction.get(db.collection(CLUB_LINKS_COLLECTION)
      .where("clubUid", "==", clubUid)
      .where("playerUid", "==", subjectUid)
      .where("status", "==", LINK_STATUS.confirmed).limit(1));
    if (!club.exists || club.get("role") !== ENROLLER_ROLE ||
      accountUnavailable(club.data()) ||
      !readClubEnrollmentRight(club.data()).active || links.empty) {
      throw new HttpsError("failed-precondition", "Rattachement inactif.");
    }
  }
}

// Runs inside the same transaction as the video doc write in
// createUploadSession, so the count-then-write can't race: two concurrent
// createUploadSession calls for the same user used to both read the same
// pre-write snapshot outside any transaction and could both pass the
// concurrentUploads/publicVideos checks, exceeding the configured caps.
async function assertUploadRateLimits(
  transaction: FirebaseFirestore.Transaction,
  subjectUid: string,
  clubUid: string | null,
  currentSessionId: string,
): Promise<void> {
  // Les quotas comptent les videos **du sujet**, pas celles du compte
  // deposant. Compter sur le deposant partagerait dix depots par jour
  // entre tous les joueurs d un club, ce qui l etrangle, et laisserait
  // un joueur depasser son propre plafond des lors que son club depose
  // pour lui.
  //
  // Deux requetes et une deduplication : une video du sujet peut avoir ete
  // deposee par lui (`uid`) ou par son club (`playerUid`).
  const [authored, featured] = await Promise.all([
    transaction.get(db.collection("videos").where("uid", "==", subjectUid)),
    transaction.get(
      db.collection("videos").where("playerUid", "==", subjectUid),
    ),
  ]);
  const byId = new Map<string, FirebaseFirestore.QueryDocumentSnapshot>();
  for (const doc of [...authored.docs, ...featured.docs]) {
    byId.set(doc.id, doc);
  }
  const snapshot = {docs: [...byId.values()]};
  const cutoffMs = Date.now() - 24 * 60 * 60 * 1000;

  let recentUploads = 0;
  let concurrentUploads = 0;
  let pendingReviewVideos = 0;
  let publicVideos = 0;

  for (const doc of snapshot.docs) {
    if (doc.id === currentSessionId) {
      continue;
    }

    const data = (doc.data() ?? {}) as VideoDoc;
    // Un depot que le joueur a deja refuse, ou que personne n a jamais
    // finalise, n occupe plus le jeton "upload en cours" : voir
    // isAbandonedProcessingSession et le commentaire sur
    // ABANDONED_PROCESSING_MINUTES.
    if (
      data.status === "processing" &&
      (data as Record<string, unknown>)["playerConsentDecision"] !== "refused" &&
      !isAbandonedProcessingSession(data)
    ) {
      concurrentUploads += 1;
    }

    if (isPendingReviewVideo(data)) {
      pendingReviewVideos += 1;
    }

    if (isPublicPlayerVideo(data)) {
      publicVideos += 1;
    }

    if (timestampToMillis(data.createdAt) >= cutoffMs) {
      recentUploads += 1;
    }
  }

  if (concurrentUploads >= MAX_CONCURRENT_VIDEO_UPLOADS) {
    throw new HttpsError(
      "resource-exhausted",
      "Trop d'uploads video sont deja en cours pour ce compte.",
    );
  }

  if (recentUploads >= MAX_VIDEO_UPLOADS_PER_DAY) {
    throw new HttpsError(
      "resource-exhausted",
      "Limite quotidienne d'upload video atteinte.",
    );
  }

  if (pendingReviewVideos >= MAX_PENDING_VIDEO_REVIEWS) {
    throw new HttpsError(
      "resource-exhausted",
      `Vous avez deja ${MAX_PENDING_VIDEO_REVIEWS} videos en revue admin.`,
    );
  }

  // Borne de cout, et non regle de produit : l encodage se paie par video,
  // et le quota par sujet ne le borne plus des lors qu un club depose pour
  // quarante joueurs. Large par construction, pour ne jamais gener un club
  // qui filme son week-end.
  if (clubUid) {
    const clubRecent = await transaction.get(
      db.collection("videos").where("uid", "==", clubUid),
    );
    let clubUploadsToday = 0;
    for (const doc of clubRecent.docs) {
      if (doc.id === currentSessionId) continue;
      const data = (doc.data() ?? {}) as VideoDoc;
      if (timestampToMillis(data.createdAt) >= cutoffMs) {
        clubUploadsToday += 1;
      }
    }
    if (clubUploadsToday >= MAX_CLUB_VIDEO_UPLOADS_PER_DAY) {
      throw new HttpsError(
        "resource-exhausted",
        "Limite quotidienne de depots atteinte pour ce club.",
      );
    }
  }

  if (publicVideos >= MAX_PUBLIC_PLAYER_VIDEOS) {
    throw new HttpsError(
      "resource-exhausted",
      `Vous avez deja ${MAX_PUBLIC_PLAYER_VIDEOS} videos publiques. Archivez une video avant d'en ajouter une nouvelle.`,
    );
  }
}

function parseImageContentType(raw: unknown): string {
  const value = typeof raw === "string" ? raw.trim().toLowerCase() : "image/jpeg";
  // NB: on conserve ton comportement existant
  if (!ALLOWED_IMAGE_TYPES.includes(value as AllowedImageType)) {
    throw new HttpsError("invalid-argument", "Type d'image non supporté.");
  }
  return value;
}

function sanitizeThumbnailPath(
  sessionId: string,
  contentType: string,
  provided?: string,
): string {
  const ext = contentType === "image/png" ? "png" : "jpg";
  const fallback = `thumbnails/thumbnail_${sessionId}.${ext}`;
  if (!provided) return fallback;

  const normalized = provided
    .trim()
    .replace(/^\/+/, "")
    .replace(/\s+/g, "_")
    .replace(/[^a-zA-Z0-9_./-]/g, "");

  if (!normalized.startsWith("thumbnails/")) return fallback;
  if (!normalized.endsWith(`.${ext}`)) return fallback;
  if (!normalized.includes(sessionId)) return fallback;
  if (normalized.includes("..")) return fallback;

  return normalized;
}

function normalizeVideoStoragePath(sessionId: string, provided?: string): string {
  const fallback = `videos/${sessionId}.mp4`;
  if (!provided) return fallback;

  const normalized = provided
    .trim()
    .replace(/^\/+/, "")
    .replace(/\s+/g, "_");

  if (!normalized.startsWith("videos/")) return fallback;
  if (!normalized.endsWith(".mp4")) return fallback;
  if (!normalized.includes(sessionId)) return fallback;
  if (normalized.includes("..")) return fallback;

  return normalized;
}

function normalizeThumbnailStoragePath(
  sessionId: string,
  provided?: string,
): string {
  const fallback = `thumbnails/thumbnail_${sessionId}.jpg`;
  if (!provided) return fallback;

  const normalized = provided
    .trim()
    .replace(/^\/+/, "")
    .replace(/\s+/g, "_");

  if (!normalized.startsWith("thumbnails/")) return fallback;
  if (!/\.(jpg|jpeg|png)$/i.test(normalized)) return fallback;
  if (!normalized.includes(sessionId)) return fallback;
  if (normalized.includes("..")) return fallback;

  return normalized;
}

const MAX_THUMBNAIL_BYTES = 5 * 1024 * 1024;

function hasValidThumbnailMagicBytes(
  buffer: Buffer,
  contentType: string,
): boolean {
  if (contentType === "image/png") {
    return buffer.length >= 8 &&
      buffer[0] === 0x89 &&
      buffer[1] === 0x50 &&
      buffer[2] === 0x4e &&
      buffer[3] === 0x47 &&
      buffer[4] === 0x0d &&
      buffer[5] === 0x0a &&
      buffer[6] === 0x1a &&
      buffer[7] === 0x0a;
  }
  return buffer.length >= 3 &&
    buffer[0] === 0xff &&
    buffer[1] === 0xd8 &&
    buffer[2] === 0xff;
}

async function validateThumbnail(
  path: string | undefined,
  guard: ThumbnailGuard | undefined,
): Promise<void> {
  if (!path || !guard) return;

  if (guard.expiresAt && guard.expiresAt < Date.now()) {
    throw new HttpsError("deadline-exceeded", "URL miniature expirée.");
  }

  const file = storage.bucket().file(path);
  const [exists] = await file.exists();
  if (!exists) throw new HttpsError("not-found", "Miniature introuvable.");

  const [meta] = await file.getMetadata();
  const actualSize = Number(meta.size ?? 0);
  const actualContentType =
    typeof meta.contentType === "string" ?
      meta.contentType.toLowerCase().split(";")[0].trim() :
      "";

  if (!Number.isFinite(actualSize) || actualSize < 1 || actualSize > MAX_THUMBNAIL_BYTES) {
    throw new HttpsError("failed-precondition", "Taille miniature invalide.");
  }

  if (guard.size && actualSize !== guard.size) {
    throw new HttpsError("failed-precondition", "Taille miniature invalide.");
  }

  if (guard.contentType && actualContentType !== guard.contentType) {
    throw new HttpsError("failed-precondition", "Type miniature invalide.");
  }

  const [buffer] = await file.download();
  const expectedType = guard.contentType || actualContentType;
  if (!hasValidThumbnailMagicBytes(buffer, expectedType)) {
    throw new HttpsError("failed-precondition", "Contenu miniature invalide.");
  }

  const computedHash = createHash("md5").update(buffer).digest("hex");

  if (guard.hash && computedHash !== guard.hash) {
    throw new HttpsError("failed-precondition", "Hash miniature invalide.");
  }
}

// The Storage object's contentType is whatever the client declared during
// the resumable upload — trivial to spoof, so it only rules out obviously
// wrong uploads. This checks the actual bytes: virtually every MP4 (camera
// output, ffmpeg, editing tools) starts with a 4-byte box size followed by
// the ASCII box type "ftyp" at offset 4-8 (ISO base media file format).
// Anything else isn't a real MP4, regardless of what contentType claims.
async function assertVideoBytesLookLikeMp4(
  file: ReturnType<ReturnType<typeof storage.bucket>["file"]>,
): Promise<void> {
  const [header] = await file.download({start: 0, end: 11});
  const isMp4 = header.length >= 8 &&
    header.subarray(4, 8).toString("ascii") === "ftyp";

  if (!isMp4) {
    throw new HttpsError(
      "failed-precondition",
      "Le fichier ne correspond pas a une video MP4 valide.",
    );
  }
}

async function validateVideoUpload(path: string): Promise<void> {
  const file = storage.bucket().file(path);
  const [exists] = await file.exists();
  if (!exists) throw new HttpsError("not-found", "Vidéo introuvable.");

  const [meta] = await file.getMetadata();
  const actualSize = Number(meta.size ?? 0);
  const actualContentType =
    typeof meta.contentType === "string" ?
      meta.contentType.toLowerCase() :
      "";

  if (!Number.isFinite(actualSize) || actualSize <= 0) {
    throw new HttpsError("failed-precondition", "Le fichier video est vide.");
  }

  if (actualSize > MAX_VIDEO_UPLOAD_FILE_SIZE_BYTES) {
    throw new HttpsError(
      "failed-precondition",
      "Le fichier video depasse la limite de 150 Mo.",
    );
  }

  if (!actualContentType.startsWith("video/mp4")) {
    throw new HttpsError("failed-precondition", "Seuls les fichiers MP4 sont acceptes.");
  }

  await assertVideoBytesLookLikeMp4(file);
}

function assertVideoMetadataPolicy(metadata: ParsedMetadata): void {
  if (metadata.duration === undefined) {
    throw new HttpsError(
      "failed-precondition",
      "Duree de la video manquante. Merci de reessayer.",
    );
  }

  if (metadata.duration > MAX_VIDEO_UPLOAD_DURATION_SECONDS) {
    throw new HttpsError(
      "failed-precondition",
      "La video ne doit pas depasser 3 minutes.",
    );
  }
}

const asString = (value: unknown, max = 300): string | undefined => {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed ? trimmed.slice(0, max) : undefined;
};

const asNumber = (value: unknown): number | undefined => {
  if (typeof value !== "number") return undefined;
  return Number.isFinite(value) ? value : undefined;
};

const asPositiveInt = (value: unknown): number | undefined => {
  if (typeof value !== "number") return undefined;
  const n = Math.round(value);
  return n >= 0 ? n : undefined;
};

/* -------------------------------------------------------------------------- */
/* CREATE SESSION                                                              */
/* -------------------------------------------------------------------------- */

export const createUploadSession = onCall(
  UPLOAD_CALLABLE_OPTIONS,
  async (request): Promise<Record<string, unknown>> => {
    const {uid, token} = await resolveCallableAuth(request);
    logAppCheckState("createUploadSession", request, uid);
    const data = (request.data as Record<string, unknown>) ?? {};
    // Le sujet se resout avant l eligibilite : les controles de protection
    // portent sur lui, pas sur le compte qui depose.
    const {subjectUid, clubUid, requiresPlayerConsent} =
      await resolveUploadSubject(uid, data);
    await assertUploadCallerEligible(
      uid,
      token ?? undefined,
      subjectUid,
    );
    const providedSessionId =
      typeof data.sessionId === "string" ? data.sessionId.trim() : "";

    const contentType =
      typeof data.contentType === "string" && data.contentType.trim() ?
        data.contentType.trim() :
        "video/mp4";

    const fileSizeBytes = asPositiveInt(data.fileSizeBytes);

    if (contentType !== "video/mp4") {
      throw new HttpsError(
        "invalid-argument",
        "Seuls les fichiers MP4 sont acceptes.",
      );
    }

    if (fileSizeBytes === undefined || fileSizeBytes <= 0) {
      throw new HttpsError(
        "invalid-argument",
        "Taille du fichier video manquante.",
      );
    }

    if (fileSizeBytes > MAX_VIDEO_UPLOAD_FILE_SIZE_BYTES) {
      throw new HttpsError(
        "failed-precondition",
        "Le fichier video depasse la limite de 150 Mo.",
      );
    }

    const sessionId = providedSessionId ?
      assertValidSessionId(providedSessionId) :
      randomUUID();
    const videoRef = db.collection("videos").doc(sessionId);

    let storagePath = `videos/${sessionId}.mp4`;
    let thumbnailPath = `thumbnails/thumbnail_${sessionId}.jpg`;
    let lifecycle = resolveUploadLifecycleState(undefined);

    await db.runTransaction(async (transaction) => {
      const existing = await transaction.get(videoRef);
      const isExistingSession = existing.exists;
      if (existing.exists) {
        const doc = existing.data() as VideoDoc | undefined;
        if (doc?.uid && doc.uid !== uid) {
          throw new HttpsError("permission-denied", "Session appartenant à un autre utilisateur.");
        }
        const existingSubject = typeof doc?.playerUid === "string" ?
          doc.playerUid : doc?.uid;
        if (existingSubject !== subjectUid) {
          throw new HttpsError("failed-precondition",
            "Cette session concerne un autre joueur. Creez une nouvelle session.");
        }
        if (
          isFinalizedUploadSession(doc) ||
          isLiveVideoDoc(doc) ||
          isModeratedClosedVideoDoc(doc) ||
          doc?.optimized === true
        ) {
          throw new HttpsError(
            "failed-precondition",
            "Session upload deja finalisee.",
          );
        }
        storagePath = normalizeVideoStoragePath(sessionId, doc?.storagePath);
        thumbnailPath = normalizeThumbnailStoragePath(sessionId, doc?.thumbnailPath);
        lifecycle = resolveUploadLifecycleState(doc);
      }

      await assertTransactionalUploadEligibility(transaction, subjectUid, clubUid);
      await assertUploadRateLimits(
        transaction,
        subjectUid,
        clubUid,
        sessionId,
      );

      transaction.set(
        videoRef,
        {
          id: sessionId,
          uid,
          // Le joueur concerne, ecrit seulement quand un club depose. Absent
          // du cas majoritaire ou le joueur depose sur lui-meme, pour que la
          // forme du document ne change pas sous les lecteurs existants.
          //
          // C est ce champ qui decide de l audience de la video
          // (videoSubjectUid dans profile_access_sync.ts) et de la fiche sur
          // laquelle elle apparait.
          ...(clubUid ? {
            playerUid: subjectUid,
            uploadedByClubUid: clubUid,
            // Une video deposee par un club sur un joueur a compte ne vaut
            // pas consentement du joueur : elle attend le sien avant toute
            // publication, et adminSetVideoStatus refuse de la publier
            // sans. Un joueur gere n a personne pour consentir -- voir
            // requiresPlayerConsent sur UploadSubject.
            ...(requiresPlayerConsent ? {
              playerConsentRequired: true,
              playerConsentAt: null,
            } : {}),
          } : {}),
          storagePath,
          thumbnailPath,
          status: lifecycle.status,
          moderationStatus: "pending",
          visibility: "private",
          isPublic: false,
          optimized: lifecycle.optimized,
          uploadFileSizeBytes: fileSizeBytes,
          updatedAt: fieldValue.serverTimestamp(),
          ...(isExistingSession ? {} : {
            createdAt: fieldValue.serverTimestamp(),
            submittedForReviewAt: fieldValue.serverTimestamp(),
            // Seeded here, once, on the document's only creation point.
            //
            // finalizeUpload deliberately refuses client-supplied counters, so
            // without this a fresh video carried no `likes`/`reports` field at
            // all. The mobile model then read them back as an immutable empty
            // list and the first tap on the heart threw UnsupportedError out of
            // an unawaited callback -- the like silently did nothing. Existing
            // sessions are left alone so a retry can never wipe real counts.
            likes: [],
            reports: [],
            reportCount: 0,
            shareCount: 0,
          }),
        },
        {merge: true},
      );
    });

    const expiresAtMs = Date.now() + 45 * 60 * 1000;

    const file = storage.bucket().file(storagePath);
    const [uploadUrl] = await file.createResumableUpload({
      origin: "*",
      metadata: {contentType},
    });

    return {
      sessionId,
      uploadUrl,
      videoPath: storagePath,
      thumbnailPath,
      expiresAt: expiresAtMs,
    };
  },
);

/* -------------------------------------------------------------------------- */
/* REQUEST THUMBNAIL URL                                                       */
/* -------------------------------------------------------------------------- */

export const requestThumbnailUploadUrl = onCall(
  UPLOAD_CALLABLE_OPTIONS,
  async (request): Promise<Record<string, unknown>> => {
    const {uid, token} = await resolveCallableAuth(request);
    logAppCheckState("requestThumbnailUploadUrl", request, uid);

    const data = (request.data as Record<string, unknown>) ?? {};
    const sessionId = typeof data.sessionId === "string" ? data.sessionId.trim() : "";
    const hash = typeof data.hash === "string" ? data.hash.trim() : "";
    const size = typeof data.size === "number" ? Math.round(data.size) : 0;
    const contentType = parseImageContentType(data.contentType);

    if (!sessionId || !hash || size <= 0 || size > MAX_THUMBNAIL_BYTES) {
      throw new HttpsError("invalid-argument", "Métadonnées miniature invalides.");
    }
    assertValidSessionId(sessionId);

    if (!/^[a-f0-9]{32}$/i.test(hash)) {
      throw new HttpsError("invalid-argument", "Hash miniature invalide.");
    }

    const videoRef = db.collection("videos").doc(sessionId);
    const snap = await videoRef.get();
    if (!snap.exists) throw new HttpsError("not-found", "Session inconnue.");

    const doc = snap.data() as VideoDoc | undefined;
    if (doc?.uid !== uid) {
      throw new HttpsError("permission-denied", "Session appartenant à un autre utilisateur.");
    }
    if (
      isFinalizedUploadSession(doc) ||
      isLiveVideoDoc(doc) ||
      isModeratedClosedVideoDoc(doc)
    ) {
      throw new HttpsError(
        "failed-precondition",
        "Session upload deja finalisee.",
      );
    }
    const {subjectUid} = await resolveUploadSubject(uid, doc);
    await assertUploadCallerEligible(uid, token ?? undefined, subjectUid);

    const thumbnailPath = sanitizeThumbnailPath(
      sessionId,
      contentType,
      doc?.thumbnailPath,
    );

    const expiresAtMs = Date.now() + 20 * 60 * 1000;
    const file = storage.bucket().file(thumbnailPath);

    const [uploadUrl] = await file.createResumableUpload({
      origin: "*",
      metadata: {
        contentType,
        metadata: {
          expectedHash: hash,
          expectedSize: `${size}`,
        },
      },
    });

    await db.runTransaction(async (transaction) => {
      const current = await transaction.get(videoRef);
      if (!current.exists) {
        throw new HttpsError("not-found", "Session upload introuvable.");
      }
      const currentDoc = current.data() as VideoDoc | undefined;
      if (currentDoc?.uid !== uid) {
        throw new HttpsError("permission-denied", "Session appartenant a un autre utilisateur.");
      }
      if (
        isFinalizedUploadSession(currentDoc) ||
        isLiveVideoDoc(currentDoc) ||
        isModeratedClosedVideoDoc(currentDoc)
      ) {
        throw new HttpsError(
          "failed-precondition",
          "Session upload deja finalisee.",
        );
      }
      if (videoSubjectUid(currentDoc) !== subjectUid) {
        throw new HttpsError("failed-precondition", "Le joueur de la session a change.");
      }
      await assertTransactionalUploadEligibility(
        transaction, subjectUid, subjectUid === uid ? null : uid,
      );
      transaction.update(videoRef, {
        thumbnailPath,
        thumbnailGuard: {
          hash,
          size,
          expiresAt: expiresAtMs,
          contentType,
        },
        updatedAt: fieldValue.serverTimestamp(),
      });
    });

    return {
      uploadUrl,
      expiresAt: expiresAtMs,
      thumbnailPath,
    };
  },
);

/* -------------------------------------------------------------------------- */
/* FINALIZE UPLOAD                                                             */
/* -------------------------------------------------------------------------- */

export const finalizeUpload = onCall(
  UPLOAD_CALLABLE_OPTIONS,
  async (request): Promise<Record<string, unknown>> => {
    const {uid, token} = await resolveCallableAuth(request);
    logAppCheckState("finalizeUpload", request, uid);

    const data = (request.data as Record<string, unknown>) ?? {};
    const sessionId = typeof data.sessionId === "string" ? data.sessionId.trim() : "";
    if (!sessionId) throw new HttpsError("invalid-argument", "sessionId manquant.");
    assertValidSessionId(sessionId);

    const videoRef = db.collection("videos").doc(sessionId);
    const snap = await videoRef.get();
    if (!snap.exists) throw new HttpsError("not-found", "Session inconnue.");

    const doc = snap.data() as VideoDoc | undefined;
    if (doc?.uid !== uid) {
      throw new HttpsError("permission-denied", "Session appartenant à un autre utilisateur.");
    }
    const {subjectUid} = await resolveUploadSubject(uid, doc);
    await assertUploadCallerEligible(uid, token ?? undefined, subjectUid);

    // Idempotent, not an error.
    //
    // finalizeUpload is a retried operation: the client re-issues it when a
    // response is lost (slow network, cold start), and by then the first call
    // may already have succeeded server-side. Production logs showed exactly
    // that — two "Session upload deja finalisee." failures surfaced to a user
    // whose video was in fact already `ready`, `optimized` and public. The
    // upload had worked; only the client believed otherwise, and it never
    // entered the optimization wait.
    //
    // Returning success here keeps every protection the previous throw
    // provided, because the protection was never the error itself — it was
    // *not writing*. A repeated call, retried or deliberate, now performs no
    // write at all: moderationStatus/visibility/isPublic cannot be reset on a
    // live video, and no client-supplied metadata can land. Ownership is
    // already enforced above, so the caller is the owner in every case that
    // reaches this point.
    if (isFinalizedUploadSession(doc)) {
      return {ok: true, alreadyFinalized: true};
    }
    if (isLiveVideoDoc(doc)) {
      return {ok: true, alreadyFinalized: true};
    }

    const persistedStoragePath = normalizeVideoStoragePath(
      sessionId,
      doc?.storagePath,
    );
    const persistedThumbnailPath = normalizeThumbnailStoragePath(
      sessionId,
      doc?.thumbnailPath,
    );
    const persistedThumbnailGuard = doc?.thumbnailGuard;

    await validateVideoUpload(persistedStoragePath);
    await validateThumbnail(persistedThumbnailPath, persistedThumbnailGuard);

    const rawMetadata = (request.data as { metadata?: UploadMetadata } | undefined)?.metadata;
    const safe: ParsedMetadata = {};

    if (rawMetadata && typeof rawMetadata === "object") {
      // ✅ Description : canonique + fallbacks legacy
      safe.description =
        asString(rawMetadata.description, 500) ??
        asString(rawMetadata.songName, 500) ??
        asString(rawMetadata.title, 500) ??
        asString(rawMetadata.desc, 500);

      // ✅ Caption : canonique + fallbacks legacy FR/EN
      safe.caption =
        asString(rawMetadata.caption, 500) ??
        asString(rawMetadata.captionText, 500) ??
        asString(rawMetadata.legend, 500) ??
        asString(rawMetadata.legende, 500) ??
        asString(rawMetadata["légende"], 500);

      safe.profilePhoto = asString(rawMetadata.profilePhoto, 600);

      safe.duration = asNumber(rawMetadata.duration);
      safe.width = asPositiveInt(rawMetadata.width);
      safe.height = asPositiveInt(rawMetadata.height);

      // NB: status/optimized ne doivent pas etre trust cote client.
      // On conserve seulement un etat terminal deja pose par l'optimiseur.
      // likes/reports/reportCount/shareCount ne sont plus acceptes ici non
      // plus: un nouveau document video n'en a jamais, et leur mutation
      // legitime passe exclusivement par les fonctions transactionnelles
      // dediees (likeVideo/reportVideo/shareVideo dans actions.ts).
    }

    // On n’écrit que les valeurs présentes dans safe
    assertVideoMetadataPolicy(safe);

    const sanitizedMetadata: Record<string, unknown> = {};
    const assignIfPresent = <K extends keyof ParsedMetadata>(key: K) => {
      const value = safe[key];
      if (value !== undefined) sanitizedMetadata[key] = value;
    };

    ([
      "description",
      "caption",
      "profilePhoto",
      "duration",
      "width",
      "height",
    ] as (keyof ParsedMetadata)[]).forEach(assignIfPresent);

    // The lifecycle state is decided inside a transaction, on a document read
    // inside that same transaction.
    //
    // resolveUploadLifecycleState was already taught to preserve both of the
    // optimizer's terminal states, but it was being handed the snapshot taken
    // at the top of this call -- before two Storage round-trips and a ranged
    // thumbnail download. optimizeMp4Video finishes inside that window on a
    // light clip, so the snapshot still said "nothing has happened" while the
    // server document already said `under_review`/`optimized: true`. The merge
    // below then wrote `processing`/`optimized: false` over it, and
    // adminSetVideoStatus refuses to approve anything whose `optimized` is not
    // true -- so the video became permanently un-approvable, and no error was
    // raised anywhere.
    //
    // Measured on adfoot-production, 2026-08-29: videos 9a9b1e2c and e40258a3
    // both carry the optimizer's own playback contract and its download token,
    // which only its final write produces, while their status still reads
    // `processing`. The heavy clips uploaded the same day were approved
    // normally, because there the client wins the race.
    //
    // A transaction closes the window instead of narrowing it: Firestore
    // aborts and retries it when the optimizer writes between the read and the
    // commit, so the retry observes the terminal state and preserves it.
    // Resolved before the transaction, because it is Storage I/O and a
    // transaction body can be replayed.
    //
    // This is the second of the two writers of the still's URL, and the one
    // that cannot lose the race: the client uploads the thumbnail and *then*
    // calls finalizeUpload, so by the time we are here the object exists.
    // optimizeMp4Video also resolves it, but it is triggered by the video
    // object landing and runs ahead of the thumbnail upload on a light clip
    // or a weak connection — in which case it wrote nothing and nothing ever
    // looked again, because no trigger fires for `thumbnails/`.
    //
    // That is why every video published from a slow connection reached the
    // profile grid with a placeholder icon instead of a frame: the document
    // carried `thumbnailPath` (a Storage path) and no `thumbnail` (a URL).
    //
    // Best effort by construction: a still that genuinely is not there leaves
    // the field absent, exactly as before, and the grid renders its fallback.
    //
    // `storage.bucket()` and not a name from config, deliberately. The object
    // was just proved to exist in that exact bucket by validateThumbnail
    // above, and createThumbnailUploadTicket uploaded it there — so the URL is
    // built from the same bucket the bytes are in, whatever it is called. A
    // project migrated from `<id>.appspot.com` to `<id>.firebasestorage.app`
    // would otherwise produce a URL pointing at a bucket the file is not in.
    let resolvedThumbnailUrl = "";
    try {
      resolvedThumbnailUrl = await resolveThumbnailDownloadUrl({
        bucketName: storage.bucket().name,
        videoId: sessionId,
        thumbnailPath: persistedThumbnailPath,
      });
    } catch (error) {
      logger.warn("thumbnail url resolution skipped", {
        videoId: sessionId,
        error,
      });
    }

    let alreadyFinalized = false;

    await db.runTransaction(async (transaction) => {
      const currentSnap = await transaction.get(videoRef);
      const currentDoc = currentSnap.data() as VideoDoc | undefined;
      if (!currentSnap.exists) {
        throw new HttpsError("not-found", "Session upload introuvable.");
      }
      if (currentDoc?.uid !== uid) {
        throw new HttpsError("permission-denied", "Session appartenant a un autre utilisateur.");
      }
      if (videoSubjectUid(currentDoc) !== subjectUid) {
        throw new HttpsError("failed-precondition", "Le joueur de la session a change.");
      }
      await assertTransactionalUploadEligibility(
        transaction, subjectUid, subjectUid === uid ? null : uid,
      );

      // Re-checked here for the same reason: a retry whose first attempt
      // committed while this one was validating must still write nothing.
      if (isFinalizedUploadSession(currentDoc) || isLiveVideoDoc(currentDoc)) {
        alreadyFinalized = true;
        return;
      }

      if (isModeratedClosedVideoDoc(currentDoc)) {
        throw new HttpsError(
          "failed-precondition",
          "Cette video a ete moderee et ne peut plus etre finalisee.",
        );
      }

      const alreadyLive = isLiveVideoDoc(currentDoc);
      const lifecycle = resolveUploadLifecycleState(currentDoc);

      transaction.set(
        videoRef,
        {
          uid,
          status: lifecycle.status,
          // Submission state, but never a downgrade: a legacy document carries
          // no `finalizedAt`, so an already-approved video can reach this write,
          // and sending it back to pending/private would unpublish it.
          ...(alreadyLive ? {} : {
            moderationStatus: "pending",
            visibility: "private",
            isPublic: false,
          }),
          optimized: lifecycle.optimized,

          // What this call is the only writer of. Recorded so a retry is a
          // no-op for the right reason -- see isFinalizedUploadSession.
          finalizedAt: fieldValue.serverTimestamp(),

          // ✅ CANONIQUE (nouveau standard)
          ...(safe.description ? {description: safe.description} : {}),
          ...(safe.caption ? {caption: safe.caption} : {}),

          // ✅ LEGACY / COMPAT (pour anciens écrans/lectures)
          ...(safe.description ? {songName: safe.description, title: safe.description} : {}),
          ...(safe.caption ? {legend: safe.caption, legende: safe.caption, captionText: safe.caption} : {}),

          // ✅ le reste
          storagePath: persistedStoragePath,
          thumbnailPath: persistedThumbnailPath,
          // The URL, not just the path. `Video.fromDoc` needs something it can
          // fetch; a Storage path is not that. Written only when the still was
          // actually found, and never over a URL the optimizer already wrote:
          // the download token is idempotent, so both writers produce the same
          // string, but leaving it out keeps the merge minimal.
          ...(resolvedThumbnailUrl && !currentDoc?.thumbnail ?
            {thumbnail: resolvedThumbnailUrl} :
            {}),
          ...(persistedThumbnailGuard?.hash ? {thumbnailHash: persistedThumbnailGuard.hash} : {}),
          ...(persistedThumbnailGuard?.size !== undefined ? {thumbnailSize: persistedThumbnailGuard.size} : {}),
          ...(persistedThumbnailGuard?.contentType ? {thumbnailContentType: persistedThumbnailGuard.contentType} : {}),

          ...sanitizedMetadata,

          updatedAt: fieldValue.serverTimestamp(),
          submittedForReviewAt: fieldValue.serverTimestamp(),
        },
        {merge: true},
      );
    });

    return alreadyFinalized ?
      {ok: true, alreadyFinalized: true} :
      {ok: true};
  },
);
