/* eslint-disable linebreak-style */

/**
 * Le statut contractuel public, et la piece qui le justifie.
 *
 * Le principe vient du document de conception : sans club declare ne veut pas
 * dire libre de tout engagement. Un joueur peut ecrire « libre » dans sa
 * fiche sans que personne n'ait rien verifie, et c'est precisement la
 * declaration qu'un club lit avant d'engager des frais.
 *
 * **La fiche publique n'affiche un statut contractuel que sur piece
 * approuvee, et n'affiche rien sinon.** Pas « libre », pas « non verifie »,
 * pas d'etiquette prudente : un champ absent ne ment pas, la ou une mention
 * de prudence inquiete le recruteur et devalorise le joueur. Le document
 * interne garde la valeur saisie, donc le joueur voit toujours la sienne.
 *
 * Ce mecanisme protege les trois parties a la fois, et c'est ce qui le rend
 * tenable : le club contre un joueur qui se demarche sous contrat, le joueur
 * contre une etiquette fausse qui lui couterait un essai, et Adfoot contre
 * l'accusation d'avoir publie un statut qu'il n'avait pas verifie.
 *
 * **Module feuille, volontairement.** Il n'importe ni `firebase`, ni les
 * modules de callables : `public_profile_projection.ts` le lit, et la
 * projection ne doit entrainer aucun cycle ni aucune initialisation de SDK
 * pour etre testable comme une fonction pure. La meme discipline que
 * `club_enrollment.ts`, posee pour la meme raison.
 */

import {HttpsError} from "firebase-functions/v2/https";

import {
  CONTRACT_STATUS_CODES,
  CONTRACT_STATUS_CODES_EXPECTING_END_DATE,
  toCode,
} from "./football_vocabulary";

/** Champ du document utilisateur qui porte la piece et son examen. */
export const CONTRACT_PROOF_FIELD = "contractStatusProof";

/**
 * File d'attente des fichiers a detruire, administration seule.
 *
 * Une collection plutot qu'un champ : une piece remplacee ou refusee doit
 * survivre a son remplacement le temps du delai de reclamation, alors que le
 * document utilisateur ne porte qu'une piece a la fois. La ligne nomme un
 * fichier et une date, rien d'autre, et la purge programmee la consomme.
 */
export const CONTRACT_PROOF_PURGE_COLLECTION = "contract_proof_purges";

/** Etats d'une piece justificative. */
export const PROOF_STATUS = {
  /** Deposee, en attente d'examen. */
  pending: "pending",
  /** Examinee et retenue : le statut peut etre publie. */
  approved: "approved",
  /** Examinee et ecartee : rien n'est publie. */
  rejected: "rejected",
} as const;

/** Les trois etats, pour un controle de liste fermee. */
export const PROOF_STATUS_CODES: readonly string[] = [
  PROOF_STATUS.pending,
  PROOF_STATUS.approved,
  PROOF_STATUS.rejected,
];

/**
 * Conservation d'une piece approuvee : vingt-quatre mois apres l'examen.
 *
 * C'est la duree pendant laquelle le statut publie reste defendable. Passe ce
 * terme la piece est detruite et la trace de l'examen demeure : qui a
 * approuve, quand, et quel statut. Decision du 2026-11-19, prise avant le
 * premier depot parce qu'une purge retroactive coute toujours plus qu'une
 * regle posee d'avance.
 */
export const APPROVED_PROOF_RETENTION_MS = 730 * 24 * 60 * 60 * 1000;

/**
 * Conservation d'une piece refusee ou remplacee : quatre-vingt-dix jours.
 *
 * Le delai de reclamation, et rien de plus. Un joueur dont la piece a ete
 * ecartee doit pouvoir demander pourquoi et faire reexaminer la meme piece ;
 * trente jours ne couvrent pas un aller-retour qui passe par un club.
 */
export const REJECTED_PROOF_RETENTION_MS = 90 * 24 * 60 * 60 * 1000;

/** Longueur maximale d'un motif d'examen. */
export const MAX_REVIEW_NOTE_LENGTH = 400;

/**
 * Chemin de stockage d'une piece, sous l'espace prive qui existe deja.
 *
 * Sous-dossier de `identityDocuments/{uid}` et non voisin : c'est le meme
 * regime de confidentialite, et le dossier porte deja la photo de passeport.
 * Le sous-dossier lui vaut en revanche sa propre regle de lecture, et c'est
 * tout l'interet : un contrat de travail n'a pas l'audience d'une photo de
 * passeport, qu'un recruteur verifie peut consulter sur une fiche publiee.
 */
export const CONTRACT_PROOF_STORAGE_SEGMENT = "contractProofs";

/** Motif du nom de fichier, miroir de storage.rules. */
export const CONTRACT_PROOF_FILE_NAME_PATTERN =
  /^contract_\d+\.(pdf|jpg|jpeg|png)$/;

/**
 * Reference `gs://` qu'un joueur donne a ce champ, et la seule.
 *
 * Meme forme que `ownerCvUrlChangeIsSafe()` dans firestore.rules, pour la
 * meme raison : la reference ne vaut que si storage.rules aurait laisse ce
 * joueur ecrire ce fichier. Un lien de telechargement porteur de jeton est
 * refuse, lui qui resterait ouvert apres le retrait de l'acces.
 *
 * @param {string} uid Proprietaire de la piece.
 * @return {RegExp} Motif complet de la reference attendue.
 */
export function contractProofUrlPattern(uid: string): RegExp {
  const escapedUid = uid.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return new RegExp(
    "^gs://[^/]+/identityDocuments/" + escapedUid + "/" +
      CONTRACT_PROOF_STORAGE_SEGMENT + "/contract_\\d+\\.(pdf|jpg|jpeg|png)$",
  );
}

/**
 * Chemin de l'objet de stockage derriere une reference de piece.
 *
 * Meme forme que `cvObjectPath()` dans cv_view.ts, et pour la meme raison :
 * c'est le serveur qui decide quel objet une reference designe, jamais la
 * chaine elle-meme. Une reference qui sort du dossier de ce joueur, ou dont
 * le nom de fichier ne suit pas le motif, ne designe rien.
 *
 * @param {unknown} raw Reference telle qu'elle vit sur le document.
 * @param {string} uid Titulaire attendu.
 * @param {string} bucketName Nom du bucket du projet.
 * @return {string|null} Chemin de l'objet, ou null si la reference ne vaut
 *     rien.
 */
export function contractProofObjectPath(
  raw: unknown,
  uid: string,
  bucketName: string,
): string | null {
  if (typeof raw !== "string" || !raw.trim()) return null;
  try {
    const url = new URL(raw);
    if (url.protocol !== "gs:" || url.hostname !== bucketName) return null;
    const path = decodeURIComponent(url.pathname.replace(/^\//, ""));
    const prefix = "identityDocuments/" + uid + "/" +
      CONTRACT_PROOF_STORAGE_SEGMENT + "/";
    if (!path.startsWith(prefix)) return null;
    const fileName = path.slice(prefix.length);
    return CONTRACT_PROOF_FILE_NAME_PATTERN.test(fileName) ? path : null;
  } catch {
    return null;
  }
}

/** Ce que l'examen d'une piece a laisse sur le document utilisateur. */
export type ContractProofState = {
  /** Si une piece a ete deposee un jour. */
  submitted: boolean;
  /** Etat de la derniere piece deposee. */
  status: string | null;
  /** Reference du fichier, telle que le depot l'a ecrite. */
  fileUrl: string | null;
  /** Statut contractuel couvert par l'examen, quand il est favorable. */
  approvedContractStatus: string | null;
  /** Fin de contrat couverte par l'examen, quand le statut en attend une. */
  approvedContractEndDate: Date | null;
  /** Instant de l'examen. */
  reviewedAt: Date | null;
  /** Si l'examen est favorable. */
  approved: boolean;
};

/**
 * Convertit en date ce qu'un document Firestore porte comme horodatage.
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
 * Lit l'etat de la piece sans rien decider d'autre.
 *
 * Fonction pure, et separee de la decision de publication volontairement : le
 * portail doit afficher un etat (« en attente depuis le... », « ecartee »), la
 * ou la projection n'a besoin que d'un oui ou non. Les deux lisent la meme
 * chose, sinon le portail annonce un statut publie que la fiche n'affiche pas.
 *
 * @param {Record<string, unknown>|null|undefined} userData Document interne.
 * @return {ContractProofState} Etat de la piece.
 */
export function readContractStatusProof(
  userData: Record<string, unknown> | null | undefined,
): ContractProofState {
  const raw = userData?.[CONTRACT_PROOF_FIELD];
  if (raw == null || typeof raw !== "object" || Array.isArray(raw)) {
    return {
      submitted: false,
      status: null,
      fileUrl: null,
      approvedContractStatus: null,
      approvedContractEndDate: null,
      reviewedAt: null,
      approved: false,
    };
  }

  const record = raw as Record<string, unknown>;
  const status = typeof record["status"] === "string" ?
    record["status"] :
    null;
  const fileUrlRaw = record["fileUrl"];
  const fileUrl =
    typeof fileUrlRaw === "string" && fileUrlRaw.length > 0 ?
      fileUrlRaw :
      null;

  return {
    submitted: true,
    status,
    fileUrl,
    approvedContractStatus: toCode(
      CONTRACT_STATUS_CODES,
      record["approvedContractStatus"],
    ),
    approvedContractEndDate: toDate(record["approvedContractEndDate"]),
    reviewedAt: toDate(record["reviewedAt"]),
    approved: status === PROOF_STATUS.approved,
  };
}

/**
 * Compare deux dates au jour calendaire UTC (sans exiger l'egalite a la
 * milliseconde, qui variait selon le fuseau horaire du client).
 *
 * @param {Date} left Premiere date.
 * @param {Date} right Seconde date.
 * @return {boolean} Vrai si les deux dates designent le meme jour UTC.
 */
function sameUtcCalendarDate(left: Date, right: Date): boolean {
  return left.getUTCFullYear() === right.getUTCFullYear() &&
    left.getUTCMonth() === right.getUTCMonth() &&
    left.getUTCDate() === right.getUTCDate();
}

/**
 * Le statut contractuel publiable, ou rien.
 *
 * Seule autorite sur la question, lue par la projection publique. Trois
 * conditions, et chacune ferme un cas concret :
 *
 * - une piece approuvee, sinon rien n'est publie ;
 * - le statut saisi aujourd'hui est celui que l'examen a couvert. Sans cette
 *   comparaison, un joueur ferait approuver une lettre de liberation puis
 *   ecrirait ce qu'il veut dans le champ, l'approbation servant de caution a
 *   une declaration que personne n'a lue ;
 * - la date de fin saisie est celle que l'examen a couverte, quand le statut
 *   en attend une. Une fin de contrat repoussee de deux ans change ce qu'un
 *   club lit, autant que le statut lui-meme.
 *
 * Volontairement sans peremption. Une piece approuvee ne cesse pas de valoir
 * a une date que personne ne se rappelle : la fiche perdrait son statut sans
 * que son titulaire comprenne pourquoi. Ce qui expire, c'est la conservation
 * du fichier, pas le verdict.
 *
 * @param {Record<string, unknown>} source Document utilisateur interne.
 * @return {object|null} Champs publiables, ou null quand rien ne l'est.
 */
export function publishedContractStatus(
  source: Record<string, unknown>,
): {contractStatus: string; contractEndDate: unknown} | null {
  const proof = readContractStatusProof(source);
  if (!proof.approved || proof.approvedContractStatus == null) return null;

  const current = toCode(CONTRACT_STATUS_CODES, source["contractStatus"]);
  if (current == null || current !== proof.approvedContractStatus) return null;

  const expectsEnd: readonly string[] =
    CONTRACT_STATUS_CODES_EXPECTING_END_DATE;
  if (!expectsEnd.includes(current)) {
    return {contractStatus: current, contractEndDate: undefined};
  }

  const currentEnd = toDate(source["contractEndDate"]);
  const approvedEnd = proof.approvedContractEndDate;
  if (currentEnd == null || approvedEnd == null) return null;
  if (!sameUtcCalendarDate(currentEnd, approvedEnd)) return null;

  return {
    contractStatus: current,
    contractEndDate: source["contractEndDate"],
  };
}

/**
 * Terme de conservation d'une piece, selon le sort qui lui a ete fait.
 *
 * @param {string} status Etat de la piece apres examen.
 * @param {Date} from Instant de reference, l'examen ou le remplacement.
 * @return {Date} Date a partir de laquelle le fichier est detruit.
 */
export function proofPurgeDate(status: string, from: Date): Date {
  const retention = status === PROOF_STATUS.approved ?
    APPROVED_PROOF_RETENTION_MS :
    REJECTED_PROOF_RETENTION_MS;
  return new Date(from.getTime() + retention);
}

/**
 * Valide le depot d'une piece par son titulaire.
 *
 * @param {string} uid Titulaire du profil.
 * @param {unknown} data Charge utile du callable.
 * @return {object} Reference de fichier retenue.
 */
export function validateContractProofSubmission(
  uid: string,
  data: unknown,
): {fileUrl: string} {
  const payload = data && typeof data === "object" ?
    data as Record<string, unknown> :
    {};
  const fileUrl = typeof payload["fileUrl"] === "string" ?
    payload["fileUrl"].trim() :
    "";

  if (!contractProofUrlPattern(uid).test(fileUrl)) {
    throw new HttpsError(
      "invalid-argument",
      "La piece doit etre televersee dans votre espace prive avant d'etre " +
        "soumise a l'examen.",
    );
  }

  return {fileUrl};
}

/** Verdict rendu par l'administration sur une piece. */
export type ContractProofVerdict = {
  /** Etat retenu : approuve ou ecarte. */
  status: string;
  /** Statut contractuel couvert, quand le verdict est favorable. */
  contractStatus: string | null;
  /** Motif, lisible par le titulaire. */
  note: string | null;
};

/**
 * Valide un verdict d'examen.
 *
 * Le SDK Admin ne voit pas firestore.rules : pour tout ce que le portail
 * ecrit, ce controle est la seule validation qui subsiste. Un statut
 * approuve hors de la liste fermee produirait un champ que le mobile lit
 * comme nul, donc une fiche qui perd son statut sans que rien ne le signale.
 *
 * @param {unknown} data Charge utile du callable.
 * @return {ContractProofVerdict} Verdict retenu.
 */
export function validateContractProofVerdict(
  data: unknown,
): ContractProofVerdict {
  const payload = data && typeof data === "object" ?
    data as Record<string, unknown> :
    {};
  const status = typeof payload["status"] === "string" ?
    payload["status"].trim().toLowerCase() :
    "";

  if (status !== PROOF_STATUS.approved && status !== PROOF_STATUS.rejected) {
    throw new HttpsError(
      "invalid-argument",
      "Le verdict doit etre « approved » ou « rejected ».",
    );
  }

  const noteRaw = typeof payload["note"] === "string" ?
    payload["note"].trim() :
    "";
  if (noteRaw.length > MAX_REVIEW_NOTE_LENGTH) {
    throw new HttpsError(
      "invalid-argument",
      "Le motif depasse " + MAX_REVIEW_NOTE_LENGTH + " caracteres.",
    );
  }

  if (status === PROOF_STATUS.rejected) {
    return {status, contractStatus: null, note: noteRaw || null};
  }

  const contractStatus = toCode(
    CONTRACT_STATUS_CODES,
    payload["contractStatus"],
  );
  if (contractStatus == null) {
    throw new HttpsError(
      "invalid-argument",
      "Approuver une piece demande de dire quel statut elle justifie.",
    );
  }

  return {status, contractStatus, note: noteRaw || null};
}
