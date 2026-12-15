/* eslint-disable linebreak-style */
/* eslint-disable @typescript-eslint/no-explicit-any */
/* eslint-disable require-jsdoc */
/* eslint-disable max-len */

import {accountUnavailable, unpublishedManagedPlayer} from "./account_access";
import {HttpsError, onCall} from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";
import {db, fieldValue, messaging, storage} from "./firebase";
import {MOBILE_CALLABLE_OPTIONS} from "./function_runtime";
import {resolveCallableAuth} from "./callable_auth";
import {normalizeNotificationText} from "./notification_text";
import {videoConsentGranted, videoSubjectUid} from "./profile_access_sync";
import {socialCardObjectPath} from "./social_card";
import {
  APNS_ALERT_OPTIONS,
  getUserPushTokens,
  MAX_MULTICAST_TOKENS,
  registeredDevices,
  storeDevices,
  tokenKey,
  pushTokenRef,
  reportPushSendFailure,
} from "./push_delivery";
import {enqueueFanoutCampaign} from "./fanout_campaigns";
import {scanFreeText} from "./contact_redaction";
import {isActiveAdminProfile, isSafeDocumentId} from "./admin_account_support";

type SuccessResponse<T> = {
  success: true;
  code: string;
  message: string;
  data?: T;
};

type ErrorResponse = {
  success: false;
  code: string;
  message: string;
  retriable?: boolean;
};

type ActionResponse<T> = SuccessResponse<T> | ErrorResponse;
type FanoutStats = {queued: boolean};

const ok = <T>(code: string, message: string, data?: T): SuccessResponse<T> => ({
  success: true,
  code,
  message,
  data,
});

const err = (code: string, message: string, retriable = false): ErrorResponse => ({
  success: false,
  code,
  message,
  retriable,
});

/**
 * Reads a positive integer from the environment, falling back on nonsense.
 *
 * @param {string | undefined} rawValue Raw environment variable value.
 * @param {number} fallback Value used when the variable is unset or invalid.
 * @return {number} Parsed integer or fallback.
 */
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

// Blast-radius controls on the outbound push paths.
//
// These are the only mobile callables whose effect reaches beyond the caller:
// one authenticated sendOfferFanout pushes a notification to *every* player in
// the database. Ownership of the offer is checked, but owning an offer places
// no ceiling on how often it may be announced, so nothing stopped a single
// account from notifying the whole user base in a loop — at real FCM cost and
// with users uninstalling over the spam.
//
// This matters more than it would elsewhere because App Check runs in "soft"
// mode by design (see function_runtime.ts): there is no platform attestation
// gate in front of these handlers, so the ceiling has to live here.
// 10/hour, not tighter. The mobile client treats a fanout failure as silent
// (ToastLevel.none) so the offer still publishes — which means a ceiling low
// enough to catch a busy recruiter would drop real announcements with nobody
// ever told. One fanout per published offer is the legitimate shape; ten in an
// hour is already far past it, while still bounding a scripted loop.
const MAX_FANOUTS_PER_HOUR = parsePositiveIntEnv(
  process.env.MAX_FANOUTS_PER_HOUR,
  10,
);
const FANOUT_WINDOW_MS = 60 * 60 * 1000;

// Chat is the caller here, one push per message sent. Generous enough that a
// heated real conversation never trips it, low enough to bound a scripted
// loop. Rejection is safe by construction: ChatController.sendMessage already
// treats push delivery as non-blocking, so the message itself still lands.
const MAX_DIRECT_PUSHES_PER_MINUTE = parsePositiveIntEnv(
  process.env.MAX_DIRECT_PUSHES_PER_MINUTE,
  30,
);

type AuthenticatedCallableRequestLike = {
  auth?: {uid?: string; token?: Record<string, unknown> | null} | null;
  rawRequest?: {
    headers?: Record<string, string | string[] | undefined>;
  } | null;
};

async function requireAuth(
  request: AuthenticatedCallableRequestLike,
): Promise<string> {
  const {uid} = await resolveCallableAuth(request);
  return uid;
}

function getString(data: unknown, key: string): string {
  if (typeof data !== "object" || data === null) return "";
  const value = (data as Record<string, unknown>)[key];
  return typeof value === "string" ? value.trim() : "";
}

function getNestedString(data: unknown, path: string): string {
  if (typeof data !== "object" || data === null) return "";
  const parts = path.split(".").filter(Boolean);
  let current: unknown = data;

  for (const part of parts) {
    if (typeof current !== "object" || current === null) return "";
    current = (current as Record<string, unknown>)[part];
  }

  return typeof current === "string" ? current.trim() : "";
}

function sanitizeStringArray(raw: unknown): string[] {
  if (!Array.isArray(raw)) return [];
  return raw.map((v) => String(v));
}

function getNumber(data: unknown, key: string): number {
  if (typeof data !== "object" || data === null) return 0;
  const value = (data as Record<string, unknown>)[key];
  return typeof value === "number" ? value : 0;
}

function getSafeStoragePath(
  rawPath: unknown,
  options: {prefix: string; videoId: string}
): string | null {
  if (typeof rawPath !== "string") return null;

  const normalized = rawPath.trim().replace(/^\/+/, "");
  if (!normalized || normalized.includes("..")) return null;
  if (!normalized.startsWith(options.prefix)) return null;
  if (!normalized.includes(options.videoId)) return null;

  return normalized;
}

function collectOwnedVideoAssetPaths(
  videoId: string,
  data: Record<string, unknown>
): string[] {
  const paths = new Set<string>([
    `videos/${videoId}.mp4`,
    `thumbnails/thumbnail_${videoId}.jpg`,
    `thumbnails/thumbnail_${videoId}.jpeg`,
    `thumbnails/thumbnail_${videoId}.png`,
    // The rendered social preview. Derived from the video, carries a frame of
    // it, and is served from a public download URL -- so it has to leave with
    // the video rather than outlive it in the bucket.
    socialCardObjectPath(videoId),
  ]);

  const storagePath = getSafeStoragePath(data.storagePath, {
    prefix: "videos/",
    videoId,
  });
  if (storagePath) {
    paths.add(storagePath);
  }

  const thumbnailPath = getSafeStoragePath(data.thumbnailPath, {
    prefix: "thumbnails/",
    videoId,
  });
  if (thumbnailPath) {
    paths.add(thumbnailPath);
  }

  // Companion renditions live under `mp4/{videoId}/`, outside the fixed
  // paths above. Without this, an owner deleting their own video left every
  // extra rendition behind in the bucket forever -- billed, publicly
  // readable, and unreachable by anything but a manual sweep. The admin
  // deletion path already walked `sources`; this one never did.
  for (const source of collectSourceRecords(data)) {
    const renditionPath = getSafeStoragePath(source.path, {
      prefix: "mp4/",
      videoId,
    });
    if (renditionPath) {
      paths.add(renditionPath);
    }
  }

  return Array.from(paths);
}

/**
 * Every playback-source record a video document can carry.
 *
 * Reads both the flat `sources` array and the `playback` contract, because a
 * document written by an older function version may have only one of them.
 * @param {Record<string, unknown>} data Video document data.
 * @return {Array<Record<string, unknown>>} Source records found, if any.
 */
function collectSourceRecords(
  data: Record<string, unknown>
): Array<Record<string, unknown>> {
  const records: Array<Record<string, unknown>> = [];

  const push = (value: unknown): void => {
    if (value && typeof value === "object" && !Array.isArray(value)) {
      records.push(value as Record<string, unknown>);
    }
  };

  if (Array.isArray(data.sources)) {
    for (const source of data.sources) push(source);
  }

  const playback = data.playback;
  if (playback && typeof playback === "object" && !Array.isArray(playback)) {
    const contract = playback as Record<string, unknown>;
    push(contract.sourceAsset);
    push(contract.fallback);
    if (Array.isArray(contract.sources)) {
      for (const source of contract.sources) push(source);
    }
  }

  return records;
}

async function deleteStorageObjectIfExists(path: string): Promise<void> {
  try {
    await storage.bucket().file(path).delete();
  } catch (error) {
    const code = (error as {code?: number | string}).code;
    if (code === 404 || code === "404") {
      return;
    }
    throw error;
  }
}

async function cleanupVideoAssets(
  videoId: string,
  data: Record<string, unknown>
): Promise<void> {
  const paths = collectOwnedVideoAssetPaths(videoId, data);

  for (const path of paths) {
    try {
      await deleteStorageObjectIfExists(path);
    } catch (error) {
      logger.warn("⚠️ deleteVideo asset cleanup skipped", {
        videoId,
        path,
        error: (error as Error).message || String(error),
      });
    }
  }
}

function timestampToMillis(value: unknown): number {
  if (!value) return 0;
  const candidate = value as any;
  if (typeof candidate.toMillis === "function") {
    return Number(candidate.toMillis()) || 0;
  }
  return 0;
}

/**
 * Fixed-window per-key call throttle backed by a small Firestore doc,
 * evaluated inside a transaction so concurrent calls can't race past the
 * limit. Used to stop a single account from hammering logging endpoints —
 * there's no per-entry validation that can catch call *frequency*, only a
 * server-side counter can.
 * @param {string} collection Collection to store the rate-limit doc in.
 * @param {string} key Doc id — usually the caller's uid.
 * @param {number} maxCalls Max calls allowed within the window.
 * @param {number} windowMs Window length in milliseconds.
 */
async function enforceCallRateLimit(
  collection: string,
  key: string,
  maxCalls: number,
  windowMs: number,
): Promise<void> {
  const ref = db.collection(collection).doc(key);
  const now = Date.now();

  await db.runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    const data = snap.data() || {};
    const windowStartMs = timestampToMillis(data.windowStart);
    const count = typeof data.count === "number" ? data.count : 0;

    if (!windowStartMs || now - windowStartMs > windowMs) {
      tx.set(ref, {
        windowStart: fieldValue.serverTimestamp(),
        count: 1,
        updatedAt: fieldValue.serverTimestamp(),
      });
      return;
    }

    if (count >= maxCalls) {
      throw new HttpsError(
        "resource-exhausted",
        "Trop de requêtes. Réessaie dans quelques instants.",
      );
    }

    tx.update(ref, {
      count: fieldValue.increment(1),
      updatedAt: fieldValue.serverTimestamp(),
    });
  });
}

function safeJson(value: unknown): Record<string, unknown> {
  if (typeof value !== "object" || value === null) return {};
  try {
    return JSON.parse(JSON.stringify(value));
  } catch (e) {
    logger.warn("⚠️ safeJson fallback:", (e as Error).message);
    return {};
  }
}

function clampSampleRate(value: string | undefined, fallback: number): number {
  const parsed = Number(value);
  if (!Number.isFinite(parsed)) return fallback;
  if (parsed <= 0) return 0;
  if (parsed >= 1) return 1;
  return parsed;
}

const videoManagerInfoLogSampleRate = clampSampleRate(
  process.env.VIDEO_MANAGER_INFO_LOG_SAMPLE_RATE,
  0,
);

/**
 * Retention for the two diagnostic collections, in days.
 *
 * Neither client_logs nor video_action_logs had any: no TTL policy, no purge
 * job in cleanup.ts, and `fieldOverrides` empty in firestore.indexes.json.
 * They grew for the life of the project. 648 documents for fifteen testers is
 * nothing; the trajectory is the problem, and so is an admin console that gets
 * slower every month for data nobody reads after a release has shipped.
 *
 * Errors are kept longer than telemetry because they are what a postmortem
 * reads. Both fields are consumed by a Firestore TTL policy on `expireAt`,
 * which has to be enabled once per collection in the console or via gcloud --
 * see docs/cloud-cost-control-plan.md. Until it is, this field is inert and
 * costs one timestamp per document.
 */
const CLIENT_LOG_RETENTION_DAYS = 90;
const TELEMETRY_LOG_RETENTION_DAYS = 30;

/**
 * The instant a diagnostic document becomes eligible for TTL deletion.
 *
 * @param {number} retentionDays How long to keep the document.
 * @return {Date} Expiry instant.
 */
function logExpiryDate(retentionDays: number): Date {
  return new Date(Date.now() + retentionDays * 24 * 60 * 60 * 1000);
}

function shouldPersistClientLog(entry: {level: string; source: string}): boolean {
  if (entry.source !== "video_manager") return true;
  if (entry.level === "error" || entry.level === "warning") return true;
  return Math.random() < videoManagerInfoLogSampleRate;
}

function hasAdminClaimToken(
  token: Record<string, unknown> | null | undefined,
): boolean {
  return token?.admin === true ||
    token?.platformAdmin === true ||
    token?.superAdmin === true;
}

async function assertCanInteractWithVideo(
  tx: FirebaseFirestore.Transaction,
  uid: string,
  token: Record<string, unknown> | null | undefined,
  videoData: Record<string, unknown>,
): Promise<void> {
  const callerSnap = await tx.get(db.collection("users").doc(uid));
  const callerData = callerSnap.data();
  if (!callerSnap.exists || !callerData ||
    accountUnavailable(callerData) || callerData.estActif === false) {
    throw new HttpsError("permission-denied", "Compte inactif.");
  }

  if (getString(videoData, "status") !== "ready") {
    throw new HttpsError("failed-precondition", "Vidéo indisponible.");
  }
  if (!videoConsentGranted(videoData)) {
    throw new HttpsError("permission-denied", "Vidéo indisponible.");
  }

  const ownerUid = getString(videoData, "uid");
  const subjectUid = videoSubjectUid(videoData) ?? ownerUid;
  if ((hasAdminClaimToken(token) && isActiveAdminProfile(callerData)) || uid === ownerUid || uid === subjectUid) {
    return;
  }

  const subjectSnap = subjectUid ?
    await tx.get(db.collection("users").doc(subjectUid)) :
    null;
  const subject = subjectSnap?.data();
  if (!subjectSnap?.exists || !subject ||
    accountUnavailable(subject) || unpublishedManagedPlayer(subject) ||
    subject.estActif === false ||
    subject.profilePublic === false) {
    throw new HttpsError("permission-denied", "Vidéo indisponible.");
  }

  if (subject.isMinorProfile !== false) {
    const isVerifiedRecruiter =
      (callerData.role === "recruteur" || callerData.role === "club") &&
      (callerData.profileVerified === true ||
        callerData.profileVerificationStatus === "verified");
    const minorViewable = subject.profilePublic === true &&
      subject.minorProfileApproved === true &&
      subject.minorMediaPurgePending !== true &&
      subject.minorMediaConsentApproved === true &&
      isVerifiedRecruiter;
    if (!minorViewable) {
      throw new HttpsError("permission-denied", "Vidéo indisponible.");
    }
  }
}

/**
 * Toggle like sur une vidéo
 */
export const likeVideo = onCall(
  MOBILE_CALLABLE_OPTIONS,
  async (request): Promise<ActionResponse<{liked: boolean; likes: number}>> => {
    const {uid, token} = await resolveCallableAuth(request);

    const videoId = getString(request.data, "videoId");
    if (!isSafeDocumentId(videoId)) {
      throw new HttpsError("invalid-argument", "videoId manquant.");
    }

    const ref = db.collection("videos").doc(videoId);

    try {
      const result = await db.runTransaction(async (tx) => {
        const snap = await tx.get(ref);
        if (!snap.exists) {
          throw new HttpsError("not-found", "Vidéo introuvable.");
        }

        const data = (snap.data() || {}) as Record<string, unknown>;
        await assertCanInteractWithVideo(tx, uid, token, data);
        const likes = sanitizeStringArray(data.likes);
        const hasLiked = likes.includes(uid);

        tx.update(
          ref,
          hasLiked ?
            {likes: fieldValue.arrayRemove(uid)} :
            {likes: fieldValue.arrayUnion(uid)}
        );

        return {
          liked: !hasLiked,
          likes: hasLiked ? Math.max(0, likes.length - 1) : likes.length + 1,
        };
      });

      return ok(
        "like-toggled",
        result.liked ? "Like ajouté." : "Like retiré.",
        result
      );
    } catch (error) {
      logger.error("❌ likeVideo error", error);
      if (error instanceof HttpsError) throw error;
      return err("like_failed", "Impossible de traiter le like pour le moment.", true);
    }
  }
);

/**
 * Signaler une vidéo
 */
export const reportVideo = onCall(
  MOBILE_CALLABLE_OPTIONS,
  async (request): Promise<ActionResponse<{reportCount: number}>> => {
    const {uid, token} = await resolveCallableAuth(request);

    const videoId = getString(request.data, "videoId");
    if (!isSafeDocumentId(videoId)) {
      throw new HttpsError("invalid-argument", "videoId manquant.");
    }

    const ref = db.collection("videos").doc(videoId);

    try {
      const result = await db.runTransaction(async (tx) => {
        const snap = await tx.get(ref);
        if (!snap.exists) {
          throw new HttpsError("not-found", "Vidéo introuvable.");
        }

        const data = (snap.data() || {}) as Record<string, unknown>;
        await assertCanInteractWithVideo(tx, uid, token, data);
        const reports = sanitizeStringArray(data.reports);
        if (reports.includes(uid)) {
          return {alreadyReported: true, count: reports.length};
        }

        tx.update(ref, {
          reports: fieldValue.arrayUnion(uid),
          reportCount: fieldValue.increment(1),
        });

        return {alreadyReported: false, count: reports.length + 1};
      });

      if (result.alreadyReported) {
        return err("already_reported", "Tu as déjà signalé cette vidéo.");
      }

      return ok("reported", "Signalement envoyé, merci !", {
        reportCount: result.count,
      });
    } catch (error) {
      logger.error("❌ reportVideo error", error);
      if (error instanceof HttpsError) throw error;
      return err("report_failed", "Impossible d’enregistrer le signalement.", true);
    }
  }
);

/**
 * Suppression d’une vidéo
 */
export const deleteVideo = onCall(
  MOBILE_CALLABLE_OPTIONS,
  async (request): Promise<ActionResponse<null>> => {
    const uid = await requireAuth(request);

    const videoId = getString(request.data, "videoId");
    if (!isSafeDocumentId(videoId)) {
      throw new HttpsError("invalid-argument", "videoId manquant.");
    }

    const callerSnap = await db.collection("users").doc(uid).get();
    if (!callerSnap.exists || accountUnavailable(callerSnap.data())) {
      throw new HttpsError("permission-denied", "Compte inactif.");
    }

    const ref = db.collection("videos").doc(videoId);

    try {
      const snap = await ref.get();
      if (!snap.exists) {
        throw new HttpsError("not-found", "Vidéo introuvable.");
      }

      const data = (snap.data() || {}) as Record<string, unknown>;
      const ownerId = getString(data, "uid");
      // Le joueur montre peut retirer une video de lui, meme publiee par son
      // club. C'est la ligne du lot L5 appliquee au concret : le club
      // controle le dossier sportif, jamais la personne.
      //
      // firestore.rules l'autorise depuis e36d248 (`videoSubjectUid()` dans la
      // regle de suppression), et ce callable le refusait encore a tout autre
      // que l'auteur. Un invariant affirme dans un fichier et contredit dans
      // l'autre est exactement le genre d'ecart qui survit a la raison pour
      // laquelle il etait sans consequence : ici, l'interesse n'avait aucun
      // recours contre une sequence qui le montre.
      const subjectId = videoSubjectUid(data) ?? ownerId;

      if (ownerId !== uid && subjectId !== uid) {
        throw new HttpsError(
          "permission-denied",
          "Suppression reservee au proprietaire ou au joueur concerne.",
        );
      }

      await ref.delete();
      await cleanupVideoAssets(videoId, data);
      return ok("deleted", "Vidéo supprimée.");
    } catch (error) {
      logger.error("❌ deleteVideo error", error);
      if (error instanceof HttpsError) throw error;
      return err("delete_failed", "Suppression impossible pour le moment.", true);
    }
  }
);

/**
 * Enregistrement du partage (auth + anti-spam)
 */
export const shareVideo = onCall(
  MOBILE_CALLABLE_OPTIONS,
  async (request): Promise<ActionResponse<{shareCount: number}>> => {
    const {uid, token} = await resolveCallableAuth(request);

    const videoId = getString(request.data, "videoId");
    if (!isSafeDocumentId(videoId)) {
      throw new HttpsError("invalid-argument", "videoId manquant.");
    }

    const now = Date.now();
    const throttleMs = 15_000;

    const videoRef = db.collection("videos").doc(videoId);
    const throttleRef =
      db.collection("video_share_limits").doc(`${videoId}_${uid}`);

    try {
      const result = await db.runTransaction(async (tx) => {
        const snap = await tx.get(videoRef);
        if (!snap.exists) {
          throw new HttpsError("not-found", "Vidéo introuvable.");
        }

        const videoData = (snap.data() || {}) as Record<string, unknown>;
        await assertCanInteractWithVideo(tx, uid, token, videoData);

        const shareSnap = await tx.get(throttleRef);
        const shareData = shareSnap.data() || {};
        const lastShareMs = timestampToMillis(shareData.lastShare);

        if (lastShareMs && now - lastShareMs < throttleMs) {
          const remaining =
            Math.ceil((throttleMs - (now - lastShareMs)) / 1000);
          throw new HttpsError(
            "resource-exhausted",
            `Partage trop fréquent. Réessaie dans ${remaining}s.`
          );
        }

        const currentShareCount = getNumber(videoData, "shareCount");

        tx.update(videoRef, {shareCount: fieldValue.increment(1)});
        tx.set(
          throttleRef,
          {
            videoId,
            userId: uid,
            lastShare: fieldValue.serverTimestamp(),
            count: fieldValue.increment(1),
            updatedAt: fieldValue.serverTimestamp(),
          },
          {merge: true}
        );

        return {shareCount: currentShareCount + 1};
      });

      return ok("shared", "Partage enregistré.", result);
    } catch (error) {
      logger.error("❌ shareVideo error", error);
      if (error instanceof HttpsError) throw error;
      return err("share_failed", "Impossible d’enregistrer le partage.", true);
    }
  }
);

/**
 * Réception batch des logs client
 */
/**
 * @param {string} senderUid UID de l'expéditeur
 * @param {string} recipientUid UID du destinataire
 * @param {string} contextType Type de contexte (message only)
 * @param {string} contextData ID du contexte
 * @return {Promise<void>}
 */
async function assertPushPermission(
  senderUid: string,
  recipientUid: string,
  contextType: string,
  contextData: string
): Promise<void> {
  if (recipientUid === senderUid) {
    throw new HttpsError("invalid-argument", "recipientUid invalide.");
  }

  if (contextType === "message") {
    const convSnap = await db.collection("conversations").doc(contextData).get();
    if (!convSnap.exists) {
      throw new HttpsError("not-found", "Conversation introuvable.");
    }

    const ids = sanitizeStringArray(convSnap.data()?.utilisateurIds);
    if (!ids.includes(senderUid) || !ids.includes(recipientUid)) {
      throw new HttpsError(
        "permission-denied",
        "Envoi interdit pour cette conversation."
      );
    }
    const [forwardBlock, reverseBlock] = await Promise.all([
      db.collection("blocks").doc(`${senderUid}_${recipientUid}`).get(),
      db.collection("blocks").doc(`${recipientUid}_${senderUid}`).get(),
    ]);
    if (forwardBlock.exists || reverseBlock.exists) {
      throw new HttpsError("permission-denied", "Conversation bloquée.");
    }
    return;
  }

  // Offers and events use sendOfferFanout/sendEventFanout. A direct callable
  // has no recipient relationship to validate and would let the owner send
  // arbitrary copy to any active account.
  throw new HttpsError("permission-denied", "Notification directe interdite.");
}

async function messageBodyForPush(
  conversationId: string,
  messageId: string,
  senderUid: string,
  recipientUid: string,
): Promise<string> {
  if (!messageId || messageId.length > 128 || messageId.includes("/")) {
    throw new HttpsError("invalid-argument", "messageId invalide.");
  }
  const messageSnap = await db.collection("conversations").doc(conversationId)
    .collection("messages").doc(messageId).get();
  const data = messageSnap.data();
  if (!data || getString(data, "expediteurId") !== senderUid ||
      getString(data, "destinataireId") !== recipientUid) {
    throw new HttpsError("permission-denied", "Message non autorisé.");
  }
  const sentAtMs = timestampToMillis(data.dateEnvoi);
  const messageAgeMs = Date.now() - sentAtMs;
  if (!sentAtMs || messageAgeMs < -60_000 || messageAgeMs > 5 * 60_000) {
    throw new HttpsError(
      "failed-precondition",
      "Ce message est trop ancien pour déclencher une notification.",
    );
  }
  const body = normalizeNotificationText(getString(data, "contenu"), 300);
  if (!body) {
    throw new HttpsError("invalid-argument", "Message vide.");
  }
  return body;
}

async function assertActiveSender(senderUid: string): Promise<void> {
  const senderSnap = await db.collection("users").doc(senderUid).get();
  const senderData = senderSnap.data();
  if (
    !senderSnap.exists ||
    !senderData ||
    accountUnavailable(senderData) ||
    senderData.estActif === false
  ) {
    throw new HttpsError("permission-denied", "Compte expéditeur inactif.");
  }
}

async function assertOfferOwner(senderUid: string, offerId: string): Promise<void> {
  await assertActiveSender(senderUid);
  const offerSnap = await db.collection("offres").doc(offerId).get();
  if (!offerSnap.exists) {
    throw new HttpsError("not-found", "Offre introuvable.");
  }

  const offerData = offerSnap.data() ?? {};
  const ownerId = getNestedString(offerData, "recruteur.uid");
  if (ownerId !== senderUid) {
    throw new HttpsError(
      "permission-denied",
      "Seul le recruteur de l'offre peut notifier."
    );
  }
  const statut = getString(offerData, "statut").toLowerCase();
  if (statut && statut !== "ouverte") {
    throw new HttpsError(
      "failed-precondition",
      "Seule une offre ouverte peut déclencher une notification.",
    );
  }
}

async function assertEventOwner(senderUid: string, eventId: string): Promise<void> {
  await assertActiveSender(senderUid);
  const eventSnap = await db.collection("events").doc(eventId).get();
  if (!eventSnap.exists) {
    throw new HttpsError("not-found", "Événement introuvable.");
  }

  const eventData = eventSnap.data() ?? {};
  const ownerId = getNestedString(eventData, "organisateur.uid");
  if (ownerId !== senderUid) {
    throw new HttpsError(
      "permission-denied",
      "Seul l'organisateur peut notifier."
    );
  }
  const statut = getString(eventData, "statut").toLowerCase();
  if (statut && statut !== "ouvert") {
    throw new HttpsError(
      "failed-precondition",
      "Seul un événement ouvert peut déclencher une notification.",
    );
  }
}

async function sendFanoutToPlayers(params: {
  senderUid: string;
  title: string;
  body: string;
  contextType: "offre" | "event";
  contextData: string;
}): Promise<FanoutStats> {
  await enqueueFanoutCampaign(params);
  return {queued: true};
}

/**
 * Envoi push securise via backend (plus de cle privee cote client)
 */
export const sendUserPush = onCall(
  MOBILE_CALLABLE_OPTIONS,
  async (request): Promise<ActionResponse<{sent: boolean}>> => {
    const uid = await requireAuth(request);

    const recipientUid = getString(request.data, "recipientUid");
    const contextType = getString(request.data, "contextType");
    const contextData = getString(request.data, "contextData");
    const messageId = getString(request.data, "messageId");
    const title = normalizeNotificationText(getString(request.data, "title"), 120);
    const body = normalizeNotificationText(getString(request.data, "body"), 300);

    if (
      !isSafeDocumentId(recipientUid) ||
      !contextType ||
      !isSafeDocumentId(contextData) ||
      !title ||
      !body
    ) {
      throw new HttpsError("invalid-argument", "Paramètres push invalides.");
    }

    await assertActiveSender(uid);
    await assertPushPermission(uid, recipientUid, contextType, contextData);
    const safeBody = contextType === "message" ?
      await messageBodyForPush(contextData, messageId, uid, recipientUid) : body;
    const safeTitle = contextType === "message" ? "Message" : title;
    await enforceCallRateLimit(
      "push_call_limits",
      `directPush_${uid}`,
      MAX_DIRECT_PUSHES_PER_MINUTE,
      60_000,
    );

    const userSnap = await db.collection("users").doc(recipientUid).get();
    if (!userSnap.exists) {
      throw new HttpsError("not-found", "Destinataire introuvable.");
    }
    const recipientData = userSnap.data() ?? {};
    if (accountUnavailable(recipientData) || recipientData.estActif === false) {
      throw new HttpsError("permission-denied", "Destinataire inactif.");
    }
    if (recipientData.isMinorProfile === true) {
      throw new HttpsError(
        "permission-denied",
        "Notification directe indisponible pour ce profil.",
      );
    }
    if (contextType === "message") {
      if (recipientData.allowMessages === false) {
        return ok("messages_disabled", "Messagerie désactivée.", {sent: false});
      }
      const activeAtMs = timestampToMillis(recipientData.activeAt);
      if (getString(recipientData, "activeConversationId") === contextData &&
          activeAtMs > 0 && Date.now() - activeAtMs <= 25_000) {
        return ok("recipient_active", "Conversation déjà ouverte.", {sent: false});
      }
    }

    const tokens = await getUserPushTokens(recipientUid);
    if (!tokens.length) {
      return err("token_missing", "Destinataire sans token FCM.");
    }

    // A persisted message can trigger at most one direct push, even when the
    // caller retries the callable or makes concurrent requests.
    const receiptRef = contextType === "message" ?
      db.collection("push_message_receipts").doc(contextData)
        .collection("messages").doc(messageId) : null;
    if (receiptRef) {
      const claimed = await db.runTransaction(async (tx) => {
        const receipt = await tx.get(receiptRef);
        if (receipt.exists) return false;
        // The document path already identifies the message.
        tx.create(receiptRef, {
          createdAt: fieldValue.serverTimestamp(),
        });
        return true;
      });
      if (!claimed) return ok("already_sent", "Notification déjà traitée.", {sent: false});
    }

    try {
      const response = await messaging.sendEachForMulticast({
        tokens,
        notification: {title: safeTitle, body: safeBody},
        data: {
          type: contextType,
          id: contextData,
          senderId: uid,
        },
        android: {
          priority: "high",
          notification: {
            channelId: "high_importance_channel",
            sound: "default",
          },
        },
        apns: APNS_ALERT_OPTIONS,
      });

      const failures = await Promise.all(response.responses.map((result, i) =>
        result.success ? null : reportPushSendFailure({error: result.error, uid: recipientUid,
          token: tokens[i], reason: "user_push"})));
      if (!response.successCount) {
        if (receiptRef) await receiptRef.delete();
        if (failures.every((kind) => kind === "token_unregistered")) return err("token_stale", "Destinataire injoignable.");
        if (failures.includes("apns_credential")) return err("apns_unconfigured", "Notifications iOS indisponibles.");
        return err("push_failed", "Échec envoi notification.", true);
      }
      return ok("sent", "Notification envoyée.", {sent: true});
    } catch (error) {
      if (receiptRef) {
        await receiptRef.delete().catch((releaseError) => {
          logger.error("Unable to release failed message push receipt", releaseError);
        });
      }
      logger.error("❌ sendUserPush error", error);
      return err("push_failed", "Échec envoi notification.", true);
    }
  }
);

/**
 * Platforms a registration token may come from.
 *
 * Anything else is stored as `unknown` rather than rejected: an older build
 * sends no platform at all, and refusing its token would cost that install
 * its notifications over a diagnostic field.
 */
const PUSH_TOKEN_PLATFORMS = new Set([
  "android",
  "ios",
  "macos",
  "web",
  "windows",
  "linux",
  "fuchsia",
]);

export const saveUserFcmToken = onCall(
  MOBILE_CALLABLE_OPTIONS,
  async (request): Promise<ActionResponse<{saved: boolean}>> => {
    const uid = await requireAuth(request);
    const token = getString(request.data, "token");

    if (!token || token.length > 4096) {
      throw new HttpsError("invalid-argument", "Token FCM invalide.");
    }

    // Which platform registered, and from which build.
    //
    // The token document carried neither, and the absence cost two rounds of
    // guessing during the iOS notification outage: `user_push_tokens` listed
    // a dozen entries and nothing in it said whether a single one belonged to
    // an iPhone. "No iOS device has ever registered" and "iOS registers but
    // delivery fails" are different faults with different repairs, and the
    // only data that separates them is this.
    const rawPlatform = getString(request.data, "platform")
      .trim()
      .toLowerCase();
    const platform = PUSH_TOKEN_PLATFORMS.has(rawPlatform) ?
      rawPlatform :
      "unknown";
    const appVersion = getString(request.data, "appVersion").trim().slice(0, 40);

    const userRef = db.collection("users").doc(uid);
    const id = getString(request.data, "installationId") || "legacy";
    if (id !== "legacy" && !/^[a-zA-Z0-9-]{16,64}$/.test(id)) {
      throw new HttpsError("invalid-argument", "Installation invalide.");
    }
    const collection = db.collection("user_push_tokens");
    await db.runTransaction(async (tx) => {
      const [user, own] = await tx.getAll(userRef, pushTokenRef(uid));
      if (!user.exists) throw new HttpsError("not-found", "Profil utilisateur introuvable.");
      if (accountUnavailable(user.data())) {
        throw new HttpsError("permission-denied", "Compte désactivé.");
      }
      const lookups = [collection.where("token", "==", token),
        collection.where("tokenKeys", "array-contains", tokenKey(token))];
      if (id !== "legacy") lookups.push(collection.where("installationIds", "array-contains", id));
      const holders = await Promise.all(lookups.map((query) => tx.get(query)));
      const oldProfiles = await tx.get(db.collection("users").where("fcmToken", "==", token));
      for (const profile of oldProfiles.docs) {
        if (profile.id !== uid) tx.update(profile.ref, {fcmToken: fieldValue.delete(), fcmTokenUpdatedAt: fieldValue.delete()});
      }
      const unique = new Map(holders.flatMap((page) => page.docs).map((doc) => [doc.id, doc]));
      for (const [holder, snap] of unique) {
        if (holder === uid) continue;
        const remaining = registeredDevices(snap.data()).filter((d) =>
          d.token !== token && (id === "legacy" || d.id !== id));
        storeDevices(tx, snap.ref, remaining);
      }
      const devices = registeredDevices(own.data()).filter((d) => d.token !== token && d.id !== id);
      if (devices.length >= MAX_MULTICAST_TOKENS) throw new HttpsError("resource-exhausted", "Limite d’appareils atteinte.");
      storeDevices(tx, own.ref, [...devices, {id, token, platform, appVersion}]);
      tx.update(userRef, {fcmToken: fieldValue.delete(), fcmTokenUpdatedAt: fieldValue.delete()});
    });

    return ok("saved", "Token FCM enregistre.", {saved: true});
  }
);

export const clearUserFcmToken = onCall(
  MOBILE_CALLABLE_OPTIONS,
  async (request): Promise<ActionResponse<{cleared: boolean}>> => {
    const uid = await requireAuth(request);
    const token = getString(request.data, "token");
    const ref = pushTokenRef(uid);
    const id = getString(request.data, "installationId");
    if (!token && !id) {
      return ok("token_missing", "Aucun appareil identifie.", {cleared: false});
    }
    return db.runTransaction(async (tx) => {
      const snap = await tx.get(ref);
      const devices = registeredDevices(snap.data());
      const remaining = devices.filter((d) => {
        if (!id) return d.token !== token;
        if (d.id === "legacy") return !token || d.token !== token;
        return d.id !== id || (!!token && d.token !== token);
      });
      if (devices.length === remaining.length) {
        return ok("already_cleared", "Appareil deja detache.", {cleared: false});
      }
      storeDevices(tx, ref, remaining);
      return ok("cleared", "Token FCM supprimé.", {cleared: true});
    });
  }
);

/**
 * Titre ou corps d'un fanout, nettoye du texte de contact puis borne a
 * nouveau : scanFreeText peut raccourcir le texte jusqu'a le vider, et
 * c'est ce second recours au repli qui evite une notification sans objet.
 * @param {unknown} data Charge utile brute du callable.
 * @param {string} key Champ a lire (`title` ou `body`).
 * @param {number} maxLen Longueur maximale avant nettoyage.
 * @param {string} fallback Texte utilise si le champ est vide une fois nettoye.
 * @return {string} Texte pret a etre envoye.
 */
function sanitizeFanoutText(
  data: unknown, key: string, maxLen: number, fallback: string,
): string {
  const raw = getString(data, key).slice(0, maxLen) || fallback;
  return scanFreeText(raw).cleaned.trim() || fallback;
}

export const sendOfferFanout = onCall(
  MOBILE_CALLABLE_OPTIONS,
  async (request): Promise<ActionResponse<FanoutStats>> => {
    const uid = await requireAuth(request);

    const offerId = getString(request.data, "offerId");
    if (!isSafeDocumentId(offerId)) {
      throw new HttpsError("invalid-argument", "offerId manquant.");
    }

    await assertOfferOwner(uid, offerId);
    await enforceCallRateLimit(
      "push_call_limits",
      `fanout_${uid}`,
      MAX_FANOUTS_PER_HOUR,
      FANOUT_WINDOW_MS,
    );

    const title = sanitizeFanoutText(
      request.data, "title", 120, "Nouvelle offre disponible",
    );
    const body = sanitizeFanoutText(
      request.data, "body", 300, "Une nouvelle offre a ete publiee.",
    );

    try {
      const stats = await sendFanoutToPlayers({
        senderUid: uid,
        title,
        body,
        contextType: "offre",
        contextData: offerId,
      });
      return ok("fanout_queued", "Notifications offre programmées.", stats);
    } catch (error) {
      logger.error("❌ sendOfferFanout error", error);
      return err("fanout_failed", "Échec fanout offre.", true);
    }
  }
);

export const sendEventFanout = onCall(
  MOBILE_CALLABLE_OPTIONS,
  async (request): Promise<ActionResponse<FanoutStats>> => {
    const uid = await requireAuth(request);

    const eventId = getString(request.data, "eventId");
    if (!isSafeDocumentId(eventId)) {
      throw new HttpsError("invalid-argument", "eventId manquant.");
    }

    await assertEventOwner(uid, eventId);
    // Shares the counter with sendOfferFanout on purpose: the cost and the
    // spam land on the same players regardless of which one produced them.
    await enforceCallRateLimit(
      "push_call_limits",
      `fanout_${uid}`,
      MAX_FANOUTS_PER_HOUR,
      FANOUT_WINDOW_MS,
    );

    const title = sanitizeFanoutText(
      request.data, "title", 120, "Nouvel evenement",
    );
    const body = sanitizeFanoutText(
      request.data, "body", 300, "Un nouvel evenement est disponible.",
    );

    try {
      const stats = await sendFanoutToPlayers({
        senderUid: uid,
        title,
        body,
        contextType: "event",
        contextData: eventId,
      });
      return ok("fanout_queued", "Notifications événement programmées.", stats);
    } catch (error) {
      logger.error("❌ sendEventFanout error", error);
      return err("fanout_failed", "Échec fanout événement.", true);
    }
  }
);

export const logClientEvents = onCall(
  MOBILE_CALLABLE_OPTIONS,
  async (request): Promise<ActionResponse<{count: number}>> => {
    const uid = await requireAuth(request);
    await enforceCallRateLimit("log_call_limits", `logClientEvents_${uid}`, 20, 60_000);

    const entries = Array.isArray(request.data?.entries) ?
      request.data.entries :
      [];

    if (!entries.length) {
      return ok("noop", "Aucun log reçu.");
    }

    const sanitized = entries
      .slice(0, 50)
      .map((raw: any) => {
        const rawLevel = typeof raw?.level === "string" ?
          raw.level.trim().toLowerCase() : "";
        const level = rawLevel === "error" ?
          "error" :
          rawLevel === "warning" ?
            "warning" :
            "info";
        const parsedDate = raw?.createdAt ? new Date(raw.createdAt) : new Date();
        const createdAt = Number.isNaN(parsedDate.getTime()) ?
          new Date() :
          parsedDate;
        return {
          level,
          source:
            typeof raw?.source === "string" ?
              raw.source.slice(0, 120) :
              "client",
          message:
            typeof raw?.message === "string" ?
              raw.message.slice(0, 2000) :
              "",
          metadata:
            typeof raw?.metadata === "object" && raw?.metadata ?
              raw.metadata :
              {},
          createdAt,
        };
      })
      .filter((e: any) => e.message);

    if (!sanitized.length) {
      return ok("noop", "Aucun log exploitable.");
    }

    const persisted = sanitized.filter(shouldPersistClientLog);
    if (!persisted.length) {
      return ok("noop", "Tous les logs ont été échantillonnés.");
    }

    const batch = db.batch();
    for (const entry of persisted) {
      const ref = db.collection("client_logs").doc();
      batch.set(ref, {
        ...entry,
        userId: uid,
        receivedAt: fieldValue.serverTimestamp(),
        context: request.data?.context || {},
        expireAt: logExpiryDate(
          entry.level === "error" || entry.level === "warning" ?
            CLIENT_LOG_RETENTION_DAYS :
            TELEMETRY_LOG_RETENTION_DAYS,
        ),
      });
    }

    try {
      await batch.commit();
      return ok("logged", `${persisted.length} log(s) enregistré(s).`, {
        count: persisted.length,
      });
    } catch (error) {
      logger.error("❌ logClientEvents error", error);
      return err("log_failed", "Impossible d’enregistrer les logs.", true);
    }
  }
);

/**
 * Centralisation des erreurs/actions vidéo
 */
export const videoActionLog = onCall(
  MOBILE_CALLABLE_OPTIONS,
  async (request): Promise<ActionResponse<{logged: boolean}>> => {
    const uid = await requireAuth(request);
    await enforceCallRateLimit("log_call_limits", `videoActionLog_${uid}`, 30, 60_000);

    const action = getString(request.data, "action");
    if (!action) {
      throw new HttpsError("invalid-argument", "action manquant.");
    }

    const payload = {
      action,
      videoId: getString(request.data, "videoId") || null,
      status: getString(request.data, "status") || "failure",
      code: getString(request.data, "code") || null,
      message: getString(request.data, "message").slice(0, 500),
      extra: safeJson(request.data?.extra),
      platform: getString(request.data, "platform") || "client",
      userId: uid,
      createdAt: fieldValue.serverTimestamp(),
      expireAt: logExpiryDate(CLIENT_LOG_RETENTION_DAYS),
    };

    try {
      await db.collection("video_action_logs").add(payload);
      return ok("logged", "Log enregistré.", {logged: true});
    } catch (error) {
      logger.error("❌ videoActionLog error", error);
      return err("log_failed", "Impossible d’enregistrer le log.", true);
    }
  }
);
