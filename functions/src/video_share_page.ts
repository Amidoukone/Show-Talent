/* eslint-disable linebreak-style */
/* eslint-disable require-jsdoc */
/* eslint-disable max-len */

import type {Request, Response} from "express";
import {onRequest} from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";

import {db} from "./firebase";
import {LOW_CPU_REGION_OPTIONS} from "./function_runtime";
import {publicVideoAudience, videoSubjectUid} from "./profile_access_sync";
import {
  SOCIAL_CARD_HEIGHT,
  SOCIAL_CARD_WIDTH,
  readSocialCardBytes,
} from "./social_card";

const DEFAULT_SHARE_BASE_URL = "https://adfoot.org";
const DEFAULT_ANDROID_PACKAGE_NAME = "org.adfoot.app";
const DEFAULT_ANDROID_DOWNLOAD_PATH = "/download/android/";
const DEFAULT_APP_LINK_SCHEME = "adfoot";
const IOS_APP_ID = "6811051563";
const IOS_APP_STORE_URL = `https://apps.apple.com/app/adfoot/id${IOS_APP_ID}`;
const VIDEO_ID_PATTERN = /^[A-Za-z0-9_-]{6,80}$/;

/**
 * Query flag that suppresses the automatic hand-off to the app.
 *
 * The page adds it to its own fallback URL, so a phone that bounced off a
 * failed app launch does not try again on the way back, and a viewer who
 * genuinely wants the web player can reach it by hand.
 */
const STAY_ON_WEB_PARAM = "web";

type VideoShareViewModel = {
  id: string;
  canonicalUrl: string;
  title: string;
  description: string;
  caption: string;
  videoUrl: string;
  /** Playable URLs, lightest first. Empty when nothing is playable. */
  playbackUrls: string[];
  thumbnailUrl: string;
  socialCardUrl: string;
  authorName: string;
  authorRole: string;
  androidIntentUrl: string;
  androidDownloadUrl: string;
  appSchemeUrl: string;
  stayOnWebUrl: string;
};

function getString(data: Record<string, unknown>, key: string): string {
  const value = data[key];
  return typeof value === "string" ? value.trim() : "";
}

function getFirstString(data: Record<string, unknown>, keys: string[]): string {
  for (const key of keys) {
    const value = getString(data, key);
    if (value) return value;
  }
  return "";
}

function asRecord(value: unknown): Record<string, unknown> | null {
  return typeof value === "object" && value !== null ?
    value as Record<string, unknown> :
    null;
}

function isHttpUrl(value: string): boolean {
  return value.startsWith("https://") || value.startsWith("http://");
}

function firstSourceUrl(rawSources: unknown): string {
  if (!Array.isArray(rawSources)) return "";
  for (const source of rawSources) {
    const sourceRecord = asRecord(source);
    if (!sourceRecord) continue;
    const url = getFirstString(sourceRecord, ["url", "videoUrl"]);
    if (isHttpUrl(url)) return url;
  }
  return "";
}

function resolveVideoUrl(data: Record<string, unknown>): string {
  const direct = getString(data, "videoUrl");
  if (isHttpUrl(direct)) return direct;

  const playback = asRecord(data["playback"]);
  if (playback) {
    const fallback = asRecord(playback["fallback"]);
    const fallbackUrl = fallback ?
      getFirstString(fallback, ["url", "videoUrl"]) :
      "";
    if (isHttpUrl(fallbackUrl)) return fallbackUrl;

    const sourceAsset = asRecord(playback["sourceAsset"]);
    const sourceAssetUrl = sourceAsset ?
      getFirstString(sourceAsset, ["url", "videoUrl"]) :
      "";
    if (isHttpUrl(sourceAssetUrl)) return sourceAssetUrl;

    const playbackSourceUrl = firstSourceUrl(playback["sources"]);
    if (playbackSourceUrl) return playbackSourceUrl;
  }

  return firstSourceUrl(data["sources"]);
}

/**
 * Every playable source, lightest first.
 *
 * The page used to hand the browser one URL, and always the full-quality
 * master: a 1080p at 5-10 Mb/s, offered to whoever opened a shared link,
 * typically a recruiter on mobile data. The app has arbitrated quality since
 * the companion renditions shipped; this page never did, which made it the one
 * surface of the product that ignored the viewer's connection.
 *
 * Ordering by height ascending and emitting them all as `<source>` lets the
 * browser take the first it can play — the 480p when one exists — while
 * leaving the master reachable. `og:video` deliberately keeps pointing at the
 * master (see renderVideoPage): social previews want the best asset, and they
 * do not stream it to a phone.
 *
 * @param {Record<string, unknown>} data Video document.
 * @return {string[]} Distinct playable URLs, lightest first.
 */
function resolvePlaybackUrls(data: Record<string, unknown>): string[] {
  const playback = asRecord(data["playback"]);
  const rawSources = playback ? playback["sources"] : data["sources"];
  if (!Array.isArray(rawSources)) return [];

  const scored: {url: string; height: number}[] = [];
  for (const source of rawSources) {
    const record = asRecord(source);
    if (!record) continue;
    const url = getFirstString(record, ["url", "videoUrl"]);
    if (!isHttpUrl(url)) continue;

    const rawHeight = record["height"];
    // No height means no way to rank it: send it to the back rather than
    // letting an unlabelled source outrank a known-light one.
    const height = typeof rawHeight === "number" && Number.isFinite(rawHeight) ?
      rawHeight :
      Number.MAX_SAFE_INTEGER;
    scored.push({url, height});
  }

  scored.sort((left, right) => left.height - right.height);

  const seen = new Set<string>();
  const ordered: string[] = [];
  for (const entry of scored) {
    if (seen.has(entry.url)) continue;
    seen.add(entry.url);
    ordered.push(entry.url);
  }
  return ordered;
}

function htmlEscape(value: string): string {
  return value
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

/**
 * Escapes a value for a JavaScript string literal inside a `<script>` block.
 *
 * `htmlEscape` is the wrong tool there -- the HTML parser does not decode
 * entities inside a classic script -- and `</script>` appearing in any
 * interpolated value would close the block early. Only the app link and the
 * canonical URL go through here, and both are built from a validated video
 * id, but a sanitizer that depends on its inputs staying trustworthy is not
 * a sanitizer.
 *
 * @param {string} value Raw value.
 * @return {string} A safe JavaScript string literal, quotes included.
 */
function scriptStringEscape(value: string): string {
  return JSON.stringify(value).replace(/</g, "\\u003c");
}

function truncate(value: string, maxLength: number): string {
  const normalized = value.replace(/\s+/g, " ").trim();
  if (normalized.length <= maxLength) return normalized;
  return `${normalized.slice(0, Math.max(0, maxLength - 1)).trim()}...`;
}

/**
 * The video id in `/v/{id}` and `/v/{id}/card.jpg`.
 *
 * @param {string} path Request path.
 * @return {{videoId: string, wantsCard: boolean} | null} Parsed route.
 */
function parseSharePath(
  path: string,
): {videoId: string; wantsCard: boolean} | null {
  const cleanPath = path.split("?")[0] || "";
  const segments = cleanPath.split("/").filter(Boolean);
  if (segments.length < 2 || segments[0] !== "v") return null;

  const wantsCard = segments.length > 2 && segments[2] === "card.jpg";
  if (segments.length > 2 && !wantsCard) return null;

  try {
    const videoId = decodeURIComponent(segments[1]).trim();
    if (!VIDEO_ID_PATTERN.test(videoId)) return null;
    return {videoId, wantsCard};
  } catch {
    return null;
  }
}

function normalizedBaseUrl(
  raw: string | undefined,
  fallback = DEFAULT_SHARE_BASE_URL
): string {
  const value = (raw || "").trim();
  if (!value) return fallback;

  try {
    const url = new URL(value);
    if (url.protocol !== "https:" || !url.hostname) {
      return fallback;
    }
    url.pathname = url.pathname.replace(/\/+$/, "");
    url.search = "";
    url.hash = "";
    return url.toString().replace(/\/+$/, "");
  } catch (_) {
    return fallback;
  }
}

function resolveRequestPath(request: Request): string {
  return request.path || request.originalUrl || request.url || "/";
}

function resolveRequestBaseUrl(): string {
  const configuredBaseUrl = process.env.VIDEO_SHARE_BASE_URL;
  if (configuredBaseUrl && configuredBaseUrl.trim()) {
    return normalizedBaseUrl(configuredBaseUrl);
  }

  const projectId = (process.env.GCLOUD_PROJECT || "").trim();
  if (projectId === "adfoot-staging") {
    return normalizedBaseUrl("https://adfoot-staging.firebaseapp.com");
  }

  return DEFAULT_SHARE_BASE_URL;
}

function resolveCanonicalUrl(videoId: string): string {
  const baseUrl = resolveRequestBaseUrl();
  return `${baseUrl}/v/${encodeURIComponent(videoId)}`;
}

function resolveSocialCardUrl(videoId: string): string {
  return `${resolveCanonicalUrl(videoId)}/card.jpg`;
}

function resolveAndroidPackageName(): string {
  const configured = (process.env.ANDROID_PACKAGE_NAME || "").trim();
  return configured || DEFAULT_ANDROID_PACKAGE_NAME;
}

/**
 * The private scheme the installed app registers, per environment.
 *
 * Mirror of `AppEnvironmentConfig.appLinkScheme` on the mobile side and of
 * `manifestPlaceholders.adfootLinkScheme` in `android/app/build.gradle`. The
 * three have to agree: this page is the only thing that ever emits the
 * scheme, and the app is the only thing that answers it.
 *
 * @return {string} Scheme without the `://`.
 */
function resolveAppLinkScheme(): string {
  const configured = (process.env.APP_LINK_SCHEME || "").trim().toLowerCase();
  if (configured) return configured;

  const projectId = (process.env.GCLOUD_PROJECT || "").trim();
  if (projectId === "adfoot-staging") return "adfoot-staging";

  return DEFAULT_APP_LINK_SCHEME;
}

function resolveAndroidDownloadUrl(): string {
  const configured = (process.env.ANDROID_APP_DOWNLOAD_URL || "").trim();
  const baseUrl = resolveRequestBaseUrl();

  if (configured.startsWith("https://")) {
    return configured;
  }

  const path = configured.startsWith("/") ?
    configured :
    DEFAULT_ANDROID_DOWNLOAD_PATH;
  return new URL(path, `${baseUrl}/`).toString();
}

function buildAndroidIntentUrl(
  canonicalUrl: string,
  fallbackUrl: string
): string {
  const target = new URL(canonicalUrl);
  const packageName = resolveAndroidPackageName();
  const pathAndQuery = `${target.pathname}${target.search}`;
  return `intent://${target.host}${pathAndQuery}#Intent;scheme=https;package=${packageName};S.browser_fallback_url=${encodeURIComponent(fallbackUrl)};end`;
}

/**
 * Loads a video and its subject, applying the public audience rule.
 *
 * Shared by the page and the card so the two can never answer differently:
 * a preview image is a frame of the video, and must be refused in exactly
 * the cases the video itself is.
 *
 * @param {string} videoId Video document id.
 * @return {Promise<Record<string, unknown>[] | null>} `[video, owner]`, or null.
 */
async function loadPublicVideo(
  videoId: string,
): Promise<[Record<string, unknown>, Record<string, unknown>] | null> {
  const snap = await db.collection("videos").doc(videoId).get();
  const data = snap.data() as Record<string, unknown> | undefined;
  if (!snap.exists || !data || getString(data, "status") !== "ready") {
    return null;
  }
  // This route is anonymous and uses Admin SDK, which bypasses all rules.
  // Check the current owner as well as the materialized feed audience.
  const ownerUid = videoSubjectUid(data);
  if (!ownerUid || data.publicFeedVisible !== true) return null;
  const owner = (await db.collection("users").doc(ownerUid).get()).data();
  if (!owner || !publicVideoAudience(owner, data)) return null;
  return [data, owner as Record<string, unknown>];
}

async function buildViewModel(
  videoId: string,
  canonicalUrl: string,
  androidDownloadUrl: string
): Promise<VideoShareViewModel | null> {
  const loaded = await loadPublicVideo(videoId);
  if (!loaded) return null;
  const [data, owner] = loaded;

  const videoUrl = resolveVideoUrl(data);
  const playbackUrls = resolvePlaybackUrls(data);
  const caption = getFirstString(
    data,
    ["caption", "captionText", "legend", "legende"]
  );
  const description = getFirstString(data, ["description", "songName", "title"]);
  const thumbnailUrl = getFirstString(data, ["thumbnail", "thumbnailUrl"]);
  const author = {
    name: getFirstString(owner, ["displayName", "nom", "nomClub"]),
    role: getString(owner, "role"),
  };
  const primaryText = caption || description;
  const title = primaryText ?
    `${truncate(primaryText, 72)} | Adfoot` :
    author.name ?
      `Vidéo de ${author.name} sur Adfoot` :
      "Vidéo Adfoot";
  const shareDescription = primaryText ?
    truncate(primaryText, 155) :
    "Regarde cette vidéo de talent football sur Adfoot.";

  const stayOnWebUrl = `${canonicalUrl}?${STAY_ON_WEB_PARAM}=1`;

  return {
    id: videoId,
    canonicalUrl,
    title,
    description: shareDescription,
    caption: primaryText,
    videoUrl: isHttpUrl(videoUrl) ? videoUrl : "",
    // The master stays in the list as the last resort, for a document whose
    // `sources` array is missing or unusable but whose `videoUrl` is fine.
    playbackUrls: playbackUrls.length ?
      playbackUrls :
      isHttpUrl(videoUrl) ? [videoUrl] : [],
    thumbnailUrl: isHttpUrl(thumbnailUrl) ? thumbnailUrl : "",
    socialCardUrl: resolveSocialCardUrl(videoId),
    authorName: author.name,
    authorRole: author.role,
    androidIntentUrl: buildAndroidIntentUrl(canonicalUrl, stayOnWebUrl),
    androidDownloadUrl,
    appSchemeUrl: `${resolveAppLinkScheme()}://v/${encodeURIComponent(videoId)}`,
    stayOnWebUrl,
  };
}

function renderNotFoundPage(): string {
  const title = "Vidéo introuvable | Adfoot";
  return `<!doctype html>
<html lang="fr">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>${title}</title>
  <meta name="robots" content="noindex">
  <style>${baseStyles()}</style>
</head>
<body>
  <main class="page page--center">
    <section class="empty">
      <p class="eyebrow">Adfoot</p>
      <h1>Vidéo indisponible</h1>
      <p>Cette vidéo n’est plus disponible ou n’est pas encore prête.</p>
      <a class="button" href="/">Aller sur Adfoot</a>
    </section>
  </main>
</body>
</html>`;
}

/**
 * The one-shot attempt to hand this link to the installed app.
 *
 * Why the page has to do this at all: a verified App Link or Universal Link
 * is resolved by the OS when a *browser* is asked to open the URL. The URL a
 * recruiter actually taps is almost never opened by a browser -- WhatsApp,
 * Facebook, Instagram and Messenger each load it inside their own webview,
 * which keeps the navigation to itself. From in there, domain verification
 * is never consulted, and on iOS a Universal Link pointing back at the
 * domain currently being served is ignored by design. So the page is the
 * last place that can still reach the app, and it does it by scheme:
 * `adfoot://v/<id>` is resolved by name, not by domain, which is the one
 * thing a webview will pass to the OS.
 *
 * Guarded three ways, because an auto-redirect that misfires is worse than
 * none at all:
 *
 *  * never for a crawler -- a preview fetch must render meta tags, not run
 *    a redirect, and bots are detected by the absence of a touch screen as
 *    much as by user agent;
 *  * once per page, recorded in `sessionStorage`, so bouncing off a failed
 *    launch and coming back does not loop;
 *  * never when `?web=1` is present, which is both the fallback URL the
 *    attempt itself uses and the escape hatch for a viewer who wants the
 *    web player.
 *
 * If the app is not installed nothing happens at all: an unhandled scheme is
 * a no-op in every mobile browser, the page stays exactly where it is, and
 * the buttons below are still there.
 *
 * @param {VideoShareViewModel} view The rendered video.
 * @return {string} Inline script source.
 */
function handoffScript(view: VideoShareViewModel): string {
  return `(function(){
  try{
    var canonical=${scriptStringEscape(view.canonicalUrl)};
    var scheme=${scriptStringEscape(view.appSchemeUrl)};
    var intentUrl=${scriptStringEscape(view.androidIntentUrl)};
    var open=document.getElementById('open-app');
    var ua=navigator.userAgent||'';
    var isAndroid=/Android/i.test(ua);
    var isIOS=/iPad|iPhone|iPod/i.test(ua)||(/Macintosh/.test(ua)&&navigator.maxTouchPoints>1);
    if(!isAndroid&&!isIOS){
      // Desktop: there is no Adfoot to open. Leaving the button visible
      // offers something that cannot happen; the install links below are
      // the honest answer there.
      if(open){open.style.display='none';}
      return;
    }
    var target=isAndroid?intentUrl:scheme;
    if(open){open.setAttribute('href',target);}
    var params=new URLSearchParams(window.location.search);
    if(params.get('${STAY_ON_WEB_PARAM}'))return;
    var key='adfoot-handoff:'+canonical;
    if(sessionStorage.getItem(key))return;
    sessionStorage.setItem(key,'1');
    window.location.href=target;
  }catch(e){/* the page works without this */}
})();`;
}

function renderVideoPage(view: VideoShareViewModel): string {
  const title = htmlEscape(view.title);
  const description = htmlEscape(view.description);
  const canonicalUrl = htmlEscape(view.canonicalUrl);
  const socialCardUrl = htmlEscape(view.socialCardUrl);
  const videoMeta = view.videoUrl ?
    `<meta property="og:video" content="${htmlEscape(view.videoUrl)}">
  <meta property="og:video:secure_url" content="${htmlEscape(view.videoUrl)}">
  <meta property="og:video:type" content="video/mp4">` :
    "";
  const posterAttr = view.thumbnailUrl ?
    ` poster="${htmlEscape(view.thumbnailUrl)}"` :
    "";
  // Lightest source first: the browser picks the first it can play, so a
  // video with a 480p companion streams that instead of the 1080p master.
  const sourceMarkup = view.playbackUrls
    .map(
      (url) => `<source src="${htmlEscape(url)}" type="video/mp4">`,
    )
    .join("");
  const videoMarkup = view.playbackUrls.length ?
    `<video class="player" controls playsinline preload="metadata"${posterAttr}>${sourceMarkup}</video>` :
    "<div class=\"player player--empty\">Lecture indisponible</div>";
  const author = view.authorName ? htmlEscape(view.authorName) : "Adfoot";
  const role = view.authorRole ? htmlEscape(view.authorRole) : "Talent";
  const caption = view.caption ?
    htmlEscape(view.caption) :
    "Regarde cette vidéo sur Adfoot.";
  const androidDownloadUrl = htmlEscape(view.androidDownloadUrl);

  return `<!doctype html>
<html lang="fr">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>${title}</title>
  <meta name="description" content="${description}">
  <link rel="canonical" href="${canonicalUrl}">
  <!--
    Shareable, not indexable.

    This page carries a named young player, their role and their video, and it
    is reachable without signing in. That is what makes a shared link work, and
    it is exactly what must not end up in a search index: a minor's footage
    sitting in Google results, permanently, is not something a federation, an
    agent or a parent will accept from a platform that means to be the
    professional route into the game.

    "noindex" keeps the link fully functional — anyone the player sends it to
    can open it, and og:* below still renders a rich preview in a chat app,
    because social crawlers read the meta tags rather than the index.
    "noarchive" stops cached copies outliving a deletion.
  -->
  <meta name="robots" content="noindex, noarchive">
  <meta property="og:type" content="video.other">
  <meta property="og:site_name" content="Adfoot">
  <meta property="og:title" content="${title}">
  <meta property="og:description" content="${description}">
  <meta property="og:url" content="${canonicalUrl}">
  <meta property="og:locale" content="fr_FR">
  ${new URL(view.canonicalUrl).origin === DEFAULT_SHARE_BASE_URL ?
    `<meta name="apple-itunes-app" content="app-id=${IOS_APP_ID}, app-argument=${canonicalUrl}">` : ""}
  <!--
    The preview image is rendered for this purpose, not reused from the
    upload. The still stored on the document comes off the phone at 512 px
    and quality 50; Facebook's scraper — the one WhatsApp, Messenger and
    Instagram all share — only renders the large card above 600x315 and asks
    for 1200x630, so that still was being shown as a postage stamp next to a
    bare URL. Most clips here are also shot portrait, which a 1.91:1 card can
    only crop to a sliver. /card.jpg answers both: see social_card.ts.

    Width and height are declared so a crawler can lay the card out before it
    has finished downloading the image.
  -->
  <meta property="og:image" content="${socialCardUrl}">
  <meta property="og:image:secure_url" content="${socialCardUrl}">
  <meta property="og:image:type" content="image/jpeg">
  <meta property="og:image:width" content="${SOCIAL_CARD_WIDTH}">
  <meta property="og:image:height" content="${SOCIAL_CARD_HEIGHT}">
  <meta property="og:image:alt" content="${description}">
  ${videoMeta}
  <meta name="twitter:card" content="summary_large_image">
  <meta name="twitter:title" content="${title}">
  <meta name="twitter:description" content="${description}">
  <meta name="twitter:image" content="${socialCardUrl}">
  <meta name="theme-color" content="#2ED573">
  <link rel="icon" href="/favicon.ico">
  <style>${baseStyles()}</style>
</head>
<body>
  <main class="page">
    <section class="watch">
      <div class="media">
        ${videoMarkup}
      </div>
      <aside class="details">
        <p class="eyebrow">Adfoot</p>
        <h1>Vidéo de talent</h1>
        <p class="caption">${caption}</p>
        <div class="author">
          <span>${author}</span>
          <small>${role}</small>
        </div>
        <div class="actions">
          <a class="button" id="open-app" href="${htmlEscape(view.androidIntentUrl)}">Ouvrir dans l’application Adfoot</a>
          <a class="button button--secondary" href="${androidDownloadUrl}">Installer sur Android</a>
          <a class="button button--secondary" href="${IOS_APP_STORE_URL}">Installer sur iPhone</a>
        </div>
        <p class="hint">Adfoot déjà installée ? Le bouton ci-dessus ouvre la vidéo dans l’application. Sinon, installez-la et revenez sur ce lien.</p>
      </aside>
    </section>
  </main>
  <script>${handoffScript(view)}</script>
</body>
</html>`;
}

function baseStyles(): string {
  return `
    :root { color-scheme: dark; --brand: #2ed573; --bg: #0e1114; --panel: #171d22; --text: #f4f7f5; --muted: #aab4b0; }
    * { box-sizing: border-box; }
    body { margin: 0; font-family: Inter, ui-sans-serif, system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; background: var(--bg); color: var(--text); }
    .page { min-height: 100vh; display: grid; place-items: center; padding: 24px; }
    .page--center { text-align: center; }
    .watch { width: min(1120px, 100%); display: grid; grid-template-columns: minmax(280px, 420px) minmax(280px, 1fr); gap: 28px; align-items: center; }
    .media { aspect-ratio: 9 / 16; max-height: min(82vh, 760px); background: #050607; border-radius: 8px; overflow: hidden; box-shadow: 0 20px 70px rgba(0,0,0,.45); }
    .player { display: block; width: 100%; height: 100%; object-fit: contain; background: #050607; }
    .player--empty { display: grid; place-items: center; color: var(--muted); }
    .details, .empty { max-width: 560px; }
    .eyebrow { margin: 0 0 12px; color: var(--brand); font-weight: 800; letter-spacing: .08em; text-transform: uppercase; font-size: 12px; }
    h1 { margin: 0 0 16px; font-size: clamp(32px, 6vw, 64px); line-height: .95; letter-spacing: 0; }
    .caption, .empty p { margin: 0 0 22px; color: var(--muted); font-size: clamp(16px, 2vw, 20px); line-height: 1.5; }
    .author { display: flex; flex-direction: column; gap: 3px; margin-bottom: 28px; color: var(--text); font-weight: 800; }
    .author small { color: var(--muted); font-weight: 700; text-transform: capitalize; }
    .actions { display: flex; flex-wrap: wrap; gap: 12px; align-items: center; margin-bottom: 14px; }
    .button { display: inline-flex; align-items: center; justify-content: center; min-height: 48px; padding: 0 22px; border-radius: 8px; background: var(--brand); color: #061009; font-weight: 900; text-decoration: none; }
    .button--secondary { background: transparent; color: var(--text); border: 1px solid rgba(244,247,245,.28); }
    .hint { margin: 0; color: var(--muted); font-size: 14px; line-height: 1.45; }
    @media (max-width: 760px) { .page { padding: 0; place-items: stretch; } .watch { min-height: 100vh; grid-template-columns: 1fr; gap: 0; } .media { width: 100%; max-height: 68vh; border-radius: 0; box-shadow: none; } .details { padding: 22px; } h1 { font-size: 34px; } }
  `;
}

function sendHtml(
  response: Response,
  statusCode: number,
  html: string,
  cacheControl: string,
  headOnly: boolean
): void {
  response.status(statusCode).set({
    "Content-Type": "text/html; charset=utf-8",
    "Cache-Control": cacheControl,
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    // Belt and braces alongside the <meta name="robots"> in the page head: a
    // crawler that never parses the body — or fetches with HEAD, which sends
    // no body at all — still sees the directive.
    "X-Robots-Tag": "noindex, noarchive",
  });

  if (headOnly) {
    response.end();
    return;
  }

  response.send(html);
}

/**
 * Serves `/v/{id}/card.jpg`.
 *
 * Rendered on first request and kept in Storage afterwards, so the cost is
 * paid once per video rather than once per forwarded message. The audience
 * check is the same one the page runs -- a preview image is a frame of the
 * video, and has to disappear whenever the video does.
 *
 * @param {Response} response Outgoing response.
 * @param {string} videoId Video document id.
 * @param {boolean} headOnly Whether the request was a HEAD.
 * @return {Promise<void>} Resolves once the response is sent.
 */
async function sendSocialCard(
  response: Response,
  videoId: string,
  headOnly: boolean,
): Promise<void> {
  const loaded = await loadPublicVideo(videoId);
  if (!loaded) {
    response.status(404).set({
      "Cache-Control": "public, max-age=60",
      "X-Robots-Tag": "noindex, noarchive",
    }).end();
    return;
  }

  const bytes = await readSocialCardBytes(videoId, loaded[0]);
  if (!bytes) {
    // Nothing renderable. A crawler then falls back to the page's other
    // signals rather than showing a broken image.
    response.status(404).set({
      "Cache-Control": "public, max-age=60",
      "X-Robots-Tag": "noindex, noarchive",
    }).end();
    return;
  }

  response.status(200).set({
    "Content-Type": "image/jpeg",
    "Content-Length": String(bytes.length),
    // Immutable by construction: the card is a frame of a video whose frames
    // never change, and the only event that invalidates it -- the video being
    // deleted or revoked -- removes this object and fails the audience check
    // above.
    "Cache-Control": "public, max-age=31536000, immutable",
    "X-Content-Type-Options": "nosniff",
    "X-Robots-Tag": "noindex, noarchive",
  });

  if (headOnly) {
    response.end();
    return;
  }

  response.end(bytes);
}

export const videoSharePage = onRequest(
  {
    ...LOW_CPU_REGION_OPTIONS,
    invoker: "public",
    ingressSettings: "ALLOW_ALL",
  },
  async (request, response): Promise<void> => {
    if (request.method !== "GET" && request.method !== "HEAD") {
      response.status(405).set("Allow", "GET, HEAD").send("Method not allowed");
      return;
    }

    const headOnly = request.method === "HEAD";
    const route = parseSharePath(resolveRequestPath(request));
    if (!route || route.wantsCard) {
      // `/v/{id}/card.jpg` has its own function and its own hosting rewrite.
      // Reaching this one means the rewrite order changed; answering 404
      // rather than rendering a page keeps a broken route visible instead of
      // serving HTML where a crawler asked for an image.
      sendHtml(
        response,
        404,
        renderNotFoundPage(),
        "public, max-age=60",
        headOnly
      );
      return;
    }

    try {
      const view = await buildViewModel(
        route.videoId,
        resolveCanonicalUrl(route.videoId),
        resolveAndroidDownloadUrl()
      );
      if (!view) {
        sendHtml(
          response,
          404,
          renderNotFoundPage(),
          "public, max-age=60",
          headOnly
        );
        return;
      }

      sendHtml(
        response,
        200,
        renderVideoPage(view),
        "private, no-store",
        headOnly
      );
    } catch (error) {
      logger.error("video share page failed", {videoId: route.videoId, error});
      sendHtml(response, 500, renderNotFoundPage(), "no-store", headOnly);
    }
  }
);

/**
 * Serves `/v/{id}/card.jpg`, the rendered social preview.
 *
 * A function of its own, not a branch of the page, because the two have
 * opposite resource profiles. Rendering a card decodes a video frame and
 * composes a 1200x630 JPEG; on the `gcf_gen1` CPU profile the page is
 * deliberately pinned to, that takes long enough for a crawler to give up on
 * the image. The page keeps its small, cheap instance and this one is sized
 * for the work it actually does -- which happens once per video, not once
 * per forwarded message, because the result is kept in Storage.
 */
export const videoShareCard = onRequest(
  {
    region: "europe-west1",
    invoker: "public",
    ingressSettings: "ALLOW_ALL",
    memory: "1GiB",
    cpu: 1,
    timeoutSeconds: 120,
    // One render per video, ever. A ceiling keeps a burst of first-time
    // shares from opening an unbounded number of encoder instances.
    maxInstances: 5,
  },
  async (request, response): Promise<void> => {
    if (request.method !== "GET" && request.method !== "HEAD") {
      response.status(405).set("Allow", "GET, HEAD").send("Method not allowed");
      return;
    }

    const headOnly = request.method === "HEAD";
    const route = parseSharePath(resolveRequestPath(request));
    if (!route) {
      response.status(404).set("Cache-Control", "public, max-age=60").end();
      return;
    }

    try {
      await sendSocialCard(response, route.videoId, headOnly);
    } catch (error) {
      logger.error("video share card failed", {videoId: route.videoId, error});
      response.status(500).set("Cache-Control", "no-store").end();
    }
  }
);
