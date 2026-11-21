/* eslint-disable linebreak-style */
/* eslint-disable require-jsdoc */

import {createHash} from "node:crypto";
import {HttpsError} from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";
import {auth, db, fieldValue} from "./firebase";
import {isUserNotFound} from "./admin_account_support";

export function accountDeletionRef(uid: string) {
  return db.collection("account_deletion_pending").doc(uid);
}

// Reserve the rollback before creating the Auth identity. An interrupted
// declaration remains eligible for the existing cleanup job.
export async function reserveClubPlayerUid(email: string): Promise<string> {
  const uid = db.collection("users").doc().id;
  await accountDeletionRef(uid).create({
    state: "provisioning",
    reason: "failed_provisioning",
    createdAt: fieldValue.serverTimestamp(),
    provisioningEmailHash: createHash("sha256").update(email).digest("hex"),
    provisioningExpiresAt: new Date(Date.now() + 15 * 60 * 1000),
  });
  return uid;
}

export async function processPendingAuthDeletion(
  uid: string,
): Promise<boolean> {
  const markerRef = accountDeletionRef(uid);
  const proceed = await db.runTransaction(async (tx) => {
    const marker = await tx.get(markerRef);
    const user = await tx.get(db.collection("users").doc(uid));
    if (!marker.exists || marker.get("state") === "completed") return null;
    if (marker.get("state") === "provisioning" &&
      marker.get("provisioningExpiresAt").toMillis() > Date.now()) return null;
    if (user.exists) {
      // A restored legacy profile cancels this old request. New provisioning
      // reads the marker in its own transaction and cannot race past it.
      tx.delete(markerRef);
      return null;
    }
    if (marker.get("state") === "provisioning") {
      tx.update(markerRef, {
        state: "pending",
        lastErrorAt: fieldValue.serverTimestamp(),
        provisioningExpiresAt: fieldValue.delete(),
      });
    }
    return marker;
  });
  if (!proceed) return false;
  try {
    const expected = proceed.get("provisioningEmailHash");
    if (expected) {
      const identity = await auth.getUser(uid);
      const actual = createHash("sha256").update(
        (identity.email ?? "").trim().toLowerCase(),
      ).digest("hex");
      const created = Date.parse(identity.metadata.creationTime);
      if (actual !== expected || !Number.isFinite(created) ||
          created + 1000 < proceed.get("createdAt").toMillis()) {
        // A rejected Auth creation can have collided with an older UID.
        // Release the reservation without fencing or deleting that account.
        await markerRef.delete();
        return false;
      }
    }
    await auth.deleteUser(uid);
  } catch (error) {
    if (!isUserNotFound(error)) {
      await markerRef.set({
        lastErrorAt: fieldValue.serverTimestamp(),
        attemptCount: fieldValue.increment(1),
      }, {merge: true});
      logger.error("account Auth deletion pending", {uid, error});
      return false;
    }
  }
  // Keep the UID fence after completion: a provisioning request that read
  // Auth before deletion must not recreate a profile from that stale user.
  // Removing lastErrorAt excludes completed fences from the retry query.
  await markerRef.set({
    state: "completed",
    completedAt: fieldValue.serverTimestamp(),
    provisioningEmailHash: fieldValue.delete(),
    provisioningExpiresAt: fieldValue.delete(),
    lastErrorAt: fieldValue.delete(),
  }, {merge: true});
  return true;
}

export async function deleteAccountAuthOrQueue(
  uid: string,
  reason = "account_erasure",
): Promise<boolean> {
  const markerRef = accountDeletionRef(uid);
  const completed = await db.runTransaction(async (tx) => {
    const user = await tx.get(db.collection("users").doc(uid));
    const marker = await tx.get(markerRef);
    if (user.exists) {
      throw new HttpsError("failed-precondition",
        "Le profil a change. Rechargez-le avant de supprimer le compte.");
    }
    if (marker.get("state") === "completed") return true;
    tx.set(markerRef, {
      state: "pending",
      reason,
      provisioningExpiresAt: fieldValue.delete(),
      createdAt: marker.get("createdAt") ?? fieldValue.serverTimestamp(),
      lastErrorAt: fieldValue.serverTimestamp(),
    }, {merge: true});
    return false;
  });
  return completed || await processPendingAuthDeletion(uid);
}
