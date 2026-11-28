/* eslint-disable linebreak-style */
/* eslint-disable require-jsdoc */

import {randomBytes} from "crypto";
import type {ActionCodeSettings} from "firebase-admin/auth";
import {HttpsError} from "firebase-functions/v2/https";
import {auth, db} from "./firebase";
import {
  LOW_CPU_CALLABLE_OPTIONS,
  LOW_CPU_REGION_OPTIONS,
} from "./function_runtime";
import {resolveCallableAuth} from "./callable_auth";

const REGION = "europe-west1";
const MANAGED_ROLE_LIST = ["club", "recruteur", "agent"] as const;
const ADMIN_PROVISIONED_ROLE_LIST = [
  "joueur",
  "fan",
  ...MANAGED_ROLE_LIST,
] as const;
const MANAGED_ROLES = new Set<string>(MANAGED_ROLE_LIST);
const ADMIN_PROVISIONED_ROLES = new Set<string>(ADMIN_PROVISIONED_ROLE_LIST);

type AdminCallableRequestLike = {
  auth?: {uid?: string; token?: Record<string, unknown> | null} | null;
  rawRequest?: {
    headers?: Record<string, string | string[] | undefined>;
  } | null;
};

function getString(data: unknown, key: string): string {
  if (typeof data !== "object" || data === null) return "";
  const value = (data as Record<string, unknown>)[key];
  return typeof value === "string" ? value.trim() : "";
}

function getOptionalString(data: unknown, key: string): string | null {
  const value = getString(data, key);
  return value || null;
}

/**
 * Un identifiant de document plausible : non vide, dans la limite Firestore,
 * sans segment de chemin. Partage par tout callable qui prend un id de
 * document en entree brute, pour que l'ecart ne se reecrive pas a la main a
 * chaque nouveau site.
 * @param {string | null | undefined} value Identifiant brut fourni par
 * l'appelant.
 * @return {boolean} Si la valeur est un identifiant de document
 * exploitable.
 */
function isSafeDocumentId(
  value: string | null | undefined,
): value is string {
  return typeof value === "string" && value.length > 0 &&
    value.length <= 128 && !value.includes("/");
}

// La convention `blocks/{A_B}` est a double sens : un blocage peut avoir ete
// enregistre dans n'importe quel ordre, donc toute lecture doit verifier les
// deux documents.
async function isBlockedPair(uidA: string, uidB: string): Promise<boolean> {
  if (uidA === uidB) return false;
  const [forward, reverse] = await Promise.all([
    db.collection("blocks").doc(`${uidA}_${uidB}`).get(),
    db.collection("blocks").doc(`${uidB}_${uidA}`).get(),
  ]);
  return forward.exists || reverse.exists;
}

function getPlainObject(
  data: unknown,
  key: string,
): Record<string, unknown> | null {
  if (typeof data !== "object" || data === null) return null;
  const value = (data as Record<string, unknown>)[key];
  if (
    typeof value === "object" &&
    value !== null &&
    !Array.isArray(value)
  ) {
    return {...(value as Record<string, unknown>)};
  }
  return null;
}

function normalizeRole(role: string): string {
  return role.trim().toLowerCase();
}

function isManagedRole(role: string): boolean {
  return MANAGED_ROLES.has(normalizeRole(role));
}

function isAdminProvisionedRole(role: string): boolean {
  return ADMIN_PROVISIONED_ROLES.has(normalizeRole(role));
}

function assertManagedRole(role: string): string {
  const normalized = normalizeRole(role);
  if (!isManagedRole(normalized)) {
    throw new HttpsError(
      "invalid-argument",
      "Le role doit etre club, recruteur ou agent.",
    );
  }
  return normalized;
}

function assertAdminProvisionedRole(role: string): string {
  const normalized = normalizeRole(role);
  if (!isAdminProvisionedRole(normalized)) {
    throw new HttpsError(
      "invalid-argument",
      "Le role doit etre joueur, fan, club, recruteur ou agent.",
    );
  }
  return normalized;
}

function isPrivilegedClaims(
  token: Record<string, unknown> | null | undefined,
): boolean {
  if (!token) return false;
  return token["admin"] === true ||
    token["platformAdmin"] === true ||
    token["superAdmin"] === true;
}

async function assertAdminCaller(
  request: AdminCallableRequestLike,
): Promise<string> {
  const {uid, token} = await resolveCallableAuth(request);
  // Gate is the signed custom claim only. The Firestore `role` field is
  // operator-editable (console, script, or a bad merge) and must never be
  // sufficient on its own to unlock admin callables — see
  // docs/shared-backend-contract.md. scripts/create_admin_account.mjs
  // always sets the claim alongside `role`, so this doesn't change how
  // admins are provisioned, only what's checked at call time.
  if (!isPrivilegedClaims(token)) {
    throw new HttpsError(
      "permission-denied",
      "Action reservee a l administration.",
    );
  }

  return uid;
}

function isUserNotFound(error: unknown): boolean {
  const code =
    typeof error === "object" &&
      error !== null &&
      "code" in error &&
      typeof (error as {code?: unknown}).code === "string" ?
      (error as {code: string}).code :
      "";

  return code === "auth/user-not-found";
}

function buildTemporaryPassword(): string {
  return `${randomBytes(12).toString("base64url")}Aa1!`;
}

function normalizeEmailLinkHost(rawHost: string): string {
  const trimmed = rawHost.trim().toLowerCase();
  if (!trimmed) {
    return "";
  }

  return trimmed
    .replace(/^https?:\/\//, "")
    .replace(/\/.*$/, "");
}

function getEmailLinkHost(): string {
  return normalizeEmailLinkHost(
    process.env.EMAIL_LINK_CUSTOM_HOST || "",
  );
}

function buildEmailActionUrl(
  path: "/account/verify" | "/account/reset",
): string | null {
  const host = getEmailLinkHost();
  if (!host) {
    return null;
  }

  return `https://${host}${path}`;
}

function buildEmailActionCodeSettings(
  path: "/account/verify" | "/account/reset",
): ActionCodeSettings | undefined {
  const url = buildEmailActionUrl(path);
  if (!url) {
    return undefined;
  }

  return {
    url,
    handleCodeInApp: false,
  };
}

function buildEmailVerificationActionCodeSettings():
ActionCodeSettings | undefined {
  return buildEmailActionCodeSettings("/account/verify");
}

function buildPasswordResetActionCodeSettings():
ActionCodeSettings | undefined {
  return buildEmailActionCodeSettings("/account/reset");
}

function localizeAuthActionLink(
  link: string,
  languageCode = "fr",
): string {
  if (!link) {
    return link;
  }

  try {
    const parsed = new URL(link);
    if (!parsed.searchParams.has("lang")) {
      parsed.searchParams.set("lang", languageCode);
    }
    return parsed.toString();
  } catch (_) {
    return link;
  }
}

function buildHostedAuthActionLink(
  firebaseActionLink: string,
  path: "/account/verify" | "/account/reset",
  languageCode = "fr",
): string {
  const host = getEmailLinkHost();
  if (!host) {
    return localizeAuthActionLink(firebaseActionLink, languageCode);
  }

  try {
    const source = new URL(firebaseActionLink);
    const target = new URL(`https://${host}${path}`);
    for (const key of ["mode", "oobCode", "apiKey"]) {
      const value = source.searchParams.get(key);
      if (value) {
        target.searchParams.set(key, value);
      }
    }
    target.searchParams.set("lang", languageCode);
    return target.toString();
  } catch (_) {
    return localizeAuthActionLink(firebaseActionLink, languageCode);
  }
}

// Firebase Auth refuses to mint an action link whose continueUrl points at a
// domain missing from Authentication > Settings > Authorized domains. The
// Admin SDK reports that as a plain FirebaseAuthError, which escaped both
// callables uncaught and reached the admin portal as a bare "INTERNAL" —
// production logs for adfoot-production show
// `auth/unauthorized-continue-uri: Domain not allowlisted by project` while
// the operator only ever saw "erreur interne". Since account creation is the
// single entry point to the whole platform (there is no self-signup), that
// unreadable error blocks onboarding entirely.
const UNAUTHORIZED_CONTINUE_URI_CODES = new Set([
  "auth/unauthorized-continue-uri",
  "auth/invalid-continue-uri",
  "auth/missing-continue-uri",
]);

function authErrorCode(error: unknown): string {
  if (!error || typeof error !== "object") {
    return "";
  }
  const candidate = error as {
    errorInfo?: {code?: unknown};
    code?: unknown;
  };
  const nested = candidate.errorInfo?.code;
  if (typeof nested === "string") {
    return nested;
  }
  return typeof candidate.code === "string" ? candidate.code : "";
}

// Identity Toolkit rate-limits how often an action link may be minted for
// the same address, and it does not say so in the error code: it surfaces as
// a generic `auth/internal-error` whose raw server response carries
// TOO_MANY_ATTEMPTS_TRY_LATER. Two clicks on "Renvoyer l'invitation" are
// enough to reach it -- production logs for adfoot-production show it at
// 2026-08-27 19:52, while the operator saw only "Internal error" and had no
// way to know that waiting was the whole fix.
function isActionLinkRateLimited(error: unknown): boolean {
  if (authErrorCode(error) === "auth/too-many-requests") {
    return true;
  }

  if (!error || typeof error !== "object") {
    return false;
  }

  const candidate = error as {
    message?: unknown;
    errorInfo?: {message?: unknown};
  };
  const message = `${String(candidate.message ?? "")} ` +
    `${String(candidate.errorInfo?.message ?? "")}`;

  return message.includes("TOO_MANY_ATTEMPTS_TRY_LATER");
}

function assertActionLinkDomainAllowed(error: unknown): never {
  if (UNAUTHORIZED_CONTINUE_URI_CODES.has(authErrorCode(error))) {
    const host = getEmailLinkHost() || "(EMAIL_LINK_CUSTOM_HOST non defini)";
    throw new HttpsError(
      "failed-precondition",
      `Le domaine ${host} n'est pas autorise dans Firebase Authentication. ` +
        "Ajoutez-le dans Authentication > Settings > Authorized domains du " +
        "projet, puis relancez l'operation.",
      {reason: "unauthorized_continue_uri", host},
    );
  }

  if (isActionLinkRateLimited(error)) {
    throw new HttpsError(
      "resource-exhausted",
      "Trop de liens ont ete demandes pour cette adresse. Firebase " +
        "Authentication bloque temporairement l'operation. Patientez " +
        "quelques minutes avant de reessayer : le compte est intact et le " +
        "dernier lien envoye reste valable.",
      {reason: "too_many_attempts"},
    );
  }

  // Anything else still fails, but it names the code instead of reaching the
  // portal as a bare "Internal error" an operator can do nothing with.
  const code = authErrorCode(error);
  if (code) {
    throw new HttpsError(
      "internal",
      `Firebase Authentication a refuse de generer le lien (${code}). ` +
        "Le detail est dans les journaux de la Function.",
      {reason: "action_link_failed", code},
    );
  }

  throw error;
}

/**
 * Password-setup link on the hosted /account/reset page.
 *
 * @param {string} email Address the link is minted for.
 * @return {Promise<string>} Hosted action link.
 */
async function generateHostedPasswordResetLink(
  email: string,
): Promise<string> {
  try {
    return buildHostedAuthActionLink(
      await auth.generatePasswordResetLink(
        email,
        buildPasswordResetActionCodeSettings(),
      ),
      "/account/reset",
    );
  } catch (error) {
    assertActionLinkDomainAllowed(error);
  }
}

/**
 * Email-verification link on the hosted /account/verify page.
 *
 * @param {string} email Address the link is minted for.
 * @return {Promise<string>} Hosted action link.
 */
async function generateHostedEmailVerificationLink(
  email: string,
): Promise<string> {
  try {
    return buildHostedAuthActionLink(
      await auth.generateEmailVerificationLink(
        email,
        buildEmailVerificationActionCodeSettings(),
      ),
      "/account/verify",
    );
  } catch (error) {
    assertActionLinkDomainAllowed(error);
  }
}

function cloneCallableValue(value: unknown): unknown {
  if (value === null) return null;

  switch (typeof value) {
  case "string":
    return value.trim();
  case "number":
  case "boolean":
    return value;
  default:
    break;
  }

  if (Array.isArray(value)) {
    return value
      .map((entry) => cloneCallableValue(entry))
      .filter((entry) => entry !== undefined);
  }

  if (
    typeof value === "object" &&
    value !== null &&
    Object.prototype.toString.call(value) === "[object Object]"
  ) {
    const out: Record<string, unknown> = {};
    for (const [key, entry] of Object.entries(value)) {
      const cloned = cloneCallableValue(entry);
      if (cloned !== undefined) {
        out[key] = cloned;
      }
    }
    return out;
  }

  return undefined;
}

function cloneCallableRecord(
  value: Record<string, unknown>,
): Record<string, unknown> {
  const cloned = cloneCallableValue(value);
  if (
    typeof cloned === "object" &&
    cloned !== null &&
    !Array.isArray(cloned)
  ) {
    return cloned as Record<string, unknown>;
  }
  return {};
}

// phone/email/authDisabledReason live here instead of on users/{uid} so a
// third party can no longer read them just by having an active account
// (see firestore.rules). Admin SDK writes bypass rules entirely, so this
// is purely a path helper, not a permissions boundary.
function privateContactRef(
  uid: string,
): FirebaseFirestore.DocumentReference {
  return db.collection("users").doc(uid).collection("private").doc("contact");
}

// Internal admin commentary on a profile review — never shown to the user
// it's about (see firestore.rules: adminNotes is admin-read-only).
function privateAdminNotesRef(
  uid: string,
): FirebaseFirestore.DocumentReference {
  return db.collection("users").doc(uid).collection("private").doc(
    "adminNotes",
  );
}

function privateGuardianConsentRef(
  uid: string,
): FirebaseFirestore.DocumentReference {
  return db.collection("users").doc(uid).collection("private").doc(
    "guardianConsent",
  );
}

export {
  ADMIN_PROVISIONED_ROLE_LIST,
  ADMIN_PROVISIONED_ROLES,
  LOW_CPU_CALLABLE_OPTIONS,
  LOW_CPU_REGION_OPTIONS,
  REGION,
  MANAGED_ROLE_LIST,
  MANAGED_ROLES,
  assertAdminCaller,
  assertAdminProvisionedRole,
  assertManagedRole,
  buildEmailVerificationActionCodeSettings,
  buildHostedAuthActionLink,
  buildPasswordResetActionCodeSettings,
  generateHostedEmailVerificationLink,
  generateHostedPasswordResetLink,
  buildTemporaryPassword,
  cloneCallableRecord,
  getOptionalString,
  getPlainObject,
  getString,
  isBlockedPair,
  isSafeDocumentId,
  isAdminProvisionedRole,
  isManagedRole,
  isPrivilegedClaims,
  isUserNotFound,
  localizeAuthActionLink,
  normalizeRole,
  privateAdminNotesRef,
  privateGuardianConsentRef,
  privateContactRef,
};
