/* eslint-disable linebreak-style */

/**
 * Les declencheurs qui tiennent offres et evenements propres.
 *
 * Deux en continu, un en rattrapage. Les deux premiers nettoient ce qui vient
 * d'etre ecrit ; le troisieme passe une fois sur ce qui existait avant, parce
 * qu'un controle pose aujourd'hui ne dit rien des documents d'hier -- et c'est
 * dans les documents d'hier que vit l'adresse e-mail que ce lot existe pour
 * retirer.
 *
 * La decision de nettoyage vit dans opportunity_redaction.ts, module feuille
 * et teste comme une fonction pure. Ce fichier ne fait qu'ecrire.
 */

import {onDocumentWritten} from "firebase-functions/v2/firestore";
import {onSchedule} from "firebase-functions/v2/scheduler";
import * as logger from "firebase-functions/logger";
import {FieldPath} from "firebase-admin/firestore";

import {db, fieldValue} from "./firebase";
import {LOW_CPU_REGION_OPTIONS} from "./function_runtime";
import {
  CONTACT_LEAK_REPORTS_COLLECTION,
  EVENT_OWNER_FIELD,
  OFFER_OWNER_FIELD,
  OpportunityKind,
  contactLeakReportId,
  redactOpportunity,
} from "./opportunity_redaction";

/** Documents traites par passage de rattrapage. */
const BACKFILL_PAGE_SIZE = 100;

/**
 * Nettoie un document et consigne ce qui en a ete retire.
 *
 * Le signalement vit dans une collection fermee aux deux sens, et non sur le
 * document : celui-la est lisible par tout compte connecte, et « cet
 * utilisateur a tente de publier son numero » releve de la moderation, pas de
 * l'annonce. C'est la meme separation que pour un profil, ou le verdict vit
 * sur `users/` et jamais dans la projection publique.
 *
 * @param {FirebaseFirestore.DocumentReference} ref Document a nettoyer.
 * @param {Record<string, unknown>} _data Snapshot de l'evenement, non utilise.
 * @param {OpportunityKind} kind Offre ou evenement.
 * @param {string} collection Nom de la collection, pour le signalement.
 * @return {Promise<boolean>} Si quelque chose a ete retire.
 */
async function cleanOpportunityDocument(
  ref: FirebaseFirestore.DocumentReference,
  _data: Record<string, unknown>,
  kind: OpportunityKind,
  collection: string,
): Promise<boolean> {
  return db.runTransaction(async (tx) => {
    const current = await tx.get(ref);
    if (!current.exists) return false;
    const data = current.data() ?? {};
    const {patch, flaggedFields, originals} = redactOpportunity(data, kind);
    if (flaggedFields.length === 0) return false;

    const ownerField = kind === "offer" ?
      OFFER_OWNER_FIELD :
      EVENT_OWNER_FIELD;
    const owner = data[ownerField];
    const ownerUid = owner != null && typeof owner === "object" ?
      String((owner as Record<string, unknown>)["uid"] ?? "") :
      "";

    tx.update(ref, patch);
    tx.set(db.collection(CONTACT_LEAK_REPORTS_COLLECTION)
      .doc(contactLeakReportId(collection, ref.id)), {
      collection,
      docId: ref.id,
      ownerUid,
      fields: flaggedFields,
      originals,
      flaggedAt: fieldValue.serverTimestamp(),
    });

    logger.info("opportunity contact details removed", {
      collection,
      docId: ref.id,
      fields: flaggedFields,
    });
    return true;
  });
}

/** Retire les coordonnees d'une offre des son ecriture. */
export const redactOfferContactDetails = onDocumentWritten(
  {
    ...LOW_CPU_REGION_OPTIONS,
    document: "offres/{offerId}",
  },
  async (event) => {
    const after = event.data?.after;
    if (!after?.exists) return;
    await cleanOpportunityDocument(
      after.ref,
      after.data() ?? {},
      "offer",
      "offres",
    );
  },
);

/** Retire les coordonnees d'un evenement des son ecriture. */
export const redactEventContactDetails = onDocumentWritten(
  {
    ...LOW_CPU_REGION_OPTIONS,
    document: "events/{eventId}",
  },
  async (event) => {
    const after = event.data?.after;
    if (!after?.exists) return;
    await cleanOpportunityDocument(
      after.ref,
      after.data() ?? {},
      "event",
      "events",
    );
  },
);

/**
 * Passe une fois sur les offres et les evenements deja publies.
 *
 * Les declencheurs ci-dessus ne voient que les ecritures. Une offre publiee il
 * y a six mois, que personne ne modifiera plus, garde son adresse e-mail dans
 * sa description et dans son bloc recruteur : c'est le cas majoritaire, pas
 * l'exception, puisque le controle n'existait pas quand ces documents ont ete
 * ecrits.
 *
 * Point de reprise dans `migration_state`, comme les autres rattrapages de ce
 * fichier voisin : le travail reprend ou il s'est arrete, et s'arrete tout
 * seul une fois termine.
 */
export const backfillOpportunityContactRedaction = onSchedule(
  {
    ...LOW_CPU_REGION_OPTIONS,
    schedule: "every 1 hours",
    timeZone: "UTC",
    memory: "256MiB",
  },
  async () => {
    const stateRef = db.collection("migration_state")
      .doc("opportunity_contact_redaction_v1");
    const state = await stateRef.get();
    if (state.data()?.completed === true) return;

    const stage = String(state.data()?.stage ?? "offres");
    const collection = stage === "events" ? "events" : "offres";
    const kind: OpportunityKind = collection === "events" ? "event" : "offer";

    let query = db.collection(collection)
      .orderBy(FieldPath.documentId())
      .limit(BACKFILL_PAGE_SIZE);
    const cursor = state.data()?.cursor;
    if (typeof cursor === "string" && cursor) {
      query = query.startAfter(cursor);
    }

    const page = await query.get();
    let cleaned = 0;
    let errors = 0;
    for (const doc of page.docs) {
      try {
        const changed = await cleanOpportunityDocument(
          doc.ref,
          doc.data() ?? {},
          kind,
          collection,
        );
        if (changed) cleaned += 1;
      } catch (error) {
        errors++;
        logger.error("opportunity redaction backfill failed", {
          collection,
          docId: doc.id,
          error,
        });
      }
    }
    if (errors > 0) {
      throw new Error(`Opportunity backfill incomplete: ${errors} failures.`);
    }

    const pageExhausted = page.empty || page.size < BACKFILL_PAGE_SIZE;
    if (!pageExhausted) {
      await stateRef.set({
        stage: collection,
        cursor: page.docs[page.docs.length - 1].id,
        updatedAt: fieldValue.serverTimestamp(),
      }, {merge: true});
      logger.info("opportunity redaction backfill page done", {
        collection,
        scanned: page.size,
        cleaned,
      });
      return;
    }

    if (collection === "offres") {
      // Les offres sont faites, les evenements suivent. Le curseur repart a
      // zero, sans quoi la pagination des evenements commencerait apres un
      // identifiant d'offre.
      await stateRef.set({
        stage: "events",
        cursor: fieldValue.delete(),
        updatedAt: fieldValue.serverTimestamp(),
      }, {merge: true});
      logger.info("opportunity redaction backfill moved to events", {
        scanned: page.size,
        cleaned,
      });
      return;
    }

    await stateRef.set({
      completed: true,
      completedAt: fieldValue.serverTimestamp(),
    }, {merge: true});
    logger.info("opportunity redaction backfill completed", {
      scanned: page.size,
      cleaned,
    });
  },
);
