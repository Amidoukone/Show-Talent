/* eslint-disable linebreak-style */

/**
 * Le droit d'enroler des joueurs, accorde club par club.
 *
 * Deux habilitations distinctes, et c'est le point de ce fichier.
 *
 * `clubEnrollment` est le droit de declarer des joueurs. Il ne s'achete pas :
 * un club qui enrole quarante joueurs fait le travail de saisie a la place
 * d'Adfoot, et facturer ce service-la serait facturer un fournisseur. Il est
 * accorde par l'administration, contre un accord signe dont ce document porte
 * la reference, et il expire.
 *
 * `membership` est l'abonnement professionnel, qui existe deja ailleurs. Il
 * achete ce qu'un club vient vraiment chercher : publier des opportunites,
 * chercher des profils, recevoir des mises en relation. Un club peut donc
 * declarer son effectif gratuitement et pour toujours, et payer le jour ou il
 * veut recruter.
 *
 * Les deux ne doivent jamais se conditionner l'un l'autre. C'est pourquoi ce
 * fichier ne lit pas `membership` et n'en parle pas.
 *
 * **Le droit ne vient jamais du role.** Un compte de role `club` sans
 * habilitation n'enrole personne. Si le role suffisait, creer le compte
 * donnerait le droit, et l'accord signe deviendrait une formalite retroactive
 * sur des joueurs deja declares. Tous les clubs n'auront pas le meme accord,
 * donc l'habilitation est un etat du club, date et revocable, et non une
 * politique globale.
 */

import {accountUnavailable} from "./account_access";
import {HttpsError} from "firebase-functions/v2/https";

import {db} from "./firebase";
import {resolveCallableAuth} from "./callable_auth";
import {isActiveAdminProfile, normalizeRole} from "./admin_account_support";

/** Collection des rattachements club-joueur. */
export const CLUB_LINKS_COLLECTION = "player_club_links";

/**
 * Etats d'un rattachement.
 *
 * Ici et non dans club_links.ts, qui est le module des callables : ces
 * constantes sont lues par upload_session.ts, et l'y faire importer
 * club_links creerait un cycle, ce module important lui-meme
 * managed_accounts. Un module feuille ne dependant de rien, tout le monde
 * peut y lire sans rien entrainer.
 */
export const LINK_STATUS = {
  /** Le club a declare le joueur, le joueur n'a pas encore repondu. */
  declared: "declared",
  /** Le joueur a confirme : l'affiliation est active. */
  confirmed: "confirmed",
  /** Le joueur conteste : l'etat public est gele, l'administration tranche. */
  contested: "contested",
  /** Le rattachement est termine et conserve en historique. */
  ended: "ended",
} as const;

/** Etats dans lesquels un rattachement est encore en cours. */
export const OPEN_LINK_STATUSES: readonly string[] = [
  LINK_STATUS.declared,
  LINK_STATUS.confirmed,
  LINK_STATUS.contested,
];

/** Le seul role qui peut recevoir le droit d'enroler. */
export const ENROLLER_ROLE = "club";

/**
 * Duree maximale d'une habilitation.
 *
 * Meme plafond que l'abonnement, et pour la meme raison : un droit sans terme
 * est un droit que personne ne revisite. L'accord signe, lui, a une duree.
 */
export const MAX_ENROLLMENT_VALIDITY_MS = 5 * 365 * 24 * 60 * 60 * 1000;

/** Etat lisible de l'habilitation d'un club. */
export type ClubEnrollmentState = {
  /** Si une habilitation a ete enregistree un jour. */
  granted: boolean;
  /** Si elle a ete enregistree mais a depasse son terme. */
  expired: boolean;
  /** Si elle autorise un enrolement maintenant. */
  active: boolean;
  /** Reference de l'accord signe, telle que l'administration l'a saisie. */
  agreementRef: string | null;
  /** Terme de l'habilitation. */
  validUntil: Date | null;
  /**
   * Plafond de joueurs geres (sans compte) que ce club peut declarer.
   *
   * Distinct du droit d'enroler lui-meme : voir le commentaire de
   * parseManagedPlayerLimit dans admin_account_actions.ts. Zero par defaut,
   * y compris pour un club habilite de longue date avant que ce plafond
   * n'existe -- la capacite est additive, jamais retroactive.
   */
  managedPlayerLimit: number;
};

/**
 * Convertit en date ce qu'un document Firestore porte comme horodatage.
 * @param {unknown} value Timestamp, Date ou chaine.
 * @return {Date|null} Date utilisable, ou null si illisible.
 */
export function toDate(value: unknown): Date | null {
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
 * Lit l'habilitation d'un club sans rien decider d'autre.
 *
 * Fonction pure, et separee de l'autorisation volontairement : le portail a
 * besoin d'afficher un etat (« habilite jusqu'au... », « expire »), la ou le
 * callable n'a besoin que d'un oui ou non. Les deux doivent lire la meme
 * chose, sinon le portail affiche un droit que le serveur refuse.
 *
 * Une habilitation sans terme lisible est traitee comme inactive. C'est le
 * sens sur : un document a moitie ecrit ne doit pas valoir autorisation.
 *
 * @param {Record<string, unknown>} userData Document utilisateur du club.
 * @param {Date} now Instant de reference, injectable pour les tests.
 * @return {ClubEnrollmentState} Etat de l'habilitation.
 */
export function readClubEnrollmentRight(
  userData: Record<string, unknown> | null | undefined,
  now: Date = new Date(),
): ClubEnrollmentState {
  const raw = userData?.["clubEnrollment"];
  if (raw == null || typeof raw !== "object") {
    return {
      granted: false,
      expired: false,
      active: false,
      agreementRef: null,
      validUntil: null,
      managedPlayerLimit: 0,
    };
  }

  const record = raw as Record<string, unknown>;
  const validUntil = toDate(record["validUntil"]);
  const agreementRefRaw = record["agreementRef"];
  const agreementRef =
    typeof agreementRefRaw === "string" && agreementRefRaw.length > 0 ?
      agreementRefRaw :
      null;
  const expired = validUntil == null || validUntil.getTime() <= now.getTime();
  const rawLimit = Number(record["managedPlayerLimit"]);
  const managedPlayerLimit = Number.isFinite(rawLimit) && rawLimit > 0 ?
    Math.floor(rawLimit) :
    0;

  return {
    granted: true,
    expired,
    active: !expired,
    agreementRef,
    validUntil,
    managedPlayerLimit,
  };
}

/** Appelant autorise a enroler, et a quel titre. */
export type EnrollerContext = {
  /** uid de l'appelant. */
  uid: string;
  /** Si l'appelant agit comme administrateur Adfoot. */
  isAdmin: boolean;
  /** uid du club declarant, null quand l'administration agit directement. */
  clubUid: string | null;
  /** Etat de l'habilitation du club, null pour un administrateur. */
  enrollment: ClubEnrollmentState | null;
};

/**
 * Whether signed claims mark the caller as an Adfoot operator.
 * @param {Record<string, unknown>|null|undefined} claims Signed token claims.
 * @return {boolean} Whether the caller holds an admin claim.
 */
function hasAdminClaim(
  claims: Record<string, unknown> | null | undefined,
): boolean {
  if (!claims) return false;
  return claims["admin"] === true ||
    claims["platformAdmin"] === true ||
    claims["superAdmin"] === true;
}

/**
 * Exige que l'appelant ait le droit d'enroler, et dit a quel titre.
 *
 * Deux titres seulement. Un administrateur Adfoot, reconnu a son claim signe
 * et jamais au champ `role` du document, qui est modifiable par un operateur,
 * une console ou une mauvaise fusion. Ou un club habilite, c'est-a-dire un
 * compte de role `club`, actif, portant une habilitation non expiree.
 *
 * Le message d'erreur distingue « pas habilite » de « habilitation expiree » :
 * la premiere situation demande un accord signe, la seconde un renouvellement,
 * et les confondre fait perdre du temps a l'administration comme au club.
 *
 * @param {object} request Requete callable.
 * @return {Promise<EnrollerContext>} Contexte de l'appelant autorise.
 */
export async function assertEnrollerCaller(
  request: Parameters<typeof resolveCallableAuth>[0],
): Promise<EnrollerContext> {
  const {uid, token} = await resolveCallableAuth(request);

  const snapshot = await db.collection("users").doc(uid).get();
  if (hasAdminClaim(token) && isActiveAdminProfile(snapshot.data())) {
    return {uid, isAdmin: true, clubUid: null, enrollment: null};
  }

  if (!snapshot.exists) {
    throw new HttpsError("permission-denied", "Compte introuvable.");
  }

  const userData = snapshot.data() ?? {};
  if (accountUnavailable(userData)) {
    throw new HttpsError("permission-denied", "Compte inactif.");
  }

  if (normalizeRole(String(userData["role"] ?? "")) !== ENROLLER_ROLE) {
    throw new HttpsError(
      "permission-denied",
      "Seul un compte club habilite peut declarer des joueurs.",
    );
  }

  const enrollment = readClubEnrollmentRight(userData);
  if (!enrollment.granted) {
    throw new HttpsError(
      "permission-denied",
      "Ce club n'est pas encore habilite a declarer des joueurs. " +
        "L'habilitation est accordee par Adfoot apres signature de l'accord.",
    );
  }
  if (enrollment.expired) {
    throw new HttpsError(
      "failed-precondition",
      "L'habilitation de ce club a expire. Contactez Adfoot pour la " +
        "renouveler.",
    );
  }

  return {uid, isAdmin: false, clubUid: uid, enrollment};
}
