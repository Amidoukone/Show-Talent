/* eslint-disable linebreak-style */
/* eslint-disable max-len */

import {randomUUID} from "crypto";

import {db, storage} from "./firebase";
import {socialCardObjectPath} from "./social_card";

type GcsUserMetadata = Record<string, string | undefined>;
type GcsFileMetadata = {
  metadata?: GcsUserMetadata;
  generation?: string | number;
  metageneration?: string | number;
};

/**
 * Gives an object a Firebase download token, reusing the one it already has.
 *
 * A Firebase Storage download URL is the object path plus a token held in the
 * object's own user metadata. Minting one is idempotent by construction: the
 * A conditional metadata write prevents concurrent callers from rotating the
 * token another caller has just returned. A failed metadata read propagates;
 * it must never be interpreted as an object having no token.
 *
 * @param {string} bucketName Bucket the object lives in.
 * @param {string} objectPath Full object path inside that bucket.
 * @return {Promise<string>} The object's download token.
 */
export async function ensureDownloadToken(
  bucketName: string,
  objectPath: string,
): Promise<string> {
  const bucket = storage.bucket(bucketName);
  for (let attempt = 0; attempt < 5; attempt++) {
    const [raw] = await bucket.file(objectPath).getMetadata();
    const meta = raw as GcsFileMetadata;
    const md = meta.metadata ?? {};
    const stored = md["firebaseStorageDownloadTokens"];
    const token = typeof stored === "string" ?
      stored.split(",").map((entry) => entry.trim()).find(Boolean) : undefined;
    if (token) return token;
    if (meta.generation == null || meta.metageneration == null) {
      throw new Error("Storage metadata version unavailable.");
    }
    const candidate = randomUUID();
    try {
      await bucket.file(objectPath, {preconditionOpts: {
        ifGenerationMatch: meta.generation,
        ifMetagenerationMatch: meta.metageneration,
      }}).setMetadata({
        metadata: {...md, firebaseStorageDownloadTokens: candidate},
      });
      return candidate;
    } catch (error) {
      if (Number((error as {code?: unknown}).code) !== 412) throw error;
    }
  }
  throw new Error("Storage metadata remained busy after five attempts.");
}

/**
 * The public download URL for a tokenized object.
 *
 * @param {string} bucketName Bucket the object lives in.
 * @param {string} objectPath Full object path inside that bucket.
 * @param {string} token Download token from {@link ensureDownloadToken}.
 * @return {string} A URL any client can fetch.
 */
export function buildStorageDownloadUrl(
  bucketName: string,
  objectPath: string,
  token: string,
): string {
  return `https://firebasestorage.googleapis.com/v0/b/${bucketName}/o/${
    encodeURIComponent(objectPath)
  }?alt=media&token=${token}`;
}

/**
 * @param {string} id Video document ID.
 * @return {string[]} Supported thumbnail paths.
 */
function videoThumbnailPaths(id: string): string[] {
  return ["jpg", "jpeg", "png"].map((ext) => `thumbnails/thumbnail_${id}.${ext}`);
}

/**
 * Enumerates the storage namespace owned by one video, including orphan renditions.
 * @param {string} id Video document ID.
 * @return {Promise<string[]>} Object paths belonging to that document.
 */
export async function videoObjectPaths(id: string): Promise<string[]> {
  const [files] = await storage.bucket().getFiles({prefix: `mp4/${id}/`});
  return [
    `videos/${id}.mp4`,
    ...videoThumbnailPaths(id),
    // The rendered social preview holds a frame of the video, behind a public
    // download token like every object above. A revocation that rotated the
    // video and the still but not this one would leave a frame of a purged
    // clip reachable by anyone who had kept the preview URL.
    socialCardObjectPath(id),
    ...files.map((file) => file.name),
  ];
}

/**
 * Locates a video's still, wherever it ended up.
 *
 * The document's own `thumbnailPath` is authoritative when the object is
 * really there; the three conventional names are tried after it, because a
 * legacy upload may predate the field.
 *
 * @param {string} bucketName Bucket to search.
 * @param {string} videoId Video document id, which is also the session id.
 * @param {string | undefined} thumbnailPath Path recorded on the document.
 * @return {Promise<string>} The object path, or `""` when no still exists.
 */
export async function resolveThumbnailObjectPath(
  bucketName: string,
  videoId: string,
  thumbnailPath?: string,
): Promise<string> {
  const bucket = storage.bucket(bucketName);

  const candidates = videoThumbnailPaths(videoId);
  if (thumbnailPath && candidates.includes(thumbnailPath)) {
    candidates.splice(candidates.indexOf(thumbnailPath), 1);
    candidates.unshift(thumbnailPath);
  }
  for (const candidate of candidates) {
    const [exists] = await bucket.file(candidate).exists();
    if (exists) return candidate;
  }

  return "";
}

/**
 * The download URL for a video's still, or `""` when there is no still yet.
 *
 * Shared between the two functions that can write it, which is the point.
 *
 * There used to be exactly one moment in a video's life when this could be
 * written: inside `optimizeMp4Video`, after FFmpeg. That function is triggered
 * by the *video* object landing in Storage, and the client uploads the still
 * only afterwards — so the two race. On a weak connection, or a clip light
 * enough to remux in seconds, the optimizer reached the thumbnail lookup
 * before the still existed, wrote nothing, and nothing ever looked again:
 * `onObjectFinalized` never fires for `thumbnails/`, and `finalizeUpload` only
 * recorded the *path*. The video shipped with no still for the rest of its
 * life, and every profile grid showed a placeholder icon instead of a frame.
 *
 * It is the same race the comment on `isFinalizedUploadSession` describes for
 * description and caption. That one was closed from the finalize side; this
 * one was not.
 *
 * Now both writers call this: the optimizer when it finishes, and
 * `finalizeUpload` which by definition runs after the client has uploaded the
 * still. Whichever runs last fills the gap, and the token is idempotent so
 * they cannot disagree.
 *
 * @param {object} params Bucket, video id, and the recorded thumbnail path.
 * @return {Promise<string>} A fetchable URL, or `""`.
 */
export async function resolveThumbnailDownloadUrl(params: {
  bucketName: string;
  videoId: string;
  thumbnailPath?: string;
}): Promise<string> {
  let recorded = params.thumbnailPath;

  if (!recorded) {
    try {
      const snap = await db.collection("videos").doc(params.videoId).get();
      const value = snap.data()?.thumbnailPath;
      if (typeof value === "string") recorded = value;
    } catch {
      // The conventional names below still cover it. A document read that
      // fails here must not cost the video its still.
    }
  }

  const objectPath = await resolveThumbnailObjectPath(
    params.bucketName,
    params.videoId,
    recorded,
  );
  if (!objectPath) return "";

  const token = await ensureDownloadToken(params.bucketName, objectPath);
  return buildStorageDownloadUrl(params.bucketName, objectPath, token);
}
