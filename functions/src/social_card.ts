/* eslint-disable linebreak-style */
/* eslint-disable max-len */

import {randomUUID} from "crypto";
import {existsSync} from "fs";
import {mkdtemp, readFile, rm, writeFile} from "fs/promises";
import {tmpdir} from "os";
import {join} from "path";

import * as logger from "firebase-functions/logger";

import {storage} from "./firebase";

/* -------------------------------------------------------------------------- */
/* ffmpeg, loaded only when a card is actually rendered                        */
/* -------------------------------------------------------------------------- */

/*
 * Same lazy shape as the optimizer in index.ts, and for the same reason: this
 * module is reachable from the shared entry point, so a top-level
 * `import "fluent-ffmpeg"` would pull the encoder into the cold start of every
 * single callable in the service -- ninety of them that will never render an
 * image. The import happens on the first card and never again.
 */

type FfmpegBuilder = {
  input: (source: string) => FfmpegBuilder;
  inputOptions: (options: string[]) => FfmpegBuilder;
  complexFilter: (filters: string[]) => FfmpegBuilder;
  outputOptions: (options: string[]) => FfmpegBuilder;
  on: (event: string, handler: (arg?: unknown) => void) => FfmpegBuilder;
  save: (path: string) => void;
};

type FfmpegFactory = (() => FfmpegBuilder) & {
  setFfmpegPath: (path: string) => void;
};

let ffmpegPromise: Promise<FfmpegFactory> | null = null;

/**
 * @return {Promise<FfmpegFactory>} The encoder, imported on first use.
 */
function getFfmpeg(): Promise<FfmpegFactory> {
  if (!ffmpegPromise) {
    ffmpegPromise = Promise.all([
      import("fluent-ffmpeg"),
      import("@ffmpeg-installer/ffmpeg"),
    ]).then(([module, installer]) => {
      const factory = module.default as unknown as FfmpegFactory;
      factory.setFfmpegPath(installer.default.path);
      return factory;
    });
  }
  return ffmpegPromise;
}

/** Width of a social preview card, in pixels. */
export const SOCIAL_CARD_WIDTH = 1200;
/** Height of a social preview card, in pixels. */
export const SOCIAL_CARD_HEIGHT = 630;

/**
 * Where a rendered card lives in the bucket.
 *
 * One object per video, overwritten rather than versioned: the card is a
 * pure function of the video, and the video's frames never change.
 *
 * @param {string} videoId Video document id.
 * @return {string} Storage object path.
 */
export function socialCardObjectPath(videoId: string): string {
  return `social_cards/${videoId}.jpg`;
}

/**
 * The 1200x630 still a chat app shows next to a shared link.
 *
 * Three facts make this worth generating rather than reusing what is already
 * stored:
 *
 *  1. The thumbnail on a video document is produced on the phone, by
 *     `VideoTools.generateThumbnail`, at quality 50 and 512 px on its longest
 *     side. Facebook -- whose scraper WhatsApp, Messenger and Instagram all
 *     share -- renders the large preview card only above 600x315 and
 *     recommends 1200x630; below that it falls back to the small square
 *     thumbnail, which is what made a shared Adfoot link look like a bare URL
 *     next to a postage stamp.
 *  2. Most videos here are shot portrait. A 9:16 image in a 1.91:1 card is
 *     either cropped to a sliver of the player or shrunk into a corner.
 *     Filling the frame with a blurred copy of the same still and centring
 *     the real one is what every video platform does, and it is the only
 *     treatment that reads deliberately rather than broken.
 *  3. The frame can come from the video itself rather than from the phone's
 *     thumbnail, which is a 1080p source instead of a 512 px one.
 *
 * Generated once and kept in Storage: the crawler that renders a preview is
 * not the only one that will ask, and re-encoding per request would put an
 * ffmpeg pass in front of every forwarded message.
 */

type CardSource = {
  url: string;
  /** Videos need a seek; a still does not, and seeking one yields nothing. */
  isVideo: boolean;
};

/**
 * @param {unknown} value Candidate value.
 * @return {boolean} Whether it is an absolute http(s) URL.
 */
function isHttpUrl(value: unknown): value is string {
  return typeof value === "string" &&
    (value.startsWith("https://") || value.startsWith("http://"));
}

/**
 * @param {unknown} value Candidate value.
 * @return {Record<string, unknown> | null} The value as a plain record.
 */
function asRecord(value: unknown): Record<string, unknown> | null {
  return typeof value === "object" && value !== null ?
    value as Record<string, unknown> :
    null;
}

/**
 * @param {Record<string, unknown> | null} data Source record.
 * @param {string[]} keys Keys to try, in order.
 * @return {string} The first non-empty trimmed string, or "".
 */
function firstString(
  data: Record<string, unknown> | null,
  keys: string[],
): string {
  if (!data) return "";
  for (const key of keys) {
    const value = data[key];
    if (typeof value === "string" && value.trim()) return value.trim();
  }
  return "";
}

/**
 * Sources to try, best first.
 *
 * The heaviest *playable* rendition wins, not the lightest: this runs once
 * per video, off the viewer's path, and resolution is the entire point. The
 * stored thumbnail is kept last as the source that always exists, even for a
 * document whose renditions are gone.
 *
 * @param {Record<string, unknown>} data Video document.
 * @return {CardSource[]} Ordered candidate sources.
 */
export function resolveCardSources(
  data: Record<string, unknown>,
): CardSource[] {
  const playback = asRecord(data["playback"]);
  const rawSources = playback ? playback["sources"] : data["sources"];

  const ranked: {url: string; height: number}[] = [];
  if (Array.isArray(rawSources)) {
    for (const source of rawSources) {
      const record = asRecord(source);
      if (!record) continue;
      const url = firstString(record, ["url", "videoUrl"]);
      if (!isHttpUrl(url)) continue;
      const rawHeight = record["height"];
      const height = typeof rawHeight === "number" && Number.isFinite(rawHeight) ?
        rawHeight :
        0;
      ranked.push({url, height});
    }
  }
  ranked.sort((left, right) => right.height - left.height);

  const candidates: CardSource[] = ranked.map(({url}) => ({url, isVideo: true}));

  const master = firstString(data, ["videoUrl"]);
  if (isHttpUrl(master)) {
    candidates.push({url: master, isVideo: true});
  }

  const thumbnail = firstString(data, ["thumbnail", "thumbnailUrl"]);
  if (isHttpUrl(thumbnail)) {
    candidates.push({url: thumbnail, isVideo: false});
  }

  const seen = new Set<string>();
  return candidates.filter((candidate) => {
    if (seen.has(candidate.url)) return false;
    seen.add(candidate.url);
    return true;
  });
}

/**
 * The Adfoot mark, white with transparency, overlaid on every card.
 *
 * Resolved at call time rather than at import: `__dirname` is `lib/` after
 * the TypeScript build, and the asset sits next to the sources it was
 * committed with.
 *
 * @return {string | null} Absolute path, or null when the asset is missing.
 */
function badgePath(): string | null {
  const candidates = [
    join(__dirname, "..", "assets", "adfoot-badge.png"),
    join(process.cwd(), "assets", "adfoot-badge.png"),
  ];
  for (const candidate of candidates) {
    if (existsSync(candidate)) return candidate;
  }
  return null;
}

/**
 * Ceiling on a source downloaded just to read one frame from it.
 *
 * The master of a long 1080p clip can be tens of megabytes, and the whole
 * point of ranking sources is that a lighter one usually sits next to it.
 * Skipping an oversized candidate costs a little sharpness; downloading it
 * costs the request.
 */
const MAX_SOURCE_BYTES = 80 * 1024 * 1024;

/**
 * Brings a source onto local disk.
 *
 * ffmpeg can read https directly, and on Windows it does. In the deployed
 * Linux container it segfaulted on every source, image and video alike --
 * which is also how the optimizer has always worked around it: every ffmpeg
 * pass in this service runs against a local file (see `remuxMp4` and
 * `transcodeMp4Rendition`). Matching that is the difference between a proven
 * pattern and an untested one.
 *
 * @param {string} url Source URL.
 * @param {string} destination Local path to write.
 * @return {Promise<boolean>} Whether the file is now on disk.
 */
async function downloadSource(
  url: string,
  destination: string,
): Promise<boolean> {
  const response = await fetch(url);
  if (!response.ok || !response.body) return false;

  const declaredLength = Number(response.headers.get("content-length"));
  if (Number.isFinite(declaredLength) && declaredLength > MAX_SOURCE_BYTES) {
    return false;
  }

  const bytes = Buffer.from(await response.arrayBuffer());
  if (bytes.length === 0 || bytes.length > MAX_SOURCE_BYTES) return false;

  await writeFile(destination, bytes);
  return true;
}

/**
 * The filter graphs to try, richest first.
 *
 * A ladder rather than one graph, because the encoder here is a 2018 static
 * build and a filter that works on one platform can abort on another -- the
 * first version of this used `gblur` and segfaulted on every single source
 * once deployed, with nothing to say which part of the chain was at fault.
 * `boxblur` replaces it (2008-vintage, no SIMD paths worth distrusting), and
 * each rung below drops one more effect, so the worst case is a plain
 * cropped 1200x630 card instead of no card at all.
 *
 * Which rung produced the card is logged, so a silent downgrade is still
 * visible.
 *
 * @param {string | null} badge Path to the mark, when it is available.
 * @return {{name: string, filters: string[], withBadge: boolean}[]} The ladder.
 */
function filterLadder(
  badge: string | null,
): {name: string; filters: string[]; withBadge: boolean}[] {
  const cover =
    `[0:v]scale=${SOCIAL_CARD_WIDTH}:${SOCIAL_CARD_HEIGHT}` +
    ":force_original_aspect_ratio=increase," +
    `crop=${SOCIAL_CARD_WIDTH}:${SOCIAL_CARD_HEIGHT}`;
  const contain =
    "[0:v]scale=1024:530:force_original_aspect_ratio=decrease[fg]";

  const rungs: {name: string; filters: string[]; withBadge: boolean}[] = [];

  if (badge) {
    rungs.push({
      name: "blurred+badge",
      withBadge: true,
      filters: [
        `${cover},boxblur=20:2,eq=brightness=-0.18:saturation=0.85[bg]`,
        contain,
        "[bg][fg]overlay=(W-w)/2:(H-h)/2[base]",
        "[1:v]scale=104:104[mark]",
        "[base][mark]overlay=38:H-h-30",
      ],
    });
  }

  rungs.push({
    name: "blurred",
    withBadge: false,
    filters: [
      `${cover},boxblur=20:2[bg]`,
      contain,
      "[bg][fg]overlay=(W-w)/2:(H-h)/2",
    ],
  });

  rungs.push({
    name: "contained",
    withBadge: false,
    filters: [
      `${cover}[bg]`,
      contain,
      "[bg][fg]overlay=(W-w)/2:(H-h)/2",
    ],
  });

  rungs.push({
    name: "cropped",
    withBadge: false,
    filters: [`${cover}`],
  });

  return rungs;
}

/**
 * Runs one filter graph over a local source.
 *
 * @param {string} sourcePath Local source file.
 * @param {boolean} isVideo Whether to seek before reading a frame.
 * @param {string[]} filters Filter graph.
 * @param {string | null} badge Second input, when the graph uses one.
 * @param {string} outputPath Where to write the JPEG.
 * @return {Promise<void>} Resolves once ffmpeg exits successfully.
 */
async function runFilterGraph(
  sourcePath: string,
  isVideo: boolean,
  filters: string[],
  badge: string | null,
  outputPath: string,
): Promise<void> {
  const ffmpeg = await getFfmpeg();

  return new Promise<void>((resolve, reject) => {
    const command = ffmpeg();

    if (isVideo) {
      // One second in, not frame zero: the first frame of a phone recording
      // is routinely a blur or a black fade. `-ss` before `-i` on a local
      // file is an instant seek.
      command.input(sourcePath).inputOptions(["-ss", "1"]);
    } else {
      command.input(sourcePath);
    }
    if (badge) {
      command.input(badge);
    }

    command
      .complexFilter(filters)
      .outputOptions(["-frames:v", "1", "-q:v", "3"])
      .on("error", (error?: unknown) => reject(error))
      .on("end", () => resolve())
      .save(outputPath);
  });
}

/**
 * Renders one candidate source into a 1200x630 JPEG.
 *
 * @param {CardSource} source Candidate frame source.
 * @param {string} workDir Scratch directory for this render.
 * @param {string} outputPath Where to write the JPEG.
 * @return {Promise<string>} The name of the filter rung that produced it.
 */
async function renderCard(
  source: CardSource,
  workDir: string,
  outputPath: string,
): Promise<string> {
  const sourcePath = join(workDir, source.isVideo ? "source.mp4" : "source.img");
  if (!await downloadSource(source.url, sourcePath)) {
    throw new Error("source could not be downloaded");
  }

  const badge = badgePath();
  let lastError: unknown = new Error("no filter graph was attempted");

  for (const rung of filterLadder(badge)) {
    try {
      await runFilterGraph(
        sourcePath,
        source.isVideo,
        rung.filters,
        rung.withBadge ? badge : null,
        outputPath,
      );
      return rung.name;
    } catch (error) {
      lastError = error;
      logger.warn("social card filter graph refused", {
        rung: rung.name,
        error: (error as Error).message,
      });
    }
  }

  throw lastError;
}

/**
 * The bytes of a video's social card, rendering it on first demand.
 *
 * The hot path is one GCS read and nothing else. It used to be three --
 * `exists()`, then `getMetadata()` for a download token, then `download()` --
 * which put roughly two seconds in front of an image a crawler is waiting on,
 * every time, for a file that was already sitting there. Attempting the read
 * and treating its failure as "not generated yet" collapses all three into
 * the one call that actually returns something.
 *
 * Rendering happens at most once per video. The bytes are returned straight
 * from the local render rather than read back from the bucket, so the first
 * caller does not pay for a round trip to fetch what it just wrote.
 *
 * Null is never an error worth failing a request over: the card route answers
 * 404 and the crawler falls back to the page's other signals.
 *
 * @param {string} videoId Video document id.
 * @param {Record<string, unknown>} data Video document.
 * @return {Promise<Buffer | null>} JPEG bytes, or null when none could be made.
 */
export async function readSocialCardBytes(
  videoId: string,
  data: Record<string, unknown>,
): Promise<Buffer | null> {
  const objectPath = socialCardObjectPath(videoId);

  try {
    const [bytes] = await storage.bucket().file(objectPath).download();
    if (bytes.length > 0) return bytes;
  } catch (error) {
    // 404 is the ordinary case on a video nobody has shared yet. Anything
    // else is worth seeing, but the answer is the same either way: render it.
    const code = Number((error as {code?: unknown}).code);
    if (code !== 404) {
      logger.warn("social card read failed; re-rendering", {
        videoId,
        error: (error as Error).message,
      });
    }
  }

  const sources = resolveCardSources(data);
  if (sources.length === 0) return null;

  const workDir = await mkdtemp(join(tmpdir(), `social-card-${videoId}-`));
  const outputPath = join(workDir, "card.jpg");

  try {
    let rendered = false;
    for (const source of sources) {
      try {
        const rung = await renderCard(source, workDir, outputPath);
        logger.info("social card rendered", {
          videoId,
          isVideo: source.isVideo,
          rung,
        });
        rendered = true;
        break;
      } catch (error) {
        // Each candidate can fail for its own reason -- an expired token, a
        // rendition that was swept, a source too large to pull. Falling
        // through to the next one is why the thumbnail is kept in the list.
        logger.warn("social card source refused", {
          videoId,
          isVideo: source.isVideo,
          error: (error as Error).message,
        });
      }
    }

    if (!rendered) return null;

    const bytes = await readFile(outputPath);

    await storage.bucket().upload(outputPath, {
      destination: objectPath,
      contentType: "image/jpeg",
      metadata: {
        contentType: "image/jpeg",
        // A year: the card never changes, and the one thing that would make
        // it wrong -- the video being deleted or its media revoked -- removes
        // this object too (collectOwnedVideoAssetPaths, videoObjectPaths).
        cacheControl: "public, max-age=31536000, immutable",
        // A download token so the object stays reachable the same way every
        // other asset of this video is, even though the card route serves the
        // bytes itself. `videoObjectPaths` rotates it on a revocation.
        metadata: {firebaseStorageDownloadTokens: randomUUID()},
      },
    });

    return bytes;
  } catch (error) {
    logger.error("social card generation failed", {
      videoId,
      error: (error as Error).message,
    });
    return null;
  } finally {
    await rm(workDir, {recursive: true, force: true}).catch(() => undefined);
  }
}
