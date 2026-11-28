/* eslint-disable linebreak-style */
/* eslint-disable max-len */
/* eslint-disable require-jsdoc */

import {HttpsError, onCall} from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";

import {db, fieldValue, messaging, storage} from "./firebase";
import {
  LOW_CPU_CALLABLE_OPTIONS,
  assertAdminCaller,
  getString,
} from "./admin_account_support";
import {normalizeNotificationText} from "./notification_text";
import {publicVideoAudience, videoSubjectUid} from "./profile_access_sync";
import {
  APNS_ALERT_OPTIONS,
  getUserPushToken,
  reportPushSendFailure,
} from "./push_delivery";

const OFFER_STATUSES = new Set(["brouillon", "ouverte", "fermee", "archivee"]);
const EVENT_STATUSES = new Set(["brouillon", "ouvert", "ferme", "archive"]);
const VIDEO_MODERATION_STATUSES = new Set([
  "approved",
  "pending",
  "under_review",
  "hidden",
  "removed",
  "rejected",
]);
const MAX_PUBLIC_PLAYER_VIDEOS = parsePositiveIntEnv(
  process.env.MAX_PUBLIC_PLAYER_VIDEOS,
  10,
);

type AdminContentCallableRequest = {
  auth?: {uid?: string; token?: Record<string, unknown> | null} | null;
  rawRequest?: {
    headers?: Record<string, string | string[] | undefined>;
  } | null;
  data: unknown;
};

function parsePositiveIntEnv(value: string | undefined, fallback: number): number {
  const parsed = Number.parseInt(value ?? "", 10);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : fallback;
}

type DeleteContentConfig = {
  collectionName: "offres" | "events";
  contentLabel: "offre" | "event";
  contentIdKey: "offerId" | "eventId";
  ownerPath: "recruteur.uid" | "organisateur.uid";
  ownerPublishedField: "offrePubliees" | "eventPublies";
  deletedCode: "offer_deleted" | "event_deleted";
  deletedMessage: string;
  alreadyDeletedCode: "offer_already_deleted" | "event_already_deleted";
  alreadyDeletedMessage: string;
  collectStoragePaths: (contentId: string, data: Record<string, unknown>) => string[];
};

function normalizeOfferStatus(rawStatus: string): string {
  const value = rawStatus.trim().toLowerCase();
  switch (value) {
  case "ouverte":
    return "ouverte";
  case "fermee":
  case "fermée":
    return "fermee";
  case "archivee":
  case "archivée":
    return "archivee";
  case "brouillon":
    return "brouillon";
  default:
    return value;
  }
}

function normalizeEventStatus(rawStatus: string): string {
  const value = rawStatus.trim().toLowerCase();
  switch (value) {
  case "ouvert":
    return "ouvert";
  case "ferme":
  case "fermé":
    return "ferme";
  case "archive":
  case "archivé":
    return "archive";
  case "brouillon":
    return "brouillon";
  default:
    return value;
  }
}

function normalizeVideoModerationStatus(rawStatus: string): string {
  const value = rawStatus.trim().toLowerCase();
  switch (value) {
  case "ready":
  case "published":
  case "publiee":
  case "publiée":
  case "approved":
  case "approve":
  case "validee":
  case "validée":
    return "approved";
  case "pending":
  case "under_review":
  case "review":
  case "a_revoir":
  case "en_attente":
    return "pending";
  case "hidden":
  case "masquee":
  case "masquée":
    return "hidden";
  case "removed":
  case "supprimee":
  case "supprimée":
    return "removed";
  case "rejected":
  case "reject":
  case "refusee":
  case "refusée":
    return "rejected";
  default:
    return value;
  }
}

function getContentId(
  data: unknown,
  preferredKey: string,
): string {
  return getString(data, preferredKey) || getString(data, "id");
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

function getNestedString(data: unknown, path: string): string {
  const segments = path.split(".");
  let current: unknown = data;

  for (const segment of segments) {
    const record = asRecord(current);
    if (!record || !(segment in record)) {
      return "";
    }
    current = record[segment];
  }

  return typeof current === "string" ? current.trim() : "";
}

function extractStoragePathFromUrl(url: string): string | null {
  const trimmed = url.trim();
  if (!trimmed) return null;

  if (trimmed.startsWith("gs://")) {
    const withoutPrefix = trimmed.slice(5);
    const slashIndex = withoutPrefix.indexOf("/");
    if (slashIndex > 0 && slashIndex < withoutPrefix.length - 1) {
      return withoutPrefix.slice(slashIndex + 1);
    }
    return null;
  }

  try {
    const parsed = new URL(trimmed);
    const marker = "/o/";
    const markerIndex = parsed.pathname.indexOf(marker);
    if (markerIndex >= 0) {
      return decodeURIComponent(parsed.pathname.slice(markerIndex + marker.length));
    }
  } catch (_) {
    return null;
  }

  return null;
}

function extractOwnedBucketStoragePath(rawUrl: string): string | null {
  const trimmed = rawUrl.trim();
  if (!trimmed) return null;
  const expectedBucket = storage.bucket().name;

  if (trimmed.startsWith("gs://")) {
    const withoutPrefix = trimmed.slice(5);
    const slashIndex = withoutPrefix.indexOf("/");
    if (slashIndex <= 0 || slashIndex >= withoutPrefix.length - 1) return null;
    const bucket = withoutPrefix.slice(0, slashIndex);
    if (expectedBucket && bucket !== expectedBucket) return null;
    return withoutPrefix.slice(slashIndex + 1);
  }

  try {
    const parsed = new URL(trimmed);
    if (
      parsed.protocol !== "https:" ||
      parsed.hostname !== "firebasestorage.googleapis.com"
    ) {
      return null;
    }
    const match = /^\/v0\/b\/([^/]+)\/o\/(.+)$/.exec(parsed.pathname);
    if (!match) return null;
    if (expectedBucket && match[1] !== expectedBucket) return null;
    return decodeURIComponent(match[2]);
  } catch (_) {
    return null;
  }
}

function addScopedStoragePath(
  value: unknown,
  out: Set<string>,
  allowedPrefixes: readonly string[],
  exactAllowedPaths: readonly string[] = [],
): void {
  if (typeof value !== "string") return;
  const trimmed = value.trim();
  if (!trimmed) return;

  const candidate = trimmed.includes("://") ?
    extractOwnedBucketStoragePath(trimmed) :
    trimmed.replace(/^\/+/, "");
  if (!candidate || candidate.includes("..")) return;

  const matchesExact = exactAllowedPaths.includes(candidate);
  const matchesPrefix = allowedPrefixes.some((prefix) =>
    candidate.startsWith(prefix),
  );
  if (matchesExact || matchesPrefix) {
    out.add(candidate);
  }
}

function collectOfferStoragePaths(
  offerId: string,
  data: Record<string, unknown>,
): string[] {
  if (!offerId || offerId.includes("/") || offerId.includes("..")) return [];
  const paths = new Set<string>();
  const prefixes = [`offres/${offerId}/`, `offerAttachments/${offerId}/`];
  addScopedStoragePath(data["pieceJointeUrl"], paths, prefixes);
  addScopedStoragePath(data["pieceJointePath"], paths, prefixes);
  return [...paths];
}

function collectEventStoragePaths(
  eventId: string,
  data: Record<string, unknown>,
): string[] {
  if (!eventId || eventId.includes("/") || eventId.includes("..")) return [];
  const paths = new Set<string>();
  const exactFlyer = `eventFlyers/${eventId}`;
  // Never parse `streamingUrl` as a Storage path, and never delete outside
  // this event's own `eventFlyers/{eventId}` object.
  addScopedStoragePath(data["flyerUrl"], paths, [`${exactFlyer}/`], [exactFlyer]);
  addScopedStoragePath(data["flyerPath"], paths, [`${exactFlyer}/`], [exactFlyer]);
  return [...paths];
}

function addVideoStoragePath(
  value: unknown,
  out: Set<string>,
  videoId: string,
): void {
  if (typeof value !== "string") return;
  const trimmed = value.trim();
  if (!trimmed) return;

  const path = trimmed.includes("://") ?
    extractStoragePathFromUrl(trimmed) :
    trimmed.replace(/^\/+/, "");

  if (!path || path.includes("..") || !path.includes(videoId)) {
    return;
  }

  if (
    path.startsWith("videos/") ||
    path.startsWith("thumbnails/") ||
    path.startsWith("mp4/")
  ) {
    out.add(path);
  }
}

function addVideoSourceStoragePath(
  value: unknown,
  out: Set<string>,
  videoId: string,
): void {
  const source = asRecord(value);
  if (!source) return;
  addVideoStoragePath(source["path"], out, videoId);
  addVideoStoragePath(source["url"], out, videoId);
  addVideoStoragePath(source["videoUrl"], out, videoId);
}

function collectVideoStoragePaths(
  videoId: string,
  data: Record<string, unknown>,
): string[] {
  const paths = new Set<string>([
    `videos/${videoId}.mp4`,
    `thumbnails/thumbnail_${videoId}.jpg`,
    `thumbnails/thumbnail_${videoId}.jpeg`,
    `thumbnails/thumbnail_${videoId}.png`,
  ]);

  addVideoStoragePath(data["storagePath"], paths, videoId);
  addVideoStoragePath(data["thumbnailPath"], paths, videoId);
  addVideoStoragePath(data["videoUrl"], paths, videoId);
  addVideoStoragePath(data["thumbnail"], paths, videoId);
  addVideoStoragePath(data["thumbnailUrl"], paths, videoId);

  if (Array.isArray(data["sources"])) {
    for (const source of data["sources"]) {
      addVideoSourceStoragePath(source, paths, videoId);
    }
  }

  const playback = asRecord(data["playback"]);
  if (playback) {
    addVideoSourceStoragePath(playback["sourceAsset"], paths, videoId);
    addVideoSourceStoragePath(playback["fallback"], paths, videoId);

    if (Array.isArray(playback["sources"])) {
      for (const source of playback["sources"]) {
        addVideoSourceStoragePath(source, paths, videoId);
      }
    }
  }

  return [...paths];
}

async function deleteStoragePaths(
  paths: readonly string[],
  context: {
    collectionName: string;
    contentId: string;
  },
): Promise<string[]> {
  const deletedPaths: string[] = [];

  for (const path of paths) {
    try {
      await storage.bucket().file(path).delete();
      deletedPaths.push(path);
    } catch (error) {
      logger.warn("admin content asset deletion skipped", {
        collectionName: context.collectionName,
        contentId: context.contentId,
        path,
        error,
      });
    }
  }

  return deletedPaths;
}

function filterPublishedContentEntries(
  entries: unknown,
  contentId: string,
): {
  filtered: unknown[] | null;
  changed: boolean;
} {
  if (!Array.isArray(entries)) {
    return {filtered: null, changed: false};
  }

  const filtered = entries.filter((entry) => {
    const record = asRecord(entry);
    if (!record) return true;
    return getString(record, "id") !== contentId;
  });

  return {
    filtered,
    changed: filtered.length !== entries.length,
  };
}

async function cleanupOwnerPublishedContent(params: {
  ownerUid: string;
  userPublishedField: "offrePubliees" | "eventPublies";
  contentId: string;
  adminUid: string;
}): Promise<boolean> {
  if (!params.ownerUid) {
    return false;
  }

  try {
    const userRef = db.collection("users").doc(params.ownerUid);
    const userSnap = await userRef.get();
    if (!userSnap.exists) {
      return false;
    }

    const data = userSnap.data() ?? {};
    const currentEntries = data[params.userPublishedField];
    const filtered = filterPublishedContentEntries(
      currentEntries,
      params.contentId,
    );

    if (!filtered.changed || filtered.filtered === null) {
      return false;
    }

    await userRef.set({
      [params.userPublishedField]: filtered.filtered,
      updatedByAdmin: params.adminUid,
      updatedAt: fieldValue.serverTimestamp(),
      lastUpdated: fieldValue.serverTimestamp(),
    }, {merge: true});

    return true;
  } catch (error) {
    logger.warn("admin content owner cleanup skipped", {
      ownerUid: params.ownerUid,
      userPublishedField: params.userPublishedField,
      contentId: params.contentId,
      adminUid: params.adminUid,
      error,
    });
    return false;
  }
}

async function deleteContentWithAdminRights(
  config: DeleteContentConfig,
  request: AdminContentCallableRequest,
) {
  const adminUid = await assertAdminCaller(request);
  const contentId = getContentId(request.data, config.contentIdKey);
  if (!contentId) {
    throw new HttpsError("invalid-argument", `${config.contentIdKey} est requis.`);
  }

  try {
    const contentRef = db.collection(config.collectionName).doc(contentId);
    const contentSnap = await contentRef.get();

    if (!contentSnap.exists) {
      return {
        success: true,
        code: config.alreadyDeletedCode,
        message: config.alreadyDeletedMessage,
        data: {
          [config.contentIdKey]: contentId,
          deletedBy: adminUid,
          alreadyDeleted: true,
          deletedAssetPaths: [],
        },
      };
    }

    const contentData = contentSnap.data() ?? {};
    const ownerUid = getNestedString(contentData, config.ownerPath);
    const assetPaths = config.collectStoragePaths(contentId, contentData);
    const deletedAssetPaths = await deleteStoragePaths(assetPaths, {
      collectionName: config.collectionName,
      contentId,
    });
    const ownerCleanupApplied = await cleanupOwnerPublishedContent({
      ownerUid,
      userPublishedField: config.ownerPublishedField,
      contentId,
      adminUid,
    });

    await contentRef.delete();

    logger.info("admin content deleted", {
      collectionName: config.collectionName,
      contentId,
      deletedBy: adminUid,
      ownerUid: ownerUid || null,
      deletedAssetCount: deletedAssetPaths.length,
      ownerCleanupApplied,
    });

    return {
      success: true,
      code: config.deletedCode,
      message: config.deletedMessage,
      data: {
        [config.contentIdKey]: contentId,
        deletedBy: adminUid,
        ownerUid: ownerUid || null,
        deletedAssetPaths,
        ownerCleanupApplied,
      },
    };
  } catch (error) {
    if (error instanceof HttpsError) {
      throw error;
    }

    logger.error("admin content deletion failed", {
      collectionName: config.collectionName,
      contentId,
      deletedBy: adminUid,
      error,
    });
    throw new HttpsError(
      "internal",
      `Suppression ${config.contentLabel} impossible pour le moment.`,
    );
  }
}

const OFFER_DELETE_CONFIG: DeleteContentConfig = {
  collectionName: "offres",
  contentLabel: "offre",
  contentIdKey: "offerId",
  ownerPath: "recruteur.uid",
  ownerPublishedField: "offrePubliees",
  deletedCode: "offer_deleted",
  deletedMessage: "Offre supprimée.",
  alreadyDeletedCode: "offer_already_deleted",
  alreadyDeletedMessage: "Offre déjà supprimée.",
  collectStoragePaths: collectOfferStoragePaths,
};

const EVENT_DELETE_CONFIG: DeleteContentConfig = {
  collectionName: "events",
  contentLabel: "event",
  contentIdKey: "eventId",
  ownerPath: "organisateur.uid",
  ownerPublishedField: "eventPublies",
  deletedCode: "event_deleted",
  deletedMessage: "Événement supprimé.",
  alreadyDeletedCode: "event_already_deleted",
  alreadyDeletedMessage: "Événement déjà supprimé.",
  collectStoragePaths: collectEventStoragePaths,
};


function resolveVideoTitle(data: Record<string, unknown>): string {
  return getString(data, "caption") ||
    getString(data, "captionText") ||
    getString(data, "description") ||
    getString(data, "songName") ||
    "Video";
}

function isPublicPlayerVideoData(
  data: Record<string, unknown>,
  excludeVideoId?: string,
): boolean {
  if (excludeVideoId && getString(data, "id") === excludeVideoId) {
    return false;
  }

  if (getString(data, "status") !== "ready") {
    return false;
  }

  const moderationStatus = getString(data, "moderationStatus");
  return moderationStatus === "" ||
    moderationStatus === "approved" ||
    getString(data, "visibility") === "public" ||
    data["isPublic"] === true;
}

// Takes a transaction so the count-then-write in adminSetVideoStatus can't
// race: two admins approving two different pending videos for the same
// player at nearly the same time used to both read the same pre-write
// count outside any transaction and could both pass the
// MAX_PUBLIC_PLAYER_VIDEOS check, exceeding the configured cap.
async function countPublicPlayerVideos(
  transaction: FirebaseFirestore.Transaction,
  ownerUid: string,
  excludeVideoId: string,
): Promise<number> {
  if (!ownerUid) {
    return 0;
  }

  const [authored, featured] = await Promise.all([transaction.get(
    db.collection("videos")
      .where("uid", "==", ownerUid)
      .where("status", "==", "ready"),
  ), transaction.get(db.collection("videos")
    .where("playerUid", "==", ownerUid)
    .where("status", "==", "ready"))]);
  const docs = [...new Map([...authored.docs, ...featured.docs]
    .map((doc) => [doc.id, doc])).values()];

  let count = 0;
  for (const doc of docs) {
    const data = {id: doc.id, ...(doc.data() ?? {})};
    if (isPublicPlayerVideoData(data, excludeVideoId)) {
      count += 1;
    }
  }
  return count;
}

/** Why the author of a moderated video was, or was not, notified. */
type VideoOwnerNotifyOutcome =
  | "sent"
  | "no_owner"
  | "owner_missing"
  | "token_missing"
  | "token_unregistered"
  | "apns_credential"
  | "send_failed";

/**
 * Tells the author their video was approved or refused, and says why not.
 *
 * Every branch now reports itself. This used to return a bare `false` for
 * "the author has no registered device" without writing anything down, which
 * is the single most common outcome and the one behind the complaint that an
 * approved video never notifies its author: on iOS no device had ever managed
 * to register a token, so every approval took this path in silence. "Nothing
 * in the logs" read as "nothing went wrong".
 *
 * The outcome is returned, not just logged, so `adminSetVideoStatus` can hand
 * it back to the admin portal: the person who clicked "approve" is the only
 * one in a position to warn the player by other means.
 *
 * @param {object} params Owner, video, decision and the text to display.
 * @return {Promise<VideoOwnerNotifyOutcome>} What actually happened.
 */
async function notifyVideoOwner(params: {
  ownerUid: string;
  videoId: string;
  decision: "approved" | "rejected";
  title: string;
  body: string;
}): Promise<VideoOwnerNotifyOutcome> {
  if (!params.ownerUid) {
    logger.warn("video moderation notification has no owner", {
      videoId: params.videoId,
      decision: params.decision,
    });
    return "no_owner";
  }

  const logContext = {
    videoId: params.videoId,
    ownerUid: params.ownerUid,
    decision: params.decision,
  };

  let token = "";
  try {
    const userSnap = await db.collection("users").doc(params.ownerUid).get();
    if (!userSnap.exists) {
      logger.warn("video moderation notification skipped: owner gone", logContext);
      return "owner_missing";
    }
    if (userSnap.data()?.authDisabled === true) {
      logger.info("video moderation notification skipped: owner disabled", logContext);
      return "owner_missing";
    }

    token = await getUserPushToken(params.ownerUid);
    if (!token) {
      // `error`, not `warn`: this is a player who will never learn that the
      // video they are waiting on went live, and the admin screen said the
      // approval succeeded.
      logger.error(
        "video moderation notification undeliverable: the author has no " +
        "registered push token, so the approval was never announced",
        logContext,
      );
      return "token_missing";
    }

    await messaging.send({
      token,
      notification: {
        title: normalizeNotificationText(params.title, 120),
        body: normalizeNotificationText(params.body, 300),
      },
      data: {
        type: "video_moderation",
        videoId: params.videoId,
        decision: params.decision,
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

    logger.info("video moderation notification sent", logContext);
    return "sent";
  } catch (sendError) {
    // A dead token is not a transient failure: left in place it makes every
    // future notification to this author fail silently, forever. Clearing it
    // lets the next sign-in re-register a live one. A missing APNs credential
    // is not transient either, and is not repaired here at all -- it is
    // named so it stops being mistaken for one.
    const kind = token ?
      await reportPushSendFailure({
        error: sendError,
        uid: params.ownerUid,
        token,
        reason: "video_moderation",
      }) :
      "other";

    if (kind === "token_unregistered") return "token_unregistered";
    if (kind === "apns_credential") return "apns_credential";

    logger.error("video moderation notification failed", {
      ...logContext,
      error: sendError,
    });
    return "send_failed";
  }
}

type VideoModerationDecisionParams = {
  videoId: string;
  ownerUid: string;
  decision: string;
  reason?: string;
  adminUid: string;
  videoData: Record<string, unknown>;
  deletedAssetPaths?: string[];
};

function videoModerationDecisionData(params: VideoModerationDecisionParams) {
  const subjectUid = videoSubjectUid(params.videoData);
  return {
    videoId: params.videoId,
    ownerUid: params.ownerUid || null,
    playerUid: subjectUid || null,
    decision: params.decision,
    reason: params.reason?.trim() || null,
    title: resolveVideoTitle(params.videoData),
    reviewedBy: params.adminUid,
    reviewedAt: fieldValue.serverTimestamp(),
    updatedAt: fieldValue.serverTimestamp(),
    deletedAssetPaths: params.deletedAssetPaths ?? [],
  };
}

async function recordVideoModerationDecision(params: VideoModerationDecisionParams): Promise<void> {
  await db.collection("videoModerationDecisions").doc(params.videoId)
    .set(videoModerationDecisionData(params), {merge: true});
}

async function rejectVideoWithAdminRights(params: {
  videoId: string;
  adminUid: string;
  reason?: string;
}) {
  const videoRef = db.collection("videos").doc(params.videoId);
  const videoSnap = await videoRef.get();

  if (!videoSnap.exists) {
    return {
      success: true,
      code: "video_already_deleted",
      message: "Video deja supprimee.",
      data: {
        videoId: params.videoId,
        deletedBy: params.adminUid,
        alreadyDeleted: true,
        deletedAssetPaths: [],
      },
    };
  }

  const videoData = videoSnap.data() ?? {};
  const ownerUid = getString(videoData, "uid");
  const assetPaths = collectVideoStoragePaths(params.videoId, videoData);
  const deletedAssetPaths = await deleteStoragePaths(assetPaths, {
    collectionName: "videos",
    contentId: params.videoId,
  });

  await recordVideoModerationDecision({
    videoId: params.videoId,
    ownerUid,
    decision: "rejected",
    reason: params.reason,
    adminUid: params.adminUid,
    videoData,
    deletedAssetPaths,
  });

  await videoRef.delete();

  const subjectUid = videoSubjectUid(videoData) ?? ownerUid;
  const rejectionBody = params.reason?.trim() ||
    "Votre vidéo n'a pas été retenue après examen. Vous pouvez en publier une autre.";
  // Les deux destinataires (sujet et club declarant) sont independants l'un
  // de l'autre : rien n'exige que la notification du club attende celle du
  // joueur. Seule la premiere alimente notifyOutcome, la seconde n'a jamais
  // ete lue.
  const notifications: Promise<Awaited<ReturnType<typeof notifyVideoOwner>>>[] = [
    notifyVideoOwner({
      ownerUid: subjectUid,
      videoId: params.videoId,
      decision: "rejected",
      title: "Vidéo refusée",
      body: rejectionBody,
    }),
  ];
  if (ownerUid && ownerUid !== subjectUid) {
    notifications.push(notifyVideoOwner({
      ownerUid,
      videoId: params.videoId,
      decision: "rejected",
      title: "Vidéo refusée",
      body: params.reason?.trim() ||
        "La vidéo déposée pour votre joueur n'a pas été retenue après examen.",
    }));
  }
  const [notifyOutcome] = await Promise.all(notifications);
  const notified = notifyOutcome === "sent";

  logger.info("admin video rejected and deleted", {
    videoId: params.videoId,
    ownerUid: ownerUid || null,
    deletedBy: params.adminUid,
    deletedAssetCount: deletedAssetPaths.length,
    notified,
    notifyOutcome,
  });

  return {
    success: true,
    code: "video_rejected_deleted",
    message: "Video refusee, fichiers supprimes et decision enregistree.",
    data: {
      videoId: params.videoId,
      ownerUid: ownerUid || null,
      deletedBy: params.adminUid,
      deletedAssetPaths,
      notified,
      notifyOutcome,
    },
  };
}
export const adminSetVideoStatus = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const videoId = getContentId(request.data, "videoId");
    if (!videoId) {
      throw new HttpsError("invalid-argument", "videoId est requis.");
    }

    const rawStatus = getString(request.data, "status");
    if (!rawStatus) {
      throw new HttpsError("invalid-argument", "status est requis.");
    }

    const status = normalizeVideoModerationStatus(rawStatus);
    if (!VIDEO_MODERATION_STATUSES.has(status)) {
      throw new HttpsError(
        "invalid-argument",
        "Statut video invalide. Valeurs : approved, pending, hidden, removed, rejected.",
      );
    }

    const reason = getString(request.data, "reason").slice(0, 500);

    try {
      if (status === "rejected") {
        return await rejectVideoWithAdminRights({
          videoId,
          adminUid,
          reason,
        });
      }

      const videoRef = db.collection("videos").doc(videoId);
      const videoSnap = await videoRef.get();
      if (!videoSnap.exists) {
        throw new HttpsError("not-found", "Video introuvable.");
      }

      const videoData = videoSnap.data() ?? {};
      if (status === "approved" && videoData.optimized !== true) {
        throw new HttpsError(
          "failed-precondition",
          "La video doit etre optimisee avant approbation.",
        );
      }

      // Une video deposee par un club ne vaut pas consentement du joueur.
      //
      // C'est ecrit noir sur blanc au point 7 du document strategique, et
      // c'est le seul endroit ou la regle peut tenir : la moderation est la
      // derniere porte avant la publication. Sans ce controle, un club
      // pourrait publier la video d'un joueur qui ne l'a jamais vue, et
      // l'interesse la decouvrirait sur sa propre fiche.
      //
      // Le controle ne s'applique qu'aux depots de club : une video que le
      // joueur a deposee lui-meme porte son consentement par construction, et
      // lui demander de consentir a son propre geste serait absurde.
      if (
        status === "approved" &&
        videoData.playerConsentRequired === true &&
        videoData.playerConsentAt == null
      ) {
        throw new HttpsError(
          "failed-precondition",
          "Le joueur concerne n'a pas encore accepte la publication de " +
            "cette video.",
        );
      }

      const ownerUid = getString(videoData, "uid");

      const moderationStatus = status === "pending" ? "pending" : status;
      const isPublic = status === "approved";

      const nextStatus = await db.runTransaction(async (transaction) => {
        const fresh = await transaction.get(videoRef);
        if (!fresh.exists) {
          throw new HttpsError("not-found", "Video introuvable.");
        }
        const current = fresh.data() ?? {};
        const subjectUid = videoSubjectUid(current);
        const subject = subjectUid ? await transaction.get(
          db.collection("users").doc(subjectUid),
        ) : null;
        if (status === "approved") {
          if (current.optimized !== true ||
            (current.playerConsentRequired === true &&
              current.playerConsentAt == null)) {
            throw new HttpsError("failed-precondition",
              "La video doit etre optimisee et acceptee par le joueur.");
          }
          const profile = subject?.data();
          if (!profile || profile.authDisabled === true ||
            profile.estActif === false || profile.profilePublic === false ||
            (profile.isMinorProfile !== false &&
              (profile.minorProfileApproved !== true ||
                profile.minorMediaConsentApproved !== true ||
                profile.minorMediaPurgePending === true))) {
            throw new HttpsError("failed-precondition",
              "Le profil ne permet pas la publication de medias.");
          }
          const publicVideoCount = await countPublicPlayerVideos(
            transaction,
            subjectUid ?? "",
            videoId,
          );
          if (publicVideoCount >= MAX_PUBLIC_PLAYER_VIDEOS) {
            throw new HttpsError(
              "resource-exhausted",
              `Ce joueur a deja ${MAX_PUBLIC_PLAYER_VIDEOS} videos publiques. Approbation impossible.`,
            );
          }
        }

        const committedStatus = status === "approved" ? "ready" :
          status === "pending" ?
            (current.optimized === true ? "under_review" : "processing") :
            status;
        transaction.set(videoRef, {
          status: committedStatus,
          moderationStatus,
          visibility: isPublic ? "public" : "private",
          isPublic,
          publicFeedVisible: isPublic ?
            publicVideoAudience(subject?.data(), current) :
            false,
          updatedByAdmin: adminUid,
          updatedAt: fieldValue.serverTimestamp(),
          lastModeratedAt: fieldValue.serverTimestamp(),
          ...(status === "approved" ? {
            approvedAt: fieldValue.serverTimestamp(),
            approvedBy: adminUid,
            rejectedAt: fieldValue.delete(),
            rejectionReason: fieldValue.delete(),
            hiddenAt: fieldValue.delete(),
            removedAt: fieldValue.delete(),
          } : {}),
          ...(status === "pending" ? {
            approvedAt: fieldValue.delete(),
            approvedBy: fieldValue.delete(),
            rejectedAt: fieldValue.delete(),
            rejectionReason: fieldValue.delete(),
            submittedForReviewAt: fieldValue.serverTimestamp(),
          } : {}),
          ...(status === "hidden" ? {
            hiddenAt: fieldValue.serverTimestamp(),
          } : {}),
          ...(status === "removed" ? {
            removedAt: fieldValue.serverTimestamp(),
          } : {}),
        }, {merge: true});
        if (status === "approved") {
          transaction.set(db.collection("videoModerationDecisions").doc(videoId),
            videoModerationDecisionData({
              videoId,
              ownerUid: getString(current, "uid"),
              decision: "approved",
              adminUid,
              videoData: current,
            }), {merge: true});
        }
        return committedStatus;
      });

      // Reported back to the caller, not just logged. "Vidéo approuvée" on
      // the admin screen used to be the whole story even when the author was
      // never told -- the only outcome the player actually experiences.
      const subjectUidForNotify = videoSubjectUid(videoData) ?? ownerUid;
      let notifyOutcome: VideoOwnerNotifyOutcome | null = null;
      if (status === "approved") {
        notifyOutcome = await notifyVideoOwner({
          ownerUid: subjectUidForNotify,
          videoId,
          decision: "approved",
          title: "Vidéo approuvée",
          body: "Votre vidéo est en ligne. Les clubs et les recruteurs peuvent maintenant la voir.",
        });
        if (ownerUid && ownerUid !== subjectUidForNotify) {
          await notifyVideoOwner({
            ownerUid,
            videoId,
            decision: "approved",
            title: "Vidéo approuvée",
            body: "La vidéo déposée pour votre joueur est maintenant en ligne.",
          });
        }
      }

      logger.info("admin video status updated", {
        videoId,
        status,
        nextStatus,
        updatedBy: adminUid,
        notifyOutcome,
      });

      return {
        success: true,
        code: status === "approved" ? "video_approved" : "video_status_updated",
        message: status === "approved" ?
          "Video approuvee et rendue publique." :
          `Statut video mis a jour : ${status}.`,
        data: {
          videoId,
          status,
          firestoreStatus: nextStatus,
          updatedBy: adminUid,
          notified: notifyOutcome === null ? null : notifyOutcome === "sent",
          notifyOutcome,
        },
      };
    } catch (error) {
      if (error instanceof HttpsError) {
        throw error;
      }

      logger.error("admin video status update failed", {
        videoId,
        status,
        updatedBy: adminUid,
        error,
      });
      throw new HttpsError(
        "internal",
        "Mise a jour du statut video impossible pour le moment.",
      );
    }
  },
);

export const adminRejectVideo = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const videoId = getContentId(request.data, "videoId");
    if (!videoId) {
      throw new HttpsError("invalid-argument", "videoId est requis.");
    }

    const reason = getString(request.data, "reason").slice(0, 500);
    return rejectVideoWithAdminRights({
      videoId,
      adminUid,
      reason,
    });
  },
);
export const adminDeleteVideo = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const videoId = getContentId(request.data, "videoId");
    if (!videoId) {
      throw new HttpsError("invalid-argument", "videoId est requis.");
    }

    try {
      const videoRef = db.collection("videos").doc(videoId);
      const videoSnap = await videoRef.get();

      if (!videoSnap.exists) {
        return {
          success: true,
          code: "video_already_deleted",
          message: "Vidéo déjà supprimée.",
          data: {
            videoId,
            deletedBy: adminUid,
            alreadyDeleted: true,
            deletedAssetPaths: [],
          },
        };
      }

      const videoData = videoSnap.data() ?? {};
      const assetPaths = collectVideoStoragePaths(videoId, videoData);
      const deletedAssetPaths = await deleteStoragePaths(assetPaths, {
        collectionName: "videos",
        contentId: videoId,
      });

      await videoRef.delete();

      logger.info("admin video deleted", {
        videoId,
        deletedBy: adminUid,
        deletedAssetCount: deletedAssetPaths.length,
      });

      return {
        success: true,
        code: "video_deleted",
        message: "Vidéo supprimée.",
        data: {
          videoId,
          deletedBy: adminUid,
          deletedAssetPaths,
        },
      };
    } catch (error) {
      if (error instanceof HttpsError) {
        throw error;
      }

      logger.error("admin video deletion failed", {
        videoId,
        deletedBy: adminUid,
        error,
      });
      throw new HttpsError(
        "internal",
        "Suppression vidéo impossible pour le moment.",
      );
    }
  },
);

export const adminSetOfferStatus = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const offerId = getContentId(request.data, "offerId");
    if (!offerId) {
      throw new HttpsError("invalid-argument", "offerId est requis.");
    }

    const rawStatus = getString(request.data, "status");
    if (!rawStatus) {
      throw new HttpsError("invalid-argument", "status est requis.");
    }

    const status = normalizeOfferStatus(rawStatus);
    if (!OFFER_STATUSES.has(status)) {
      throw new HttpsError(
        "invalid-argument",
        "Statut offre invalide. Valeurs : brouillon, ouverte, fermée, archivée.",
      );
    }

    try {
      const offerRef = db.collection("offres").doc(offerId);
      const offerSnap = await offerRef.get();
      if (!offerSnap.exists) {
        throw new HttpsError("not-found", "Offre introuvable.");
      }

      await offerRef.set({
        statut: status,
        updatedByAdmin: adminUid,
        updatedAt: fieldValue.serverTimestamp(),
        lastUpdated: fieldValue.serverTimestamp(),
        ...(status === "archivee" ?
          {archivedAt: fieldValue.serverTimestamp()} :
          {archivedAt: fieldValue.delete()}),
      }, {merge: true});

      return {
        success: true,
        code: "offer_status_updated",
        message: `Statut offre mis à jour : ${status}.`,
        data: {
          offerId,
          status,
          updatedBy: adminUid,
        },
      };
    } catch (error) {
      if (error instanceof HttpsError) {
        throw error;
      }

      logger.error("admin offer status update failed", {
        offerId,
        status,
        updatedBy: adminUid,
        error,
      });
      throw new HttpsError(
        "internal",
        "Mise à jour du statut offre impossible pour le moment.",
      );
    }
  },
);

export const adminDeleteOffer = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => deleteContentWithAdminRights(
    OFFER_DELETE_CONFIG,
    request,
  ),
);

export const adminSetEventStatus = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const eventId = getContentId(request.data, "eventId");
    if (!eventId) {
      throw new HttpsError("invalid-argument", "eventId est requis.");
    }

    const rawStatus = getString(request.data, "status");
    if (!rawStatus) {
      throw new HttpsError("invalid-argument", "status est requis.");
    }

    const status = normalizeEventStatus(rawStatus);
    if (!EVENT_STATUSES.has(status)) {
      throw new HttpsError(
        "invalid-argument",
        "Statut événement invalide. Valeurs : brouillon, ouvert, fermé, archivé.",
      );
    }

    try {
      const eventRef = db.collection("events").doc(eventId);
      const eventSnap = await eventRef.get();
      if (!eventSnap.exists) {
        throw new HttpsError("not-found", "Événement introuvable.");
      }

      await eventRef.set({
        statut: status,
        updatedByAdmin: adminUid,
        updatedAt: fieldValue.serverTimestamp(),
        lastUpdated: fieldValue.serverTimestamp(),
        ...(status === "archive" ?
          {archivedAt: fieldValue.serverTimestamp()} :
          {archivedAt: fieldValue.delete()}),
      }, {merge: true});

      return {
        success: true,
        code: "event_status_updated",
        message: `Statut événement mis à jour : ${status}.`,
        data: {
          eventId,
          status,
          updatedBy: adminUid,
        },
      };
    } catch (error) {
      if (error instanceof HttpsError) {
        throw error;
      }

      logger.error("admin event status update failed", {
        eventId,
        status,
        updatedBy: adminUid,
        error,
      });
      throw new HttpsError(
        "internal",
        "Mise à jour du statut événement impossible pour le moment.",
      );
    }
  },
);

export const adminDeleteEvent = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => deleteContentWithAdminRights(
    EVENT_DELETE_CONFIG,
    request,
  ),
);
