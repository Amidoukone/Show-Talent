/* eslint-disable linebreak-style */
/* eslint-disable require-jsdoc */

import {randomUUID} from "node:crypto";
import {isDeepStrictEqual} from "node:util";
import type {Timestamp} from "firebase-admin/firestore";
import {onDocumentUpdated} from "firebase-functions/v2/firestore";
import {db, storage} from "./firebase";
import {LOW_CPU_REGION_OPTIONS} from "./function_runtime";
import {
  buildStorageDownloadUrl, videoObjectPaths,
} from "./storage_download_url";

async function rotate(path: string, revision: string): Promise<string | null> {
  const bucket = storage.bucket();
  for (let attempt = 0; attempt < 5; attempt++) {
    try {
      const [info] = await bucket.file(path).getMetadata();
      const metadata = info.metadata ?? {};
      const previous = String(metadata.adfootRevocationRevision ?? "");
      if (previous >= revision && metadata.firebaseStorageDownloadTokens) {
        return String(metadata.firebaseStorageDownloadTokens).split(",")[0];
      }
      const token = randomUUID();
      await bucket.file(path, {preconditionOpts: {
        ifGenerationMatch: info.generation,
        ifMetagenerationMatch: info.metageneration,
      }}).setMetadata({
        cacheControl: "private, no-store",
        metadata: {...metadata, firebaseStorageDownloadTokens: token,
          adfootRevocationRevision: revision},
      });
      return token;
    } catch (error) {
      const code = Number((error as {code?: unknown}).code);
      if (code === 404) return null;
      if (code !== 412) throw error;
    }
  }
  throw new Error("Media metadata changed during revocation.");
}

// Only rewrite Firebase download URLs for objects owned by this video.
// SDK Timestamp, GeoPoint and other Firestore value classes pass through.
function replaceUrls(value: unknown, urls: Map<string, string>): unknown {
  if (typeof value === "string") {
    const key = value.split("?")[0];
    return urls.get(key) ?? value;
  }
  if (Array.isArray(value)) return value.map((item) => replaceUrls(item, urls));
  if (value && Object.getPrototypeOf(value) === Object.prototype) {
    return Object.fromEntries(Object.entries(value).map(([key, item]) =>
      [key, replaceUrls(item, urls)]));
  }
  return value;
}

export async function revokeVideoLinks(
  id: string, when: Timestamp,
): Promise<void> {
  const revision = String(when.seconds).padStart(12, "0") +
    String(when.nanoseconds).padStart(9, "0");
  const bucket = storage.bucket();
  const ref = db.collection("videos").doc(id);
  const video = await ref.get();
  if (!video.exists ||
    String(video.get("mediaRevocationCompleted") ?? "") >= revision) return;
  const paths = await videoObjectPaths(id);
  const urls = new Map<string, string>();
  await Promise.all(paths.map(async (path) => {
    const token = await rotate(path, revision);
    if (!token) return;
    const url = buildStorageDownloadUrl(bucket.name, path, token);
    urls.set(url.split("?")[0], url);
  }));
  await db.runTransaction(async (tx) => {
    const current = await tx.get(ref);
    if (!current.exists ||
      String(current.get("mediaRevocationCompleted") ?? "") >= revision) return;
    const patch: FirebaseFirestore.DocumentData = {
      mediaRevocationCompleted: revision,
    };
    for (const [key, value] of Object.entries(current.data() ?? {})) {
      const next = replaceUrls(value, urls);
      if (!isDeepStrictEqual(next, value)) patch[key] = next;
    }
    tx.update(ref, patch);
  });
}

export const revokeRestrictedVideoLinks = onDocumentUpdated(
  {...LOW_CPU_REGION_OPTIONS, document: "videos/{videoId}", retry: true},
  async (event) => {
    const change = event.data;
    if (!change) return;
    const before = change.before.data();
    const after = change.after.data();
    const withdrawn = after.playerConsentDecision === "refused" &&
      before.playerConsentDecision !== "refused";
    const restricted =
      (before.publicFeedVisible === true &&
        after.publicFeedVisible !== true) ||
      (before.status === "ready" && after.status !== "ready") ||
      (before.isPublic === true && after.isPublic === false) ||
      (before.visibility === "public" && after.visibility === "private");
    if (withdrawn || restricted) {
      await revokeVideoLinks(event.params.videoId, change.after.updateTime);
    }
  },
);
