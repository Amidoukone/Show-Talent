/* eslint-disable linebreak-style */
/* eslint-disable max-len */
/* eslint-disable require-jsdoc */

import {accountUnavailable} from "./account_access";
import {HttpsError} from "firebase-functions/v2/https";
import {FieldPath, Timestamp} from "firebase-admin/firestore";
import {onSchedule} from "firebase-functions/v2/scheduler";
import * as logger from "firebase-functions/logger";

import {db, fieldValue, messaging} from "./firebase";
import {LOW_CPU_REGION_OPTIONS} from "./function_runtime";
import {normalizeNotificationText} from "./notification_text";
import {
  APNS_ALERT_OPTIONS,
  classifyPushFailure,
  pruneUnregisteredToken,
  pushTokenRef,
  MAX_MULTICAST_TOKENS,
  registeredDevices,
  tokenKey,
} from "./push_delivery";

type CampaignParams = {
  senderUid: string;
  title: string;
  body: string;
  contextType: "offre" | "event";
  contextData: string;
};

// A campaign belongs to one specific publication, even if its ID is reused.
async function activeSource(tx: FirebaseFirestore.Transaction, data: FirebaseFirestore.DocumentData) {
  const {senderUid, contextType, contextData} = data;
  if (!["offre", "event"].includes(contextType) ||
    ![senderUid, contextData].every((id) => typeof id === "string" && id && !id.includes("/"))) return null;
  const offer = contextType === "offre";
  const [publisher, doc] = await tx.getAll(db.collection("users").doc(senderUid),
    db.collection(offer ? "offres" : "events").doc(contextData));
  if (accountUnavailable(publisher.data()) || publisher.get("estActif") === false ||
    !doc.exists || doc.get(offer ? "recruteur.uid" : "organisateur.uid") !== senderUid ||
    doc.get("archivedAt") != null || doc.get("statut") !== (offer ? "ouverte" : "ouvert")) return null;
  const end = doc.get("dateFin") ?? doc.get("endDate") ?? doc.get("expirationDate") ?? doc.get("expiresAt");
  const deadline = end instanceof Timestamp ? end.toMillis() :
    typeof end === "number" ? end : Date.parse(end);
  if (end != null && !(deadline > Date.now())) return null;
  return doc.createTime!;
}

export async function enqueueFanoutCampaign(params: CampaignParams): Promise<void> {
  const campaignId = `${params.contextType}_${params.contextData}`;
  const ref = db.collection("push_campaigns").doc(campaignId);
  await db.runTransaction(async (transaction) => {
    const existing = await transaction.get(ref);
    const sourceCreatedAt = await activeSource(transaction, params);
    if (!sourceCreatedAt) throw new HttpsError("failed-precondition", "Publication indisponible.");
    if (existing.exists && existing.get("sourceCreatedAt")?.isEqual(sourceCreatedAt)) return;
    // Old campaigns lack a generation. Do not resend an existing publication.
    if (existing.exists && !existing.get("sourceCreatedAt") &&
        existing.createTime!.toMillis() >= sourceCreatedAt.toMillis()) return;
    transaction.set(ref, {
      sourceCreatedAt,
      ...params,
      title: normalizeNotificationText(params.title, 120),
      body: normalizeNotificationText(params.body, 300),
      status: "queued",
      targeted: 0,
      sent: 0,
      failed: 0,
      createdAt: fieldValue.serverTimestamp(),
      updatedAt: fieldValue.serverTimestamp(),
    });
  });
}

const MAX_CAMPAIGN_RETRIES = 5;
const PLAYERS_PER_PAGE = 400;
type PendingDevice = {uid: string; key: string};
const transientErrors = new Set([
  "messaging/internal-error", "messaging/server-unavailable",
  "messaging/quota-exceeded", "messaging/message-rate-exceeded",
  "messaging/device-message-rate-exceeded", "app/network-error",
]);

async function claimCampaign(ref: FirebaseFirestore.DocumentReference): Promise<boolean> {
  return db.runTransaction(async (transaction) => {
    const snapshot = await transaction.get(ref);
    const data = snapshot.data();
    if (!data || !["queued", "processing"].includes(data.status)) {
      return false;
    }
    const leaseUntil = data.leaseUntil instanceof Timestamp ?
      data.leaseUntil.toMillis() : 0;
    if (data.status === "processing" && leaseUntil > Date.now()) return false;
    transaction.update(ref, {
      status: "processing",
      leaseUntil: Timestamp.fromMillis(Date.now() + 5 * 60_000),
      updatedAt: fieldValue.serverTimestamp(),
    });
    return true;
  });
}

async function processCampaign(ref: FirebaseFirestore.DocumentReference): Promise<void> {
  if (!await claimCampaign(ref)) return;
  const snapshot = await ref.get();
  if (snapshot.get("status") !== "processing") return;
  const version = {lastUpdateTime: snapshot.updateTime!};
  let currentRetryCount = 0;
  try {
    const data = snapshot.data()!;
    currentRetryCount = Number(data.retryCount ?? 0);
    const pending: PendingDevice[] = Array.isArray(data.pendingDevices) ? data.pendingDevices : [];
    const publicProfiles = db.collection("public_profiles");
    let players: FirebaseFirestore.DocumentSnapshot[];
    let pageEnd = data.cursor ?? null;
    let lastPage = data.lastPage === true;
    if (pending.length) {
      const uids = [...new Set(pending.map((target) => target.uid))];
      players = await db.getAll(...uids.map((uid) => publicProfiles.doc(uid)));
    } else {
      let query = publicProfiles.where("isSearchable", "==", true)
        .where("isMinorProfile", "==", false).orderBy(FieldPath.documentId()).limit(PLAYERS_PER_PAGE);
      if (pageEnd) query = query.startAfter(pageEnd);
      const page = await query.get();
      players = page.docs;
      pageEnd = page.docs[page.size - 1]?.id ?? pageEnd;
      lastPage = page.size < PLAYERS_PER_PAGE;
    }
    // Managed profiles are searchable but have no Auth user or device.
    // Filter before the batch read, including when retrying a previous page.
    const eligible = players.filter((player) => player.id !== data.senderUid &&
      player.get("isManagedProfile") !== true &&
      player.get("isSearchable") === true && player.get("isMinorProfile") === false);
    const tokenSnapshots = eligible.length ? await db.getAll(...eligible.map((player) => pushTokenRef(player.id))) : [];
    const requested = new Set(pending.map((target) => target.uid + "/" + target.key));
    const targets: {uid: string; token: string}[] = [];
    let processedPlayers = 0;
    let withoutDevices = 0;
    for (const [i, player] of eligible.entries()) {
      const devices = registeredDevices(tokenSnapshots[i].data())
        .filter((device) => !pending.length || requested.has(player.id + "/" + tokenKey(device.token)));
      if (targets.length + devices.length > MAX_MULTICAST_TOKENS) {
        // Stop before this entire account. The next run starts at its first device.
        pageEnd = eligible[i - 1].id;
        lastPage = false;
        break;
      }
      processedPlayers++;
      if (!devices.length) withoutDevices++;
      targets.push(...devices.map((device) => ({uid: player.id, token: device.token})));
    }
    const retry: PendingDevice[] = [];
    const attempt = Number(data.deviceAttempt ?? 0);
    let sent = 0;
    let failed = pending.length ? pending.length - targets.length : 0;
    // Recheck immediately before each send, including a retry of a partial page.
    const enabled = await db.runTransaction(async (tx) => {
      const current = await tx.get(ref);
      if (!current.updateTime?.isEqual(snapshot.updateTime!)) return false;
      const stamp = await activeSource(tx, data);
      if (stamp && data.sourceCreatedAt instanceof Timestamp && stamp.isEqual(data.sourceCreatedAt)) return true;
      tx.set(ref, {status: "cancelled", updatedAt: fieldValue.serverTimestamp()});
      return false;
    });
    if (!enabled) return;
    if (targets.length > 0) {
      const response = await messaging.sendEachForMulticast({
        tokens: targets.map((target) => target.token),
        notification: {title: String(data.title ?? ""), body: String(data.body ?? "")},
        data: {
          type: String(data.contextType ?? ""),
          id: String(data.contextData ?? ""),
          senderId: String(data.senderUid ?? ""),
        },
        android: {priority: "high", notification: {channelId: "high_importance_channel", sound: "default"}},
        apns: APNS_ALERT_OPTIONS,
      });
      sent = response.successCount;
      failed += response.failureCount;
      // A fanout is the one place where a broken APNs setup is visible in
      // bulk: every iOS recipient fails the same way, in the same batch. It
      // is reported once rather than per device, and separately from dead
      // tokens, because the two are repaired in different places and only
      // one of them resolves itself.
      let apnsCredentialFailures = 0;
      await Promise.all(response.responses.map(async (result, index) => {
        if (result.success) return;
        const target = targets[index];
        if (attempt + 1 < MAX_CAMPAIGN_RETRIES && transientErrors.has(result.error?.code ?? "")) {
          retry.push({uid: target.uid, key: tokenKey(target.token)});
          failed--;
          return;
        }
        const kind = classifyPushFailure(result.error);
        if (kind === "apns_credential") {
          apnsCredentialFailures++;
          return;
        }
        if (kind !== "token_unregistered") return;
        if (target) {
          await pruneUnregisteredToken({
            uid: target.uid,
            token: target.token,
            reason: `fanout_${String(data.contextType ?? "unknown")}`,
          });
        }
      }));

      if (apnsCredentialFailures > 0) {
        logger.error(
          "APNs credential missing or rejected during fanout: every iOS " +
          "recipient was dropped. Upload an APNs authentication key in " +
          "Firebase Console > Project settings > Cloud Messaging.",
          {
            campaignId: ref.id,
            contextType: String(data.contextType ?? ""),
            droppedRecipients: apnsCredentialFailures,
          },
        );
      }
    }

    const completed = lastPage && !retry.length;
    const accepted = Number(data.sent ?? 0) + sent;
    const rejected = Number(data.failed ?? 0) + failed;
    const outcome = rejected ? (accepted ? "partial" : "rejected") :
      accepted ? "accepted" : "no_targets";
    await ref.update({
      eligible: fieldValue.increment(pending.length ? 0 : processedPlayers),
      withoutDevices: fieldValue.increment(pending.length ? 0 : withoutDevices),
      status: completed ? "completed" : "queued",
      cursor: pageEnd,
      pendingDevices: retry.length ? retry : fieldValue.delete(),
      lastPage: retry.length ? lastPage : fieldValue.delete(),
      deviceAttempt: retry.length ? attempt + 1 : fieldValue.delete(),
      retryCount: 0,
      targeted: fieldValue.increment(pending.length ? 0 : targets.length),
      sent: fieldValue.increment(sent),
      failed: fieldValue.increment(failed),
      leaseUntil: fieldValue.delete(),
      updatedAt: fieldValue.serverTimestamp(),
      ...(completed ? {completedAt: fieldValue.serverTimestamp(),
        outcome} : {}),
    }, version);
  } catch (error) {
    // An erasure or another generation supersedes this worker.
    if (!(await ref.get()).updateTime?.isEqual(snapshot.updateTime!)) return;
    const nextRetry = currentRetryCount + 1;
    const exhausted = nextRetry >= MAX_CAMPAIGN_RETRIES;
    logger.error("push campaign page failed", {
      campaignId: ref.id,
      retryCount: nextRetry,
      exhausted,
      error,
    });
    await ref.update({
      status: exhausted ? "failed" : "queued",
      retryCount: fieldValue.increment(1),
      leaseUntil: fieldValue.delete(),
      lastErrorAt: fieldValue.serverTimestamp(),
      ...(exhausted ? {failedAt: fieldValue.serverTimestamp()} : {}),
    }, version);
  }
}

export const drainPushCampaigns = onSchedule(
  {
    ...LOW_CPU_REGION_OPTIONS,
    schedule: "every 1 minutes",
    timeZone: "UTC",
    memory: "256MiB",
    maxInstances: 1,
    timeoutSeconds: 300,
  },
  async () => {
    const [queued, processing] = await Promise.all([
      db.collection("push_campaigns").where("status", "==", "queued").limit(5).get(),
      db.collection("push_campaigns").where("status", "==", "processing").limit(5).get(),
    ]);
    const unique = new Map([...queued.docs, ...processing.docs].map((doc) => [doc.id, doc]));
    for (const campaign of unique.values()) await processCampaign(campaign.ref);
  },
);
