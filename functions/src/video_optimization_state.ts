/* eslint-disable linebreak-style */
/* eslint-disable require-jsdoc */

import {isDeepStrictEqual} from "node:util";
import {Timestamp} from "firebase-admin/firestore";
import {db, fieldValue} from "./firebase";
import {videoSubjectUid} from "./profile_access_sync";

export type OptimizationContext = {
  uid: string;
  subjectUid: string;
  createdAt: unknown;
  runId?: string;
};

export function readOptimizationContext(
  data: FirebaseFirestore.DocumentData | undefined,
): OptimizationContext | null {
  const uid = data?.uid;
  const subjectUid = videoSubjectUid(data);
  return typeof uid === "string" && uid && subjectUid ?
    {uid, subjectUid, createdAt: data?.createdAt ?? null} : null;
}

export function optimizationContextMatches(
  data: FirebaseFirestore.DocumentData | undefined,
  expected: OptimizationContext,
): boolean {
  const current = readOptimizationContext(data);
  return current !== null && isDeepStrictEqual(current, {
    uid: expected.uid, subjectUid: expected.subjectUid,
    createdAt: expected.createdAt,
  });
}

export function optimizationCanProceed(
  data: FirebaseFirestore.DocumentData | undefined,
  expected: OptimizationContext,
): boolean {
  return optimizationContextMatches(data, expected) &&
    (!expected.runId || data?.optimizationRun?.runId === expected.runId) &&
    data?.optimized !== true && data?.status !== "ready";
}

export async function claimOptimizationRun(
  ref: FirebaseFirestore.DocumentReference,
  expected: OptimizationContext,
  runId: string,
  now = Date.now(),
): Promise<boolean> {
  return db.runTransaction(async (tx) => {
    const snapshot = await tx.get(ref);
    const current = snapshot.data();
    if (!optimizationCanProceed(current, expected)) return false;
    const lease = current?.optimizationRun;
    if (lease?.expiresAt?.toMillis?.() > now) return false;
    tx.update(ref, {optimizationRun: {
      runId, expiresAt: Timestamp.fromMillis(now + 10 * 60 * 1000),
    }});
    return true;
  });
}

export async function releaseOptimizationRun(
  ref: FirebaseFirestore.DocumentReference,
  expected: OptimizationContext,
): Promise<void> {
  await db.runTransaction(async (tx) => {
    const snapshot = await tx.get(ref);
    const current = snapshot.data();
    if (optimizationContextMatches(current, expected) &&
      current?.optimizationRun?.runId === expected.runId) {
      tx.update(ref, {optimizationRun: fieldValue.delete()});
    }
  });
}

// Every optimizer write requires the original submission to still exist.
// A duplicate worker cannot downgrade a completed or moderated video.
export async function commitOptimizationUpdate(
  ref: FirebaseFirestore.DocumentReference,
  expected: OptimizationContext,
  values: FirebaseFirestore.UpdateData<FirebaseFirestore.DocumentData>,
): Promise<boolean> {
  return db.runTransaction(async (tx) => {
    const snapshot = await tx.get(ref);
    const current = snapshot.data();
    if (!optimizationCanProceed(current, expected)) return false;
    const patch = {...values};
    if ([current?.status, current?.moderationStatus]
      .some((status) => status === "hidden" || status === "removed")) {
      // Assets may finish processing while a moderator hides a submission;
      // finishing encoding does not undo that moderation decision.
      for (const field of [
        "status", "moderationStatus", "visibility", "isPublic",
      ]) delete patch[field];
    }
    tx.update(ref, patch);
    return true;
  });
}
