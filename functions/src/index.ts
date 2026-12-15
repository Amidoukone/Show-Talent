/* eslint-disable linebreak-style */
/* eslint-disable require-jsdoc */
/* eslint-disable eol-last */
/* eslint-disable max-len */

import {tmpdir} from "os";
import {join} from "path";
import {existsSync, unlinkSync} from "node:fs";
import * as fsp from "node:fs/promises";
import {spawn} from "node:child_process";
import {randomUUID} from "node:crypto";
import {trackContractProofDraft} from "./contract_proof_actions";
import {onObjectFinalized, StorageObjectData} from "firebase-functions/v2/storage";
import {CloudEvent} from "firebase-functions/v2";

import {db, fieldValue} from "./firebase";
import {
  commitOptimizationUpdate,
  claimOptimizationRun,
  releaseOptimizationRun,
  optimizationCanProceed,
  optimizationContextMatches,
  readOptimizationContext,
} from "./video_optimization_state";
import {
  buildStorageDownloadUrl,
  ensureDownloadToken,
  resolveThumbnailDownloadUrl,
} from "./storage_download_url";
import {REGION} from "./function_runtime";
import {
  createUploadSession,
  finalizeUpload,
  requestThumbnailUploadUrl,
} from "./upload_session";

/* -------------------------------------------------------------------------- */
/* REGION & INIT                                                               */
/* -------------------------------------------------------------------------- */

const OPTIMIZE_TRIGGER_REGION =
  process.env.OPTIMIZE_TRIGGER_REGION || REGION;
const FIREBASE_CONFIG = parseFirebaseConfig(process.env.FIREBASE_CONFIG);
const STORAGE_BUCKET =
  process.env.STORAGE_BUCKET ||
  FIREBASE_CONFIG?.storageBucket ||
  defaultStorageBucket(process.env.GCLOUD_PROJECT) ||
  "adfoot-production.firebasestorage.app";
// maxInstances: 1 serialized *every* video optimization in the whole service.
// Measured in production: 4m14s for a cold first run, then ~1m to 1m30 each.
// At that rate a burst of uploads queues linearly — twenty near-simultaneous
// uploads left the last user waiting half an hour, and pending Storage events
// eventually expire rather than wait forever.
//
// Raising the ceiling costs nothing at rest: there is no minInstances here, so
// instances exist only while an encode is actually running. It raises peak
// concurrent spend during a burst, which is the trade this feature needs —
// video is the product. Tunable per environment so the ceiling can be moved
// without a code change.
const OPTIMIZE_MAX_INSTANCES = parsePositiveIntEnv(
  process.env.OPTIMIZE_MAX_INSTANCES,
  3,
);
// Raising the quality ceiling to 1080p roughly triples the pixels x264 has to
// chew through per clip, and the 540s budget has to cover download, encode and
// re-upload. Two vCPUs keeps a worst-case 3-minute 1080p encode comfortably
// inside it. Nothing runs at rest -- there is no minInstances here -- so this
// only costs more while an encode is actually happening.
const OPTIMIZE_CPU = parsePositiveIntEnv(process.env.OPTIMIZE_CPU, 2);
const OPTIMIZE_TRIGGER_OPTIONS = {
  region: OPTIMIZE_TRIGGER_REGION,
  memory: "2GiB" as const,
  cpu: OPTIMIZE_CPU,
  timeoutSeconds: 540,
  maxInstances: OPTIMIZE_MAX_INSTANCES,
  ...(STORAGE_BUCKET ? {bucket: STORAGE_BUCKET} : {}),
};
const MAX_OPTIMIZE_FILE_SIZE_BYTES = parsePositiveIntEnv(
  process.env.MAX_OPTIMIZE_FILE_SIZE_BYTES,
  150 * 1024 * 1024,
);
// Quality ceiling, not a target. A clip is only ever scaled *down*, and only
// when its short edge exceeds this. Everything at or under it keeps the exact
// pixel dimensions the phone recorded.
//
// The previous ladder stopped at 720p and, worse, picked the largest preset
// *below* the source's short edge — so a 1024x576 upload was re-encoded to
// 853x480 at 900 kbps and a 1080x1920 one to 720x1280. Users saw exactly that:
// heavier clips came back visibly softer than the file in their gallery.
const MAX_OUTPUT_SHORT_EDGE = parsePositiveIntEnv(
  process.env.MAX_OUTPUT_SHORT_EDGE,
  1080,
);

// Rate ceilings by output short edge. With CRF driving the encode these are
// caps for pathological scenes (confetti, grass in motion, crowd pans), not
// the bitrate every clip lands on -- a calm 1080p clip typically finishes far
// below its ceiling.
const MP4_RENDITION_PRESETS: readonly Mp4RenditionPreset[] = [
  {
    label: "360p",
    height: 360,
    videoBitrate: 900000,
    maxRate: 1200000,
    bufSize: 2400000,
    audioBitrate: 96000,
  },
  {
    label: "480p",
    height: 480,
    videoBitrate: 1600000,
    maxRate: 2200000,
    bufSize: 4400000,
    audioBitrate: 128000,
  },
  {
    label: "720p",
    height: 720,
    videoBitrate: 3500000,
    maxRate: 4500000,
    bufSize: 9000000,
    audioBitrate: 128000,
  },
  {
    label: "1080p",
    height: 1080,
    videoBitrate: 6500000,
    maxRate: 8500000,
    bufSize: 17000000,
    audioBitrate: 160000,
  },
];

// Constant Rate Factor: the encoder spends whatever bits the picture needs to
// hit a visual quality target, instead of forcing every clip through the same
// average bitrate. 20 is visually transparent for phone footage at these
// resolutions.
const OUTPUT_CRF = parsePositiveIntEnv(process.env.OUTPUT_CRF, 20);

// x264 speed/efficiency trade-off. "veryfast" was chosen when the ceiling was
// 720p; at 1080p it wastes roughly a third of the bitrate for the same
// quality. "faster" costs a little more CPU per clip and stays well inside the
// 540s budget.
const OUTPUT_X264_PRESET = process.env.OUTPUT_X264_PRESET || "faster";

// Upper bound on a source we are willing to pass through untouched (see
// shouldRemuxWithoutReencoding). Beyond it the file is re-encoded so a single
// huge upload can't become a huge download for every viewer on mobile data.
const MAX_PASSTHROUGH_BITRATE = parsePositiveIntEnv(
  process.env.MAX_PASSTHROUGH_BITRATE,
  12000000,
);

// --- Companion rendition ---------------------------------------------------
//
// A *second*, lighter MP4 published next to the delivered asset — never
// instead of it. The primary keeps the exact pixels and bitrate it has today:
// a recruiter on wifi sees what the phone filmed, untouched, passthrough
// included.
//
// The point is the other end of the fleet. The app already ships the whole
// adaptive ladder (VideoSourceSelector picks `_bestAtMost(sorted, 540)` on a
// low-tier network) and has never had anything to choose from, because this
// function emits exactly one source. On a connection that cannot sustain a
// 12 Mb/s stream, "one source" means buffering with no way out; the companion
// turns that into a video that plays.
//
// Off by default. Turning it on adds one encode per upload, and on the
// non-passthrough path that is a *second* encode sharing the same 540s budget
// as a worst-case 1080p one — measure a 3-minute clip before enabling this
// fleet-wide. Nothing about the primary asset changes either way.
const COMPANION_RENDITION_ENABLED =
  process.env.COMPANION_RENDITION_ENABLED === "true";
const COMPANION_RENDITION_HEIGHT = parsePositiveIntEnv(
  process.env.COMPANION_RENDITION_HEIGHT,
  480,
);
// Below this delivered bitrate the primary already streams anywhere, and a
// companion would be pure cost: an encode, an object, a token, for a file
// nobody would ever be served.
const COMPANION_MIN_SOURCE_BITRATE = parsePositiveIntEnv(
  process.env.COMPANION_MIN_SOURCE_BITRATE,
  2500000,
);
type StorageClient = {
  bucket: (name: string) => {
    file: (path: string, options?: {generation: string | number}) => {
      getMetadata: () => Promise<[unknown]>;
      setMetadata: (metadata: Record<string, unknown>) => Promise<unknown>;
      download: (
        options: {destination: string} | {start: number; end: number},
      ) => Promise<[Buffer]>;
      exists: () => Promise<[boolean]>;
      delete: (options?: {ignoreNotFound?: boolean}) => Promise<unknown>;
    };
    upload: (
      path: string,
      options: {destination: string; metadata: Record<string, unknown>;
        preconditionOpts?: {ifGenerationMatch: string | number}},
    ) => Promise<[{metadata?: {generation?: string | number}}, unknown?]>;
  };
};
type FfmpegBuilder = {
  outputOptions: (options: string[]) => FfmpegBuilder;
  on: (event: string, handler: (arg?: unknown) => void) => FfmpegBuilder;
  save: (path: string) => void;
};
type FfmpegFactory = ((inputPath: string) => FfmpegBuilder) & {
  setFfmpegPath: (path: string) => void;
};

let storagePromise: Promise<StorageClient> | null = null;
let ffmpegPromise: Promise<FfmpegFactory> | null = null;
let ffmpegPathPromise: Promise<string> | null = null;

function getStorage(): Promise<StorageClient> {
  if (!storagePromise) {
    storagePromise = import("@google-cloud/storage").then(
      ({Storage}) => new Storage() as unknown as StorageClient,
    );
  }
  return storagePromise;
}

function getFfmpegPath(): Promise<string> {
  if (!ffmpegPathPromise) {
    ffmpegPathPromise = import("@ffmpeg-installer/ffmpeg").then(
      (module) => module.default.path,
    );
  }
  return ffmpegPathPromise;
}

async function getFfmpeg(): Promise<FfmpegFactory> {
  if (!ffmpegPromise) {
    ffmpegPromise = Promise.all([
      import("fluent-ffmpeg"),
      getFfmpegPath(),
    ]).then(([module, ffmpegPath]) => {
      const ffmpeg = module.default as unknown as FfmpegFactory;
      ffmpeg.setFfmpegPath(ffmpegPath);
      return ffmpeg;
    });
  }
  return ffmpegPromise;
}

/* -------------------------------------------------------------------------- */
/* Utils                                                                       */
/* -------------------------------------------------------------------------- */

function sleep(ms: number) {
  return new Promise((res) => setTimeout(res, ms));
}

function parseFirebaseConfig(
  rawValue: string | undefined,
): {storageBucket?: string} | null {
  if (!rawValue) {
    return null;
  }

  try {
    return JSON.parse(rawValue) as {storageBucket?: string};
  } catch {
    return null;
  }
}

function defaultStorageBucket(projectId: string | undefined): string {
  if (!projectId) {
    return "";
  }
  return `${projectId}.appspot.com`;
}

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

interface VideoDoc {
  thumbnailPath?: string;
  width?: number;
  height?: number;
}

interface PlaybackSource {
  url: string;
  path: string;
  type: "mp4";
  quality: string;
  height: number;
  bitrate?: number;
}

interface PlaybackContract {
  version: number;
  mode: string;
  sources: PlaybackSource[];
  sourceAsset: PlaybackSource;
  fallback: PlaybackSource;
}

interface Mp4RenditionPreset {
  label: string;
  height: number;
  videoBitrate: number;
  maxRate: number;
  bufSize: number;
  audioBitrate: number;
}

interface Mp4Rendition extends Mp4RenditionPreset {
  actualHeight: number;
  scaleDimension: "width" | "height";
  outputFileName: string;
}

interface VideoDimensions {
  width: number;
  height: number;
}

interface ProbedMedia extends VideoDimensions {
  // Lowercase ffmpeg codec name ("h264", "hevc", ...), null when unreadable.
  videoCodec: string | null;
  // Lowercase ffmpeg codec name, null when the file carries no audio stream.
  audioCodec: string | null;
  // Container bitrate in bits per second, null when ffmpeg did not report it.
  bitrate: number | null;
}

function buildMp4PlaybackSource(
  url: string,
  objectPath: string,
  rendition: Pick<Mp4Rendition, "label" | "actualHeight" | "videoBitrate">
): PlaybackSource {
  return {
    url,
    path: objectPath,
    type: "mp4",
    quality: rendition.label,
    height: rendition.actualHeight,
    bitrate: rendition.videoBitrate,
  };
}

/**
 * The published playback contract for a video.
 *
 * `mode` used to be hard-coded to "mp4_only" even when a companion rendition
 * had just been published beside the master, so every multi-source video in
 * adfoot-production advertised a single-source contract. Nothing broke,
 * because both clients derive the real mode from the `sources` array and only
 * report this field as telemetry — which is precisely how the two ended up
 * disagreeing in the same log line: `playbackMode: "multi_rendition_mp4"`
 * beside `contractPlaybackMode: "mp4_only"`.
 *
 * A contract field that is wrong but unread is a trap for whoever reads it
 * next: an analytics job, the admin portal, a second client. The two values
 * here are the same ones both clients compute (Video.effectiveModeForSourceType
 * in each repository), so the contract now states what the sources show.
 *
 * @param {Array} mp4Sources Published sources, best first.
 * @param {PlaybackSource} fallbackSource The full-quality delivered asset.
 * @return {PlaybackContract} The contract written to the video document.
 */
function buildPlaybackContract(
  mp4Sources: readonly PlaybackSource[],
  fallbackSource: PlaybackSource
): PlaybackContract {
  return {
    version: 2,
    mode: mp4Sources.length > 1 ? "multi_rendition_mp4" : "mp4_only",
    sources: [...mp4Sources],
    sourceAsset: fallbackSource,
    fallback: fallbackSource,
  };
}

function toKbps(bitsPerSecond: number): string {
  return `${Math.round(bitsPerSecond / 1000)}k`;
}

function toEven(value: number): number {
  const rounded = Math.max(2, Math.round(value));
  return rounded % 2 === 0 ? rounded : rounded - 1;
}

function asPositiveInt(value: unknown): number | null {
  if (typeof value !== "number" || !Number.isFinite(value) || value <= 0) {
    return null;
  }
  return Math.round(value);
}

/**
 * Rate ceiling to apply to an output of the given short edge.
 *
 * The smallest preset at or above the output resolution — never one below it,
 * which is what used to starve a 576-tall clip on a 480p budget.
 *
 * @param {number} outputShortEdge Short edge of the encoded output, in pixels.
 * @return {Mp4RenditionPreset} Bitrate ceilings and label for that size.
 */
function selectRatePreset(outputShortEdge: number): Mp4RenditionPreset {
  const preset = MP4_RENDITION_PRESETS.find(
    (candidate) => candidate.height >= outputShortEdge,
  );
  return preset ?? MP4_RENDITION_PRESETS[MP4_RENDITION_PRESETS.length - 1];
}

function buildSingleMp4Rendition(
  sourceWidth: number | null,
  sourceHeight: number | null
): Mp4Rendition {
  return buildMp4RenditionForCeiling(
    sourceWidth,
    sourceHeight,
    MAX_OUTPUT_SHORT_EDGE,
  );
}

/**
 * Builds the rendition an encode should target for a given short-edge ceiling.
 *
 * Extracted so the companion rendition goes through the exact same scaling
 * rules as the delivered asset — same `min()` guard against upscaling, same
 * short-edge detection, same rate preset lookup — with nothing but the
 * ceiling differing between them.
 *
 * @param {number | null} sourceWidth Probed width, null when unknown.
 * @param {number | null} sourceHeight Probed height, null when unknown.
 * @param {number} ceiling Largest short edge the output may have, in pixels.
 * @return {Mp4Rendition} Scale plan, rate ceilings and output file name.
 */
function buildMp4RenditionForCeiling(
  sourceWidth: number | null,
  sourceHeight: number | null,
  ceiling: number,
): Mp4Rendition {
  const normalizedWidth = asPositiveInt(sourceWidth);
  const normalizedHeight = asPositiveInt(sourceHeight);
  const shortEdge =
    normalizedWidth && normalizedHeight ?
      Math.min(normalizedWidth, normalizedHeight) :
      normalizedHeight ?? normalizedWidth;

  // No source dimensions at all: encode as-is and only cap at the ceiling.
  const actualHeight = shortEdge ?
    toEven(Math.min(shortEdge, ceiling)) :
    ceiling;
  const preset = selectRatePreset(actualHeight);

  // Which dimension the short edge *is*, so the scale filter caps that one and
  // lets the other follow the source aspect ratio (-2 keeps it even).
  const scaleDimension =
    normalizedWidth && normalizedHeight && normalizedWidth <= normalizedHeight ?
      "width" :
      "height";

  return {
    ...preset,
    label: `${actualHeight}p`,
    actualHeight,
    scaleDimension,
    outputFileName: `${actualHeight}p.mp4`,
  };
}

/**
 * Bitrate viewers will actually be served for the delivered asset.
 *
 * On the passthrough path that is the source's own bitrate, not the rendition
 * ceiling — the ceiling would describe an encode that never ran.
 *
 * @param {ProbedMedia | null} media Probe result for the uploaded file.
 * @param {Mp4Rendition} rendition Rendition plan for the delivered asset.
 * @param {boolean} canRemux Whether the asset ships without re-encoding.
 * @return {number | null} Delivered bitrate in bps, null when unknown.
 */
function deliveredBitrate(
  media: ProbedMedia | null,
  rendition: Mp4Rendition,
  canRemux: boolean,
): number | null {
  if (canRemux) {
    return media?.bitrate ?? null;
  }
  return rendition.videoBitrate;
}

/**
 * True when a lighter companion rendition is worth encoding and publishing.
 *
 * Deliberately conservative: every "no" here leaves the video exactly as it
 * ships today, with a single source.
 *
 * @param {ProbedMedia | null} media Probe result for the uploaded file.
 * @param {number | null} delivered Bitrate viewers get for the primary asset.
 * @return {boolean} Whether to build the companion.
 */
function shouldBuildCompanionRendition(
  media: ProbedMedia | null,
  delivered: number | null,
): boolean {
  if (!COMPANION_RENDITION_ENABLED) {
    return false;
  }
  // Without real dimensions the scale filter has nothing to preserve the
  // aspect ratio against, and a companion that reframes the picture is worse
  // than no companion at all.
  if (!media || !media.width || !media.height) {
    return false;
  }
  // Never upscale, and never publish a "lighter" source that is not actually
  // lighter than the one it is meant to relieve.
  if (Math.min(media.width, media.height) <= COMPANION_RENDITION_HEIGHT) {
    return false;
  }
  if (delivered === null || delivered < COMPANION_MIN_SOURCE_BITRATE) {
    return false;
  }
  return true;
}

/**
 * Object path for a rendition published beside the delivered asset.
 *
 * `mp4/{videoId}/...`, never `videos/...`: optimizeMp4Video triggers on every
 * finalized `videos/**.mp4`, so publishing a companion there would re-enter
 * this function with a videoId of `{videoId}_something` and merge a ghost
 * document into the `videos` collection. The `mp4/` prefix is outside the
 * trigger, already public-readable in storage.rules, already owner-deletable
 * there, and already whitelisted by the admin asset collector.
 *
 * @param {string} videoId Firestore document id of the video.
 * @param {string} fileName Rendition file name, e.g. "480p.mp4".
 * @return {string} Full object path inside the bucket.
 */
function buildRenditionObjectPath(videoId: string, fileName: string): string {
  return `mp4/${videoId}/${fileName}`;
}

/**
 * True when the upload can be served as-is, with only its metadata rewritten.
 *
 * Re-encoding an already-fine H.264/AAC MP4 is pure generation loss: the
 * picture can only come back softer than the file the user picked in their
 * gallery, and it costs an ffmpeg run per upload. Every condition here is
 * about what the *player* needs — a codec the app can decode, a resolution
 * within the ceiling, and a bitrate a phone on mobile data can pull — so when
 * they all hold, the honest thing is to keep the user's own pixels.
 *
 * @param {ProbedMedia | null} media Probe result for the uploaded file.
 * @return {boolean} Whether the file can be remuxed instead of re-encoded.
 */
function shouldRemuxWithoutReencoding(media: ProbedMedia | null): boolean {
  if (!media || !media.width || !media.height) {
    return false;
  }
  if (media.videoCodec !== "h264") {
    return false;
  }
  // No audio stream is fine; a non-AAC one is not, since it would have to be
  // re-encoded anyway and a mixed copy/encode run buys nothing.
  if (media.audioCodec !== null && media.audioCodec !== "aac") {
    return false;
  }
  if (Math.min(media.width, media.height) > MAX_OUTPUT_SHORT_EDGE) {
    return false;
  }
  if (media.bitrate !== null && media.bitrate > MAX_PASSTHROUGH_BITRATE) {
    return false;
  }
  return true;
}

/**
 * Rewrites the container without touching a single encoded frame.
 *
 * `-movflags +faststart` is the whole point: it moves the moov atom to the
 * front so playback can start before the file has finished downloading.
 *
 * @param {string} inputPath Local path of the uploaded file.
 * @param {string} outputPath Local path to write.
 * @return {Promise<void>} Resolves once the remux completes.
 */
async function remuxMp4(
  inputPath: string,
  outputPath: string,
): Promise<void> {
  const ffmpeg = await getFfmpeg();

  await new Promise<void>((resolve, reject) => {
    const cmd = ffmpeg(inputPath)
      .outputOptions([
        "-y",
        "-c copy",
        "-movflags +faststart",
      ])
      .on("end", () => resolve())
      .on("error", (err: unknown) => reject(err))
      .save(outputPath);

    void cmd;
  });
}

async function transcodeMp4Rendition(
  inputPath: string,
  outputPath: string,
  rendition: Mp4Rendition
): Promise<void> {
  const ffmpeg = await getFfmpeg();
  // `min(...)` in the filter means a source already at or below the ceiling is
  // never upscaled — it passes through at its native size.
  const scaleFilter =
    rendition.scaleDimension === "width" ?
      `scale='min(${rendition.actualHeight},trunc(iw/2)*2)':-2` :
      `scale=-2:'min(${rendition.actualHeight},trunc(ih/2)*2)'`;

  await new Promise<void>((resolve, reject) => {
    const cmd = ffmpeg(inputPath)
      .outputOptions([
        "-y",
        "-c:v libx264",
        // High profile: better compression at the same quality than main, and
        // universally decodable on the Android/iOS versions this app targets.
        "-profile:v high",
        "-level 4.1",
        `-preset ${OUTPUT_X264_PRESET}`,
        "-pix_fmt yuv420p",
        "-movflags +faststart",
        `-vf ${scaleFilter}`,
        "-g 60",
        "-keyint_min 60",
        // CRF drives quality; maxrate/bufsize only cap the worst case.
        `-crf ${OUTPUT_CRF}`,
        `-maxrate ${toKbps(rendition.maxRate)}`,
        `-bufsize ${toKbps(rendition.bufSize)}`,
        "-c:a aac",
        `-b:a ${toKbps(rendition.audioBitrate)}`,
        "-ar 48000",
        "-ac 2",
      ])
      .on("end", () => resolve())
      .on("error", (err: unknown) => reject(err))
      .save(outputPath);

    void cmd;
  });
}

/**
 * Reads dimensions, codecs and overall bitrate out of `ffmpeg -i` stderr.
 *
 * The lines of interest look like:
 *   Duration: 00:01:09.32, start: 0.000000, bitrate: 4821 kb/s
 *   Stream #0:0(und): Video: h264 (High) (avc1 / ...), yuv420p, 1080x1920, ...
 *   Stream #0:1(und): Audio: aac (LC) (mp4a / ...), 48000 Hz, stereo, ...
 *
 * Every field is optional on purpose: a missing one only costs the caller the
 * remux fast path, never the upload.
 *
 * @param {string} logOutput Raw stderr captured from `ffmpeg -i`.
 * @return {ProbedMedia | null} Parsed media facts, or null without dimensions.
 */
function parseProbedMediaFromFfmpegLog(
  logOutput: string
): ProbedMedia | null {
  let dimensions: VideoDimensions | null = null;
  let videoCodec: string | null = null;
  let audioCodec: string | null = null;
  let bitrate: number | null = null;

  for (const rawLine of logOutput.split(/\r?\n/)) {
    const line = rawLine.trim();

    if (bitrate === null && line.startsWith("Duration:")) {
      const rateMatch = /bitrate:\s*(\d+)\s*kb\/s/i.exec(line);
      if (rateMatch) {
        bitrate = Number.parseInt(rateMatch[1], 10) * 1000;
      }
    }

    if (audioCodec === null && line.includes("Audio:")) {
      const codecMatch = /Audio:\s*([a-z0-9_]+)/i.exec(line);
      if (codecMatch) {
        audioCodec = codecMatch[1].toLowerCase();
      }
    }

    if (!line.includes("Video:")) {
      continue;
    }

    if (videoCodec === null) {
      const codecMatch = /Video:\s*([a-z0-9_]+)/i.exec(line);
      if (codecMatch) {
        videoCodec = codecMatch[1].toLowerCase();
      }
    }

    if (dimensions) {
      continue;
    }

    const match = /(?:^|[ ,])(\d{2,5})x(\d{2,5})(?:[ ,]|$)/.exec(line);
    if (!match) {
      continue;
    }

    const width = asPositiveInt(Number.parseInt(match[1], 10));
    const height = asPositiveInt(Number.parseInt(match[2], 10));
    if (width && height) {
      dimensions = {width, height};
    }
  }

  if (!dimensions) {
    return null;
  }

  return {
    width: dimensions.width,
    height: dimensions.height,
    videoCodec,
    audioCodec,
    bitrate,
  };
}

async function probeMedia(
  inputPath: string
): Promise<ProbedMedia | null> {
  const ffmpegPath = await getFfmpegPath();
  return new Promise((resolve) => {
    const proc = spawn(ffmpegPath, ["-i", inputPath], {
      stdio: ["ignore", "ignore", "pipe"],
    });

    let stderr = "";

    proc.stderr.on("data", (chunk: Buffer | string) => {
      stderr += chunk.toString();
      if (stderr.length > 32768) {
        stderr = stderr.slice(-32768);
      }
    });

    proc.on("error", () => resolve(null));
    proc.on("close", () => resolve(parseProbedMediaFromFfmpegLog(stderr)));
  });
}

/* -------------------------------------------------------------------------- */
/* Robust download                                                             */
/* -------------------------------------------------------------------------- */

async function robustDownload(
  bucketName: string,
  srcPath: string,
  destPath: string,
  attempts = 3,
  generation?: string | number,
): Promise<void> {
  const storage = await getStorage();
  const file = storage.bucket(bucketName).file(srcPath,
    generation == null ? undefined : {generation},
  );
  let lastErr: unknown = null;

  for (let i = 1; i <= attempts; i++) {
    try {
      console.log(`⬇️ Téléchargement (tentative ${i}/${attempts})`, srcPath);
      await file.download({destination: destPath});
      const stat = await fsp.stat(destPath);
      if (stat.size > 0) return;
      throw new Error("Fichier téléchargé vide.");
    } catch (e) {
      lastErr = e;
      console.warn(`⚠️ Échec tentative ${i}:`, (e as Error).message);
      await sleep(250 * i);
    }
  }

  throw lastErr ?? new Error("Échec téléchargement.");
}

/* -------------------------------------------------------------------------- */
/* MP4 Optimization                                                            */
/* -------------------------------------------------------------------------- */

export const trackUploadedContractProof = onObjectFinalized(
  {region: OPTIMIZE_TRIGGER_REGION, bucket: STORAGE_BUCKET, retry: true},
  async ({data, time}) => {
    if (!data?.name || !data?.bucket) return;
    await trackContractProofDraft(data.bucket, data.name, new Date(data.timeCreated ?? time));
  },
);

export const optimizeMp4Video = onObjectFinalized(
  OPTIMIZE_TRIGGER_OPTIONS,
  async (event: CloudEvent<StorageObjectData>) => {
    const object = event.data;
    const bucketName = object.bucket;
    const filePath = object.name || "";
    const contentType = object.contentType || "";

    console.log("🎯 Optimize trigger:", filePath);

    const videoPathMatch = /^videos\/([A-Za-z0-9_-]+)\.mp4$/i.exec(filePath);
    if (
      !filePath.startsWith("videos/") ||
      !videoPathMatch ||
      !contentType.startsWith("video/")
    ) {
      console.log("⛔️ Ignoré (non MP4)");
      return null;
    }

    const videoId = videoPathMatch[1];
    const fileName = `${videoId}.mp4`;
    const videoRef = db.collection("videos").doc(videoId);
    // Output events arrive before the worker commits its complete playback
    // contract. They must not mark an unfinished submission as optimized.
    if (object.metadata?.optimized === "true") return null;
    const initialVideo = await videoRef.get();
    const initialData = initialVideo.data();
    const expectedStoragePath = typeof initialData?.storagePath === "string" &&
      initialData.storagePath.trim() ?
      initialData.storagePath.trim() :
      `videos/${videoId}.mp4`;
    if (expectedStoragePath !== filePath) {
      console.log("⛔️ Ignoré (chemin source inattendu):", filePath);
      return null;
    }
    let optimizationContext = readOptimizationContext(initialData);
    if (!optimizationContext ||
      !optimizationCanProceed(initialData, optimizationContext)) {
      return null;
    }
    const inputStorage = await getStorage();
    const [rawSourceMetadata] = await inputStorage.bucket(bucketName)
      .file(filePath).getMetadata();
    const sourceMetadata = rawSourceMetadata as {
      generation?: string | number; metadata?: Record<string, unknown>;
    };
    const sourceGeneration = sourceMetadata.generation;
    if (sourceGeneration == null) throw new Error("Missing source generation.");
    if ((object.generation != null &&
      String(object.generation) !== String(sourceGeneration)) ||
      sourceMetadata.metadata?.optimized === "true") return null;
    const objectSize = Number.parseInt(String(object.size ?? "0"), 10);

    if (
      Number.isFinite(objectSize) &&
      objectSize > MAX_OPTIMIZE_FILE_SIZE_BYTES
    ) {
      console.warn(
        `⛔ File too large for optimization (${objectSize} bytes): ${filePath}`,
      );
      const marked = await commitOptimizationUpdate(videoRef, optimizationContext,
        {
          status: "error",
          optimized: false,
          optimizationError: "file_too_large",
          updatedAt: fieldValue.serverTimestamp(),
        },
      );
      if (marked) {
        const storage = await getStorage();
        await storage.bucket(bucketName).file(filePath,
          {generation: sourceGeneration},
        ).delete().catch((error) => {
          console.warn("⚠️ Oversized file deletion skipped:", (error as Error).message);
        });
      }
      return null;
    }

    // contentType above is whatever the client declared during upload —
    // trivial to spoof. Check the actual bytes before this file ever
    // reaches ffprobe/ffmpeg: a real MP4 starts with a 4-byte box size
    // followed by the ASCII box type "ftyp" at offset 4-8 (ISO base media
    // file format). A cheap ranged read here avoids running ffmpeg on
    // attacker-controlled bytes and avoids the full download below.
    const earlyStorage = await getStorage();
    const earlyFile = earlyStorage.bucket(bucketName).file(filePath,
      {generation: sourceGeneration},
    );
    let looksLikeMp4 = false;
    if (Number.isFinite(objectSize) && objectSize >= 12) {
      try {
        const [magicBytesHeader] = await earlyFile.download({start: 0, end: 11});
        looksLikeMp4 = magicBytesHeader.length >= 8 &&
          magicBytesHeader.subarray(4, 8).toString("ascii") === "ftyp";
      } catch (headerErr) {
        console.warn("⚠️ Header byte read failed:", (headerErr as Error).message);
        looksLikeMp4 = false;
      }
    }

    if (!looksLikeMp4) {
      console.warn(`⛔ Rejected upload that isn't a real MP4: ${filePath}`);
      const marked = await commitOptimizationUpdate(videoRef, optimizationContext,
        {
          status: "error",
          optimized: false,
          optimizationError: "invalid_file_format",
          updatedAt: fieldValue.serverTimestamp(),
        },
      );
      if (marked) {
        await earlyFile.delete().catch((error) => {
          console.warn("⚠️ Invalid file deletion skipped:", (error as Error).message);
        });
      }
      return null;
    }

    const storage = await getStorage();
    const bucket = storage.bucket(bucketName);
    const jobId = randomUUID();
    if (!await claimOptimizationRun(videoRef, optimizationContext, jobId)) return null;
    optimizationContext = {...optimizationContext, runId: jobId};
    const ownedOutputs = new Map<string, string | number>();
    const tempInput = join(tmpdir(), `${jobId}_${fileName}`);
    const optimizedFile = join(tmpdir(), `${jobId}_optimized_${fileName}`);
    // Named here so the `finally` below can reclaim it whether the companion
    // encode succeeded, failed halfway, or never ran.
    let companionFile: string | null = null;

    try {
      await robustDownload(bucketName, filePath, tempInput, 3, sourceGeneration);
      const videoSnap = await videoRef.get();
      if (!optimizationCanProceed(videoSnap.data(), optimizationContext)) return null;
      const videoDoc = videoSnap.data() as VideoDoc | undefined;
      const persistedWidth = asPositiveInt(videoDoc?.width) ?? null;
      const persistedHeight = asPositiveInt(videoDoc?.height) ?? null;
      const probedMedia = await probeMedia(tempInput);
      const sourceWidth = probedMedia?.width ?? persistedWidth;
      const sourceHeight = probedMedia?.height ?? persistedHeight;

      if (probedMedia) {
        await commitOptimizationUpdate(videoRef, optimizationContext,
          {
            width: sourceWidth,
            height: sourceHeight,
          },
        );

        console.log(
          `Playback source probed from media: ${sourceWidth}x${sourceHeight} ` +
            `${probedMedia.videoCodec ?? "?"}/${probedMedia.audioCodec ?? "none"} ` +
            `@${probedMedia.bitrate ?? "?"} bps`,
        );
      } else if (sourceWidth && sourceHeight) {
        console.log(
          `Playback source reused from metadata: ${sourceWidth}x${sourceHeight}`,
        );
      }

      const fallbackMp4Rendition = buildSingleMp4Rendition(
        sourceWidth,
        sourceHeight,
      );
      const canRemux = shouldRemuxWithoutReencoding(probedMedia);

      if (canRemux) {
        console.log(
          `Passthrough: source already streamable at ${sourceWidth}x${sourceHeight}, ` +
            "remuxing without re-encoding.",
        );
      } else if (sourceWidth && sourceHeight) {
        console.log(
          `Single MP4 output selected: ${sourceWidth}x${sourceHeight} -> ${fallbackMp4Rendition.label}`,
        );
      } else {
        console.log(
          `Single MP4 fallback (missing source dimensions) -> ${fallbackMp4Rendition.label}`,
        );
      }

      console.log("🎬 FFmpeg optimisation…");
      if (canRemux) {
        await remuxMp4(tempInput, optimizedFile);
      } else {
        await transcodeMp4Rendition(
          tempInput,
          optimizedFile,
          fallbackMp4Rendition,
        );
      }

      console.log("⬆️ Upload optimisé…");
      const currentVideoData = (await videoRef.get()).data();
      if (!optimizationCanProceed(currentVideoData, optimizationContext)) return null;
      // Consent can change after publication. Shared caches cannot revoke a stored response.
      const videoCacheControl = "private, no-store";
      const [uploaded] = await bucket.upload(optimizedFile, {
        destination: filePath,
        preconditionOpts: {ifGenerationMatch: sourceGeneration},
        metadata: {
          contentType: "video/mp4",
          cacheControl: videoCacheControl,
          metadata: {optimized: "true"},
        },
      });
      if (uploaded.metadata?.generation != null) {
        ownedOutputs.set(filePath, uploaded.metadata.generation);
      }

      console.log("Uploading canonical MP4 contract...");
      const videoToken = await ensureDownloadToken(bucketName, filePath);
      const videoUrl = buildStorageDownloadUrl(bucketName, filePath, videoToken);
      // On the passthrough path the delivered asset is the source itself, so
      // the contract must advertise the source's own height and bitrate --
      // the rendition ceiling would misreport what viewers actually receive,
      // and the feed-quality metrics are read straight off these fields.
      const deliveredRendition = canRemux && probedMedia ?
        {
          label: `${Math.min(probedMedia.width, probedMedia.height)}p`,
          actualHeight: Math.min(probedMedia.width, probedMedia.height),
          videoBitrate:
            probedMedia.bitrate ?? fallbackMp4Rendition.videoBitrate,
        } :
        fallbackMp4Rendition;

      const fallbackSource = buildMp4PlaybackSource(
        videoUrl,
        filePath,
        deliveredRendition,
      );
      const mp4Sources: PlaybackSource[] = [fallbackSource];

      // The delivered asset is already uploaded and contracted at this point.
      // Everything below is additive and fully isolated: a companion that
      // fails to encode, upload or tokenize leaves the video exactly as it
      // ships without this feature -- one source, full quality, published.
      // A lighter fallback is never worth failing an upload over.
      const companionRendition = shouldBuildCompanionRendition(
        probedMedia,
        deliveredBitrate(probedMedia, fallbackMp4Rendition, canRemux),
      ) ?
        buildMp4RenditionForCeiling(
          sourceWidth,
          sourceHeight,
          COMPANION_RENDITION_HEIGHT,
        ) :
        null;

      if (companionRendition) {
        try {
          console.log(
            `Companion rendition: ${sourceWidth}x${sourceHeight} -> ` +
              `${companionRendition.label}`,
          );
          companionFile = join(
            tmpdir(),
            `${jobId}_companion_${companionRendition.actualHeight}p_${fileName}`,
          );
          await transcodeMp4Rendition(
            tempInput,
            companionFile,
            companionRendition,
          );

          const companionPath = buildRenditionObjectPath(
            videoId,
            companionRendition.outputFileName,
          );
          let uploadedCompanionGeneration: string | number | null = null;
          try {
            const [companion] = await bucket.upload(companionFile, {
              destination: companionPath,
              metadata: {
                contentType: "video/mp4",
                cacheControl: videoCacheControl,
                // Belt and braces: `mp4/` is outside the trigger prefix, but a
                // future trigger widening must not turn this into a loop.
                metadata: {optimized: "true"},
              },
            });
            if (companion.metadata?.generation != null) {
              uploadedCompanionGeneration = companion.metadata.generation;
              ownedOutputs.set(companionPath, uploadedCompanionGeneration);
            }

            const companionToken = await ensureDownloadToken(
              bucketName,
              companionPath,
            );
            const companionSource = buildMp4PlaybackSource(
              buildStorageDownloadUrl(bucketName, companionPath, companionToken),
              companionPath,
              companionRendition,
            );
            // Appended, never prepended: `playback.fallback`, `sourceAsset` and
            // any consumer reading `sources.first` must keep resolving to the
            // full-quality asset exactly as they do today. Only the adaptive
            // selector, which sorts by height itself, looks further.
            mp4Sources.push(companionSource);
            console.log(`Companion rendition published: ${companionPath}`);
          } catch (uploadOrTokenError) {
            if (uploadedCompanionGeneration != null) {
              ownedOutputs.delete(companionPath);
              await bucket
                .file(companionPath, {generation: uploadedCompanionGeneration})
                .delete({ignoreNotFound: true})
                .catch(() => {});
            }
            throw uploadOrTokenError;
          }
        } catch (companionError) {
          console.warn(
            "⚠️ Companion rendition skipped:",
            (companionError as Error).message,
          );
        }
      }

      const playback = buildPlaybackContract(
        mp4Sources,
        fallbackSource,
      );

      /* ---------------------- Thumbnail URL ---------------------- */

      // Best effort, and no longer the only chance: finalizeUpload resolves
      // the same still afterwards, so losing the race here costs nothing.
      let thumbnail = "";
      try {
        thumbnail = await resolveThumbnailDownloadUrl({
          bucketName,
          videoId,
        });
      } catch (thumbnailError) {
        console.warn(
          "⚠️ Resolution miniature ignoree:",
          (thumbnailError as Error).message,
        );
      }

      /* ---------------------- Firestore write ---------------------- */

      const applied = await commitOptimizationUpdate(videoRef, optimizationContext,
        {
          videoUrl,
          playback,
          sources: [...mp4Sources],
          ...(thumbnail ? {thumbnail} : {}),
          optimized: true,
          status: "under_review",
          moderationStatus: "pending",
          visibility: "private",
          isPublic: false,
          updatedAt: fieldValue.serverTimestamp(),
          submittedForReviewAt: fieldValue.serverTimestamp(),
        },
      );

      console.log(applied ? "✅ Vidéo prête" : "Optimisation ignoree : soumission remplacee ou supprimee.");
    } catch (error) {
      if ([404, 412].includes(Number((error as {code?: unknown}).code))) {
        console.warn("Optimisation interrompue : objet source supprime ou remplace.");
        return null;
      }
      console.error("❌ Erreur optimisation:", (error as Error).message);
      await commitOptimizationUpdate(videoRef, optimizationContext,
        {
          status: "error",
          optimized: false,
          updatedAt: fieldValue.serverTimestamp(),
        },
      );
    } finally {
      try {
        const current = await videoRef.get();
        if (!optimizationContextMatches(current.data(), optimizationContext)) {
          for (const [path, generation] of ownedOutputs) {
            await bucket.file(path, {generation}).delete({ignoreNotFound: true});
          }
        }
      } catch (cleanupError) {
        console.warn("Nettoyage des sorties abandonnees incomplet:", cleanupError);
      }
      await releaseOptimizationRun(videoRef, optimizationContext).catch((error) => {
        console.warn("Liberation du traitement video differee:", error);
      });
      const tempFiles = [tempInput, optimizedFile];
      if (companionFile) {
        tempFiles.push(companionFile);
      }
      for (const f of tempFiles) {
        if (existsSync(f)) {
          try {
            unlinkSync(f);
            console.log("🧹 Fichier supprimé :", f);
          } catch (e) {
            console.warn("⚠️ Erreur suppression :", (e as Error).message);
          }
        }
      }
    }

    return null;
  }
);

/* -------------------------------------------------------------------------- */
/* EXISTING EXPORTS                                                            */
/* -------------------------------------------------------------------------- */

export {
  cleanupUnverifiedUsers,
  reapAbandonedUploadSessions,
  retryPendingAccountDeletions,
  retryPendingClubEnrollmentRevocations,
  migrateLegacyFcmTokens,
  migrateLegacyCvUrls,
  backfillPublicProfiles,
  backfillConversationSortDates,
  // Reprojette les fiches deja publiees : un declencheur ne voit que les
  // ecritures, et une fiche en ligne garderait son statut contractuel non
  // verifie jusqu'a ce que son titulaire modifie quelque chose.
  backfillContractStatusVisibility,
  // Maintient publiees les fiches qui l'etaient avant que la soumission
  // existe. Sans lui, le deploiement de L2 depublie d'un coup tout compte qui
  // n'est ni verifie ni « pending », sur une application deja en production.
  backfillGrandfatheredProfileSubmissions,
  cleanupDeletedConversationMessages,
} from "./cleanup";

/* -------------------------------------------------------------------------- */
/* ACTIONS (Cloud Functions callable)                                          */
/* -------------------------------------------------------------------------- */

export {
  likeVideo,
  reportVideo,
  deleteVideo,
  saveUserFcmToken,
  clearUserFcmToken,
  sendUserPush,
  sendOfferFanout,
  sendEventFanout,
  logClientEvents,
  shareVideo,
  videoActionLog,
} from "./actions";
export {followUser, unfollowUser, listUserFollows} from "./follow_actions";
export {drainPushCampaigns} from "./fanout_campaigns";

export {provisionManagedAccount} from "./managed_accounts";
export {
  deleteManagedAccount,
  changeManagedAccountRole,
  resendManagedAccountInvite,
  disableManagedAccountAuth,
  enableManagedAccountAuth,
  updateManagedAccountProfile,
  withdrawManagedMinorConsent,
  setManagedAccountMembership,
  // Habilitation a enroler des joueurs. Volontairement distincte de
  // l'abonnement juste au-dessus : l'enrolement ne s'achete pas, un club qui
  // declare ses joueurs faisant le travail de saisie a la place d'Adfoot.
  // Voir club_enrollment.ts.
  setClubEnrollmentRight,
  // Seule porte de retrait : elle traite aussi ce que le club a declare
  // pendant qu'il etait habilite. setClubEnrollmentRight n'accorde que.
  revokeClubEnrollment,
} from "./admin_account_actions";
export {
  adminDeleteVideo,
  adminRejectVideo,
  adminSetVideoStatus,
  adminDeleteEvent,
  adminDeleteOffer,
  adminSetEventStatus,
  adminSetOfferStatus,
} from "./admin_content_actions";
export {
  adminDeleteContactIntake,
  adminDeleteContactIntakeConversation,
  adminSetContactIntakeFollowUp,
  submitContactIntakeFeedback,
} from "./admin_contact_intake_actions";
export {completeEmailVerification} from "./account_verification_actions";
export {deleteOwnAccount} from "./account_deletion_actions";
export {videoShareCard, videoSharePage} from "./video_share_page";
export {createCvViewLink, cvViewPage, cleanupExpiredCvViewTickets} from "./cv_view";
export {
  createPassportViewLink,
  passportViewPage,
  cleanupExpiredPassportViewTickets,
} from "./passport_view";
export {
  deriveUserSearchFields,
  deriveUserSearchFieldsFromContact,
  refreshPlayersReachingMajority,
} from "./user_search_fields";
export {
  syncPublicProfileOnContactWrite,
  syncPublicProfileOnUserWrite,
} from "./public_profile_projection";
// Cycle de vie du rattachement club-joueur. Le club declare, le joueur
// confirme, conteste ou clot. Aucune ecriture cliente n'est permise sur
// player_club_links : ces callables sont les seuls a connaitre les
// transitions autorisees.
export {
  enrollClubPlayer,
  proposeClubLink,
  confirmClubLink,
  confirmedSquadName,
  contestClubLink,
  endClubLink,
  // Une video deposee par un club ne vaut pas consentement du joueur : il
  // repond ici, et adminSetVideoStatus refuse de publier sans sa reponse.
  respondToClubVideo,
} from "./club_links";
// Joueurs geres : sans compte propre, entierement pilotes par leur
// structure. Aucune ecriture cliente sur managed_player_declarations : voir
// managed_players.ts.
export {
  declareManagedPlayer,
  submitManagedPlayerDeclaration,
  reviewManagedPlayerDeclaration,
  archiveManagedPlayer,
} from "./managed_players";
// Le statut contractuel publie sur piece approuvee. Le joueur depose,
// l'administration examine, la purge detruit au terme de conservation.
// Aucune ecriture cliente sur `contractStatusProof` : voir
// contract_status_proof.ts.
export {
  submitContractStatusProof,
  reviewContractStatusProof,
  purgeExpiredContractProofs,
} from "./contract_proof_actions";
// Les coordonnees dans une offre ou un evenement. Le lot L1 avait ferme les
// champs libres du profil ; ces deux descriptions, lisibles par tout compte
// connecte, n'avaient aucun controle, et le bloc d'auteur recopie dans le
// document aucune liste blanche de cles.
export {
  redactOfferContactDetails,
  redactEventContactDetails,
  backfillOpportunityContactRedaction,
} from "./opportunity_moderation";
export {notifyContactIntakeCreated} from "./contact_intake_notifications";
export {syncVideoAudience} from "./profile_access_sync";

/* -------------------------------------------------------------------------- */
/* UPLOAD SESSION                                                              */
/* -------------------------------------------------------------------------- */

export {createUploadSession, finalizeUpload, requestThumbnailUploadUrl};

export {revokeRestrictedVideoLinks} from "./video_media_revocation";
export {
  opportunityParticipation, cleanupOfferRelations, cleanupEventRelations,
  migrateNewOfferRelations, migrateNewEventRelations, migrateExistingOpportunityRelations,
} from "./opportunity_participation";
