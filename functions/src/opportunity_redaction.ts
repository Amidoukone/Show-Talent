/* eslint-disable linebreak-style */

/**
 * Les coordonnees dans une offre ou un evenement, retirees avant lecture.
 *
 * Le lot L1 a ferme les champs libres du profil. Il restait deux portes
 * ouvertes par lesquelles la meme donnee sortait : la description d'une offre
 * et celle d'un evenement, lisibles par tout compte connecte, sans aucun
 * controle ; et le bloc du recruteur recopie dans le document, dont aucune
 * liste blanche ne bornait les cles, si bien qu'un document ancien pouvait
 * encore porter une adresse e-mail.
 *
 * **Pourquoi ici et pas dans une projection.** Un profil a une projection
 * publique, seul ecrivain du document que le monde lit, donc le controle y
 * vivait et le document interne gardait la valeur saisie. Une offre n'a pas de
 * projection : le document *est* la surface de lecture. Le texte publie est
 * donc nettoye sur place, et l'original part dans
 * `contact_leak_reports`, ferme aux clients, pour que la moderation voie ce
 * que l'auteur avait voulu publier.
 *
 * **Pourquoi le declencheur ne boucle pas.** Il reecrit les memes champs,
 * donc il se reveille une seconde fois ; la seconde passe ne trouve plus rien
 * a retirer et s'arrete. Une ecriture propre ne produit aucun tour
 * supplementaire.
 *
 * Module feuille : aucune importation de `firebase`, pour etre teste comme une
 * fonction pure. Les declencheurs vivent dans opportunity_moderation.ts.
 */

import {scanFreeText} from "./contact_redaction";

/** Collection des signalements, administration seule. */
export const CONTACT_LEAK_REPORTS_COLLECTION = "contact_leak_reports";

/** Champs libres d'une offre dont le texte est controle. */
export const OFFER_SCANNED_FIELDS = [
  "titre",
  "description",
  "localisation",
  "remuneration",
] as const;

/** Champs libres d'un evenement dont le texte est controle. */
export const EVENT_SCANNED_FIELDS = [
  "titre",
  "description",
  "lieu",
] as const;

/**
 * Les champs dont les chiffres ne sont pas lus comme un numero.
 *
 * Une seule entree, et c'est une exemption declaree : la remuneration est le
 * champ dont la raison d'etre est de porter un nombre, et « 1 500 000 FCFA par
 * mois » compte sept chiffres, soit le seuil telephonique. Sans cette
 * exemption, le serveur viderait le champ du salaire et le formulaire
 * refuserait la saisie en parlant de numero de telephone.
 *
 * Les autres passes continuent de s'y appliquer : une adresse e-mail ou un
 * identifiant de messagerie dans un champ de salaire n'est jamais legitime.
 */
export const MONEY_FIELDS: readonly string[] = ["remuneration"];

/** Le bloc d'auteur recopie dans une offre. */
export const OFFER_OWNER_FIELD = "recruteur";

/** Le bloc d'auteur recopie dans un evenement. */
export const EVENT_OWNER_FIELD = "organisateur";

/**
 * Les cles admises dans un bloc d'auteur embarque.
 *
 * Miroir exact de `AppUser.toEmbeddedMap()` cote mobile, et un garde-fou
 * compare les deux. `email` et `phone` en sont absents depuis que les
 * coordonnees vivent dans `users/{uid}/private/contact` : les documents ecrits
 * avant ce changement les portent encore, et c'est ce que le nettoyage retire.
 *
 * Une liste blanche plutot qu'une liste noire. Interdire `email` et `phone`
 * nommement laisserait passer la cle suivante que quelqu'un inventera, et le
 * bloc est recopie dans un document que tout compte connecte lit.
 */
export const EMBEDDED_OWNER_KEYS: readonly string[] = [
  "uid",
  "nom",
  "role",
  "photoProfil",
  "estActif",
  "authDisabled",
  "emailVerified",
  "createdByAdmin",
  "profileVerified",
  "profileVerificationStatus",
  "nomClub",
  "ligue",
  "entreprise",
  "team",
  "profilePublic",
  "allowMessages",
];

/** Ce que le nettoyage d'un document a produit. */
export type OpportunityRedaction = {
  /** Champs a reecrire, deja nettoyes. Vide quand il n'y a rien a faire. */
  patch: Record<string, unknown>;
  /** Champs concernes, tries, pour le signalement. */
  flaggedFields: string[];
  /** Valeurs d'origine, pour que la moderation les lise. */
  originals: Record<string, unknown>;
};

/** La forme d'un document d'opportunite, offre ou evenement. */
export type OpportunityKind = "offer" | "event";

/**
 * Les champs libres et le bloc d'auteur, selon la forme du document.
 *
 * @param {OpportunityKind} kind Offre ou evenement.
 * @return {object} Champs scannes et nom du bloc d'auteur.
 */
function shapeOf(
  kind: OpportunityKind,
): {fields: readonly string[]; ownerField: string} {
  return kind === "offer" ?
    {fields: OFFER_SCANNED_FIELDS, ownerField: OFFER_OWNER_FIELD} :
    {fields: EVENT_SCANNED_FIELDS, ownerField: EVENT_OWNER_FIELD};
}

/**
 * Nettoie un document d'opportunite, et dit ce qui a ete retire.
 *
 * Deux passes, et chacune ferme une porte differente. Les champs libres
 * passent par le meme controle que la projection d'un profil, donc le meme
 * vocabulaire football est epargne et les memes contournements sont fermes.
 * Le bloc d'auteur, lui, est reduit a ses cles admises : un document ancien
 * portant `recruteur.email` le perd, et aucune cle inventee n'y entre.
 *
 * Volontairement sans effet quand il n'y a rien a retirer : le patch est vide,
 * l'appelant n'ecrit pas, et le declencheur ne se rappelle pas lui-meme.
 *
 * @param {Record<string, unknown>} data Document tel qu'il est stocke.
 * @param {OpportunityKind} kind Offre ou evenement.
 * @return {OpportunityRedaction} Patch, champs concernes, valeurs d'origine.
 */
export function redactOpportunity(
  data: Record<string, unknown>,
  kind: OpportunityKind,
): OpportunityRedaction {
  const {fields, ownerField} = shapeOf(kind);
  const patch: Record<string, unknown> = {};
  const flaggedFields: string[] = [];
  const originals: Record<string, unknown> = {};

  for (const field of fields) {
    if (!Object.prototype.hasOwnProperty.call(data, field)) continue;
    const value = data[field];
    if (typeof value !== "string" || value.length === 0) continue;
    const result = scanFreeText(value, {
      scanDigitRuns: !MONEY_FIELDS.includes(field),
    });
    if (!result.redacted) continue;
    patch[field] = result.cleaned;
    flaggedFields.push(field);
    originals[field] = value;
  }

  if (kind === "event" && Array.isArray(data["tags"])) {
    const rawTags = data["tags"] as unknown[];
    let tagsChanged = false;
    const cleanedTags: unknown[] = [];
    for (const entry of rawTags) {
      if (typeof entry !== "string" || entry.length === 0) {
        cleanedTags.push(entry);
        continue;
      }
      const result = scanFreeText(entry);
      if (result.redacted) {
        tagsChanged = true;
        if (result.cleaned.length > 0) {
          cleanedTags.push(result.cleaned);
        }
      } else {
        cleanedTags.push(entry);
      }
    }
    if (tagsChanged) {
      patch["tags"] = cleanedTags;
      flaggedFields.push("tags");
      originals["tags"] = rawTags;
    }
  }

  const ownerBlock = data[ownerField];
  if (ownerBlock != null && typeof ownerBlock === "object" &&
    !Array.isArray(ownerBlock)) {
    const record = ownerBlock as Record<string, unknown>;
    const kept: Record<string, unknown> = {};
    const removed: Record<string, unknown> = {};
    for (const key of Object.keys(record)) {
      if (EMBEDDED_OWNER_KEYS.includes(key)) {
        if (["nom", "nomClub", "ligue", "entreprise", "team"]
          .includes(key)) {
          const result = scanFreeText(record[key]);
          kept[key] = result.redacted ? result.cleaned : record[key];
          if (result.redacted) {
            flaggedFields.push(ownerField + "." + key);
            originals[ownerField + "." + key] = record[key];
          }
        } else {
          kept[key] = record[key];
        }
      } else {
        removed[key] = record[key];
      }
    }
    const removedKeys = Object.keys(removed).sort();
    if (removedKeys.length > 0 ||
      flaggedFields.some((field) => field.startsWith(ownerField + "."))) {
      patch[ownerField] = kept;
      for (const key of removedKeys) {
        flaggedFields.push(ownerField + "." + key);
        originals[ownerField + "." + key] = removed[key];
      }
    }
  }

  return {patch, flaggedFields: flaggedFields.sort(), originals};
}

/**
 * Identifiant de signalement, un par document et non un par ecriture.
 *
 * Une offre corrigee trois fois produit un signalement mis a jour, pas trois
 * lignes a trier. L'administration traite un document, pas un historique.
 *
 * @param {string} collection Nom de la collection d'origine.
 * @param {string} docId Identifiant du document.
 * @return {string} Identifiant du signalement.
 */
export function contactLeakReportId(
  collection: string,
  docId: string,
): string {
  return collection + "__" + docId;
}
