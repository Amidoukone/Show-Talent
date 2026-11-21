/* eslint-disable linebreak-style */

/**
 * Le depot d'une piece de statut contractuel, son examen, sa destruction.
 *
 * Trois portes, et aucune ecriture cliente directe. Le joueur depose, Adfoot
 * examine, la purge detruit. Le champ `contractStatusProof` est refuse au
 * client par firestore.rules : laisser son titulaire ecrire « approved »
 * rendrait l'examen decoratif, et c'est l'examen qui fait toute la valeur du
 * statut publie.
 *
 * La decision de publication, elle, n'est pas ici : elle vit dans
 * contract_status_proof.ts, que la projection publique lit. Ce fichier ne
 * fait qu'ecrire des etats.
 */

import {HttpsError, onCall} from "firebase-functions/v2/https";
import {onSchedule} from "firebase-functions/v2/scheduler";
import * as logger from "firebase-functions/logger";
import {createHash} from "node:crypto";

import {db, fieldValue, storage} from "./firebase";
import {LOW_CPU_REGION_OPTIONS} from "./function_runtime";
import {
  LOW_CPU_CALLABLE_OPTIONS,
  assertAdminCaller,
  getString,
  normalizeRole,
} from "./admin_account_support";
import {resolveCallableAuth} from "./callable_auth";
import {
  CONTRACT_PROOF_FILE_NAME_PATTERN,
  CONTRACT_PROOF_FIELD,
  CONTRACT_PROOF_PURGE_COLLECTION,
  PROOF_STATUS,
  contractProofObjectPath,
  proofPurgeDate,
  readContractStatusProof,
  validateContractProofSubmission,
  validateContractProofVerdict,
} from "./contract_status_proof";
import {
  CONTRACT_STATUS_CODES_EXPECTING_END_DATE,
} from "./football_vocabulary";

/** Le seul role dont le statut contractuel veut dire quelque chose. */
const PLAYER_ROLE = "joueur";

/** Nombre de pieces traitees par passage de purge. */
const PURGE_BATCH_SIZE = 200;

/**
 * Convertit en date ce qu'un appelant ou un document fournit.
 *
 * @param {unknown} value Timestamp, Date, chaine ou nombre.
 * @return {Date|null} Date utilisable, ou null si illisible.
 */
function toDate(value: unknown): Date | null {
  if (value == null) return null;
  if (value instanceof Date) {
    return Number.isNaN(value.getTime()) ? null : value;
  }
  if (typeof (value as {toDate?: unknown}).toDate === "function") {
    const converted = (value as {toDate: () => Date}).toDate();
    return Number.isNaN(converted.getTime()) ? null : converted;
  }
  if (typeof value === "string" || typeof value === "number") {
    const parsed = new Date(value);
    return Number.isNaN(parsed.getTime()) ? null : parsed;
  }
  return null;
}

/**
 * One retention task per immutable file.
 * @param {string} uid Account owner.
 * @param {string} fileUrl Immutable file reference.
 * @return {FirebaseFirestore.DocumentReference} Retention task.
 */
function proofPurgeRef(uid: string, fileUrl: string) {
  const key = createHash("sha256").update(uid + "\0" + fileUrl)
    .digest("hex");
  return db.collection(CONTRACT_PROOF_PURGE_COLLECTION).doc(key);
}

/**
 * Schedule retention atomically with the submission or verdict.
 * @param {FirebaseFirestore.Transaction} tx Current transaction.
 * @param {string} uid Owner uid.
 * @param {string|null} fileUrl Immutable object reference.
 * @param {string} status Review status.
 * @param {string} reason Scheduling reason.
 * @param {Date} now Reference time.
 * @param {Date|null} retainedUntil Existing retention minimum.
 */
function enqueueProofPurge(
  tx: FirebaseFirestore.Transaction,
  uid: string,
  fileUrl: string | null,
  status: string,
  reason: string,
  now: Date,
  retainedUntil: Date | null = null,
): void {
  if (!fileUrl) return;
  const objectPath = contractProofObjectPath(
    fileUrl,
    uid,
    storage.bucket().name,
  );
  if (!objectPath) return;

  tx.set(proofPurgeRef(uid, fileUrl), {
    uid,
    fileUrl,
    objectPath,
    reason,
    purgeAfter: new Date(Math.max(
      proofPurgeDate(status, now).getTime(), retainedUntil?.getTime() ?? 0,
    )),
    createdAt: fieldValue.serverTimestamp(),
    purging: false,
  });
}

/** Track an upload independently of mobile submission.
 * @param {string} bucket Storage bucket.
 * @param {string} path Finalized object path.
 * @param {Date} created Creation time of this generation.
 * @param {boolean} apply Queue unsubmitted objects when true.
 */
export async function trackContractProofDraft(
  bucket: string, path: string, created: Date, apply = true,
) {
  const [root, uid, segment, name, ...rest] = path.split("/");
  if (root !== "identityDocuments" || !uid || segment !== "contractProofs" ||
      !CONTRACT_PROOF_FILE_NAME_PATTERN.test(name) || rest.length ||
      bucket !== storage.bucket().name) return "ignored";
  const fileUrl = `gs://${bucket}/${path}`;
  const ref = proofPurgeRef(uid, fileUrl);
  return db.runTransaction(async (tx) => {
    const user = await tx.get(db.collection("users").doc(uid));
    const task = await tx.get(ref);
    if (task.exists) return "tracked";
    if (readContractStatusProof(user.data()).fileUrl === fileUrl) {
      return "submitted";
    }
    const legacy = await tx.get(db.collection(CONTRACT_PROOF_PURGE_COLLECTION)
      .where("objectPath", "==", path).limit(1));
    if (!legacy.empty) return "tracked";
    if (apply) {
      tx.create(ref, {uid, fileUrl, objectPath: path, reason: "unsubmitted",
        purging: false,
        purgeAfter: new Date(created.getTime() + 7 * 86400000)});
    }
    return "unsubmitted";
  });
}

/**
 * Depose une piece justificative et la soumet a l'examen.
 *
 * Le fichier est deja dans l'espace prive du joueur quand ce callable est
 * appele : storage.rules a laisse l'ecriture, et son existence est verifiee
 * ici. Une reference vers un objet qui n'existe pas produirait une piece que
 * l'administration ouvrirait pour rien.
 *
 * L'examen precedent n'est pas efface tout de suite. Son fichier part dans la
 * file de destruction avec son propre terme : une piece approuvee a justifie
 * un statut publie, et la remplacer n'annule pas cette histoire.
 */
export const submitContractStatusProof = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const {uid} = await resolveCallableAuth(request);
    const {fileUrl} = validateContractProofSubmission(uid, request.data);

    const userRef = db.collection("users").doc(uid);
    const snapshot = await userRef.get();
    if (!snapshot.exists) {
      throw new HttpsError("permission-denied", "Compte introuvable.");
    }
    const userData = snapshot.data() ?? {};
    if (userData["authDisabled"] === true) {
      throw new HttpsError("permission-denied", "Compte inactif.");
    }
    if (normalizeRole(String(userData["role"] ?? "")) !== PLAYER_ROLE) {
      throw new HttpsError(
        "permission-denied",
        "Seul un joueur depose une piece de statut contractuel.",
      );
    }

    const objectPath = contractProofObjectPath(
      fileUrl,
      uid,
      storage.bucket().name,
    );
    if (!objectPath) {
      throw new HttpsError(
        "invalid-argument",
        "Cette reference ne designe pas une piece de votre espace prive.",
      );
    }
    const [exists] = await storage.bucket().file(objectPath).exists();
    if (!exists) {
      throw new HttpsError(
        "failed-precondition",
        "Le televersement de la piece ne s'est pas termine. Reessayez.",
      );
    }

    const now = new Date();
    const submittedStatus = await db.runTransaction(async (tx) => {
      const fresh = await tx.get(userRef);
      const purge = await tx.get(proofPurgeRef(uid, fileUrl));
      if (!fresh.exists || fresh.get("authDisabled") === true ||
      fresh.get("role") !== PLAYER_ROLE || purge.get("purging") === true) {
        throw new HttpsError("failed-precondition", "Depot indisponible.");
      }
      if (!(await storage.bucket().file(objectPath).exists())[0]) {
        throw new HttpsError("failed-precondition",
          "Pièce expirée. Déposez-la à nouveau.");
      }
      const previous = readContractStatusProof(fresh.data());
      if (previous.fileUrl === fileUrl) {
        return previous.status ?? PROOF_STATUS.pending;
      }
      const previousPurge = previous.fileUrl ? await tx.get(
        proofPurgeRef(uid, previous.fileUrl),
      ) : null;
      if (purge.exists && purge.get("reason") !== "unsubmitted") {
        throw new HttpsError("failed-precondition",
          "Deposez un nouveau fichier pour remplacer cette piece.");
      }
      // A purge that already claimed the expired object must finish; a new
      // submission cannot cancel its claim or renew the old retention task.
      if (previous.fileUrl && previous.fileUrl !== fileUrl &&
        previousPurge?.get("purging") !== true) {
        enqueueProofPurge(
          tx,
          uid,
          previous.fileUrl,
          previous.status ?? PROOF_STATUS.pending,
          "replaced",
          now,
          toDate(previousPurge?.get("purgeAfter")),
        );
      }

      // `update` et non `set({merge: true})` : la map est remplacee en entier.
      // Fusionnee, elle garderait le verdict precedent a cote du nouvel etat
      // « en attente », et le portail afficherait un examen inexistant.
      tx.delete(proofPurgeRef(uid, fileUrl));
      tx.update(userRef, {
        [CONTRACT_PROOF_FIELD]: {
          status: PROOF_STATUS.pending,
          fileUrl,
          submittedAt: fieldValue.serverTimestamp(),
        },
      });
      return PROOF_STATUS.pending;
    });

    logger.info("contract status proof submitted", {uid});
    return {status: submittedStatus};
  },
);

/**
 * Rend le verdict de l'administration sur une piece.
 *
 * Approuver enregistre le statut que la piece justifie, et la date de fin
 * quand ce statut en attend une. La projection publique republie alors le
 * statut du joueur, et seulement s'il est reste celui que l'examen a couvert.
 *
 * Ecarter une piece deja approuvee est la porte de retrait : la fiche perd
 * son statut au prochain passage de la synchronisation, sans que le compte ni
 * le dossier du joueur ne soient touches.
 */
export const reviewContractStatusProof = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const operatorUid = await assertAdminCaller(request);
    const uid = getString(request.data, "uid");
    if (!uid) {
      throw new HttpsError("invalid-argument", "uid est requis.");
    }

    const verdict = validateContractProofVerdict(request.data);
    // Clients of the pending queue predate these preconditions.
    const expectedStatus = request.data.expectedStatus ?? PROOF_STATUS.pending;
    const expectedRevision = request.data.expectedReviewRevision ?? 0;
    if (!Object.values(PROOF_STATUS).includes(expectedStatus) ||
        !Number.isSafeInteger(expectedRevision) || expectedRevision < 0) {
      throw new HttpsError("invalid-argument", "État de réexamen invalide.");
    }
    const expectedFileUrl = getString(request.data, "expectedFileUrl");
    if (!expectedFileUrl) {
      throw new HttpsError("failed-precondition",
        "Rechargez la piece avant de rendre le verdict.");
    }
    const path = contractProofObjectPath(
      expectedFileUrl, uid, storage.bucket().name,
    );
    const revokingApprovedDecision =
      verdict.status === PROOF_STATUS.rejected &&
      expectedStatus === PROOF_STATUS.approved;
    if (!path ||
      (!revokingApprovedDecision &&
        !(await storage.bucket().file(path).exists())[0])) {
      throw new HttpsError("failed-precondition", "Piece introuvable.");
    }
    const userRef = db.collection("users").doc(uid);
    await db.runTransaction(async (tx) => {
      const snapshot = await tx.get(userRef);
      const purge = await tx.get(proofPurgeRef(uid, expectedFileUrl));
      if (!snapshot.exists) {
        throw new HttpsError("not-found", "Compte introuvable.");
      }

      const userData = snapshot.data() ?? {};
      if (userData.role !== PLAYER_ROLE || userData.authDisabled === true) {
        throw new HttpsError("failed-precondition", "Compte joueur inactif.");
      }
      const current = readContractStatusProof(userData);
      if (current.fileUrl !== expectedFileUrl ||
        purge.get("purging") === true) {
        throw new HttpsError("failed-precondition",
          "La piece a change. Rechargez et examinez la nouvelle piece.");
      }
      if (!current.submitted || !current.fileUrl) {
        throw new HttpsError(
          "failed-precondition",
          "Ce joueur n'a depose aucune piece de statut contractuel.",
        );
      }

      const revision = userData[CONTRACT_PROOF_FIELD]?.reviewRevision ?? 0;
      if (current.status !== expectedStatus || revision !== expectedRevision) {
        throw new HttpsError("failed-precondition",
          "La décision a changé. Rechargez le dossier pour la réexaminer.");
      }
      const now = new Date();
      const record: Record<string, unknown> = {
        reviewRevision: revision + 1,
        status: verdict.status,
        fileUrl: current.fileUrl,
        submittedAt: userData[CONTRACT_PROOF_FIELD]?.submittedAt ??
        fieldValue.serverTimestamp(),
        reviewedAt: fieldValue.serverTimestamp(),
        reviewedBy: operatorUid,
      };
      if (verdict.note) record["reviewNote"] = verdict.note;

      if (verdict.status === PROOF_STATUS.approved) {
        record["approvedContractStatus"] = verdict.contractStatus;
        const expectsEnd: readonly string[] =
        CONTRACT_STATUS_CODES_EXPECTING_END_DATE;
        if (expectsEnd.includes(String(verdict.contractStatus))) {
          const supplied = toDate(
            (request.data as Record<string, unknown>)["contractEndDate"],
          );
          const stored = toDate(userData["contractEndDate"]);
          const endDate = supplied ?? stored;
          if (endDate == null) {
            throw new HttpsError(
              "invalid-argument",
              "Ce statut attend une date de fin de contrat.",
            );
          }
          record["approvedContractEndDate"] = endDate;
        }
      }

      tx.update(userRef, {[CONTRACT_PROOF_FIELD]: record});
      enqueueProofPurge(
        tx,
        uid,
        current.fileUrl,
        verdict.status,
        "reviewed",
        now,
        toDate(purge.get("purgeAfter")),
      );
    });

    logger.info("contract status proof reviewed", {
      uid,
      operatorUid,
      status: verdict.status,
    });
    return {
      success: true,
      code: `contract_status_proof_${verdict.status}`,
      message: verdict.status === PROOF_STATUS.approved ?
        "Justificatif approuvé." : "Justificatif refusé.",
      data: {uid, status: verdict.status},
      status: verdict.status,
    };
  },
);

/**
 * Detruit les pieces dont la conservation est echue.
 *
 * Vingt-quatre mois apres un examen favorable, quatre-vingt-dix jours apres
 * un refus ou un remplacement. Les termes vivent dans
 * contract_status_proof.ts avec la raison de chacun.
 *
 * Seul le fichier part. La trace de l'examen reste sur le document du joueur
 * -- qui a approuve, quand, quel statut -- parce que c'est elle qui justifie
 * ce que la fiche affiche, et qu'elle ne contient aucune piece.
 */
export const purgeExpiredContractProofs = onSchedule(
  {
    ...LOW_CPU_REGION_OPTIONS,
    schedule: "every 24 hours",
    timeZone: "UTC",
    memory: "256MiB",
  },
  async () => {
    const now = new Date();
    let scanned = 0;
    let purged = 0;
    let errors = 0;

    try {
      const due = await db.collection(CONTRACT_PROOF_PURGE_COLLECTION)
        .where("purgeAfter", "<=", now)
        .limit(PURGE_BATCH_SIZE)
        .get();
      scanned = due.docs.length;

      for (const doc of due.docs) {
        const objectPath = String(doc.get("objectPath") ?? "");
        try {
          const claimed = await db.runTransaction(async (tx) => {
            const current = await tx.get(doc.ref);
            const deadline = toDate(current.get("purgeAfter"));
            if (!current.exists || !deadline || deadline > now) return false;
            tx.update(doc.ref, {purging: true});
            return true;
          });
          if (!claimed) continue;
          if (objectPath) {
            await storage.bucket()
              .file(objectPath)
              .delete({ignoreNotFound: true});
          }
          await doc.ref.delete();
          purged += 1;
        } catch (error) {
          errors += 1;
          logger.error("contract proof purge failed", {
            purgeId: doc.id,
            objectPath,
            error,
          });
        }
      }

      logger.info("contract proof purge completed", {
        scanned,
        purged,
        errors,
        cutoffIso: now.toISOString(),
      });
    } catch (error) {
      logger.error("contract proof purge scan failed", {error});
      throw error;
    }
    if (errors > 0) {
      throw new Error("Contract proof retention tasks failed: " + errors);
    }
  },
);
