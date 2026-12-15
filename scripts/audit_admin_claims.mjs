#!/usr/bin/env node

// Read-only, bidirectional audit. Output contains aggregate counts only.
import {adminKeys, compareAdminClaims} from './admin-claim-consistency.mjs';
import fs from "node:fs";
import path from "node:path";
import process from "node:process";

import {cert, getApps, initializeApp} from "firebase-admin/app";
import {getAuth} from "firebase-admin/auth";
import {getFirestore} from "firebase-admin/firestore";


const HELP_TEXT = `Usage:
  node scripts/audit_admin_claims.mjs --service-account /path/to/sa.json

Options:
  --service-account <path>   Chemin absolu vers un JSON service account
  --help                     Affiche cette aide

Env supportes:
  FIREBASE_SERVICE_ACCOUNT_KEY_PATH
  GOOGLE_APPLICATION_CREDENTIALS
`;

function parseArgs(argv) {
  const options = {};
  for (let index = 0; index < argv.length; index += 1) {
    const current = argv[index];
    if (!current.startsWith("--")) {
      throw new Error(`Argument inattendu: ${current}`);
    }
    const key = current.slice(2);
    if (key === "help") {
      options[key] = true;
      continue;
    }
    if (key !== "service-account") throw new Error("Option inconnue");
    const next = argv[index + 1];
    if (!next || next.startsWith("--")) {
      throw new Error(`La valeur de --${key} est manquante.`);
    }
    options[key] = next;
    index += 1;
  }
  return options;
}

function resolveServiceAccountPath(options) {
  const candidate =
    options["service-account"] ||
    process.env.FIREBASE_SERVICE_ACCOUNT_KEY_PATH ||
    process.env.GOOGLE_APPLICATION_CREDENTIALS;

  if (!candidate) {
    throw new Error(
      "Aucun service account fourni. Renseigne --service-account ou FIREBASE_SERVICE_ACCOUNT_KEY_PATH.",
    );
  }

  return path.resolve(candidate);
}

function loadServiceAccount(serviceAccountPath) {
  if (!fs.existsSync(serviceAccountPath)) {
    throw new Error(`Service account introuvable: ${serviceAccountPath}`);
  }

  const parsed = JSON.parse(fs.readFileSync(serviceAccountPath, "utf8"));

  if (
    !parsed ||
    typeof parsed !== "object" ||
    parsed.type !== "service_account" ||
    typeof parsed.project_id !== "string" ||
    typeof parsed.client_email !== "string" ||
    typeof parsed.private_key !== "string"
  ) {
    throw new Error(
      "Le fichier fourni n'est pas un service account valide. Champs attendus: type=service_account, project_id, client_email, private_key.",
    );
  }

  return parsed;
}

async function collectFirestoreAdminSignals(db) {
  const profiles = new Map();
  const users = db.collection("users");
  for (const [field, value] of [["role", "admin"], ...adminKeys.map(key => [key, true])]) {
    const page = await users.where(field, "==", value)
      .select("role", "authDisabled", "managedPlayerArchived", "accountErasurePending").get();
    for (const doc of page.docs) profiles.set(doc.id, doc.data());
  }
  return profiles;
}

async function main() {
  const options = parseArgs(process.argv.slice(2));

  if (options.help) {
    process.stdout.write(`${HELP_TEXT}\n`);
    return;
  }

  const serviceAccountPath = resolveServiceAccountPath(options);
  const serviceAccount = loadServiceAccount(serviceAccountPath);

  if (!getApps().length) {
    initializeApp({
      credential: cert(serviceAccount),
      projectId: serviceAccount.project_id,
    });
  }

  const auth = getAuth();
  const db = getFirestore();

  try {
    const profiles = await collectFirestoreAdminSignals(db);
    const result = await compareAdminClaims(profiles, (limit, token) => auth.listUsers(limit, token));
    console.log(JSON.stringify({projectId: serviceAccount.project_id, ...result}));
    if (Object.keys(result.issues).length) process.exitCode = 1;
  } finally {
    await db.terminate();
  }
}

main().catch(error => {
  console.error("Audit administrateur interrompu", error?.code ?? "configuration");
  process.exitCode = 1;
});
