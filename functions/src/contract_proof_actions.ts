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
 * Inscrit un fichier dans la file de destruction.
 *
 * Une ligne par fichier, et jamais une suppression immediate. Une piece
 * remplacee ou ecartee doit survivre au delai de reclamation : un joueur dont
 * la piece a ete refusee demande pourquoi, et la reponse se lit sur la piece.
 *
 * @param {string} uid Titulaire de la piece.
 * @param {string|null} fileUrl Reference du fichier a detruire.
 * @param {string} status Sort fait a la piece, qui decide du terme.
 * @param {string} reason Pourquoi elle quitte le document.
 * @param {Date} now Instant de reference.
 * @return {Promise<void>} Rien, la ligne est ecrite ou il n'y avait rien.
 */
async function enqueueProofPurge(
  uid: string,
  fileUrl: string | null,
  status: string,
  reason: string,
  now: Date,
): Promise<void> {
  if (!fileUrl) return;
  const objectPath = contractProofObjectPath(
    fileUrl,
    uid,
    storage.bucket().name,
  );
  if (!objectPath) return;

  await db.collection(CONTRACT_PROOF_PURGE_COLLECTION).add({
    uid,
    fileUrl,
    objectPath,
    reason,
    purgeAfter: proofPurgeDate(status, now),
    createdAt: fieldValue.serverTimestamp(),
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
    const previous = readContractStatusProof(userData);
    if (previous.fileUrl && previous.fileUrl !== fileUrl) {
      await enqueueProofPurge(
        uid,
        previous.fileUrl,
        previous.status ?? PROOF_STATUS.pending,
        "replaced",
        now,
      );
    }

    // `update` et non `set({merge: true})` : la map est remplacee en entier.
    // Fusionnee, elle garderait le verdict precedent a cote du nouvel etat
    // « en attente », et le portail afficherait un examen qui n'a pas eu lieu.
    await userRef.update({
      [CONTRACT_PROOF_FIELD]: {
        status: PROOF_STATUS.pending,
        fileUrl,
        submittedAt: fieldValue.serverTimestamp(),
      },
    });

    logger.info("contract status proof submitted", {uid});
    return {status: PROOF_STATUS.pending};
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
    const userRef = db.collection("users").doc(uid);
    const snapshot = await userRef.get();
    if (!snapshot.exists) {
      throw new HttpsError("not-found", "Compte introuvable.");
    }

    const userData = snapshot.data() ?? {};
    const current = readContractStatusProof(userData);
    if (!current.submitted || !current.fileUrl) {
      throw new HttpsError(
        "failed-precondition",
        "Ce joueur n'a depose aucune piece de statut contractuel.",
      );
    }

    const now = new Date();
    const record: Record<string, unknown> = {
      status: verdict.status,
      fileUrl: current.fileUrl,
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

    await userRef.update({[CONTRACT_PROOF_FIELD]: record});
    await enqueueProofPurge(
      uid,
      current.fileUrl,
      verdict.status,
      "reviewed",
      now,
    );

    logger.info("contract status proof reviewed", {
      uid,
      operatorUid,
      status: verdict.status,
    });
    return {status: verdict.status};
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
    }
  },
);
