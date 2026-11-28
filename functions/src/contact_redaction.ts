/* eslint-disable linebreak-style */

import {stripInvisibleCharacters} from "./notification_text";

/**
 * Retrait des coordonnees des champs libres avant publication.
 *
 * Pourquoi ce module existe. Le telephone et l'adresse e-mail sont absents de
 * toute surface publique : hors de la projection, hors de toEmbeddedMap(),
 * confines a users/{uid}/private/contact en lecture proprietaire et
 * administration. Rien n'empeche en revanche un utilisateur d'ecrire son
 * numero dans sa biographie, et c'est ce qu'il fera, non par malice mais parce
 * que c'est son interet immediat.
 *
 * L'enjeu depasse la vie privee. Le produit fait passer les prises de contact
 * par Adfoot : un numero dans une biographie annule cette intermediation
 * entierement, puisque le recruteur appelle directement. Ni la trace, ni la
 * protection d'un mineur, ni la justification des frais de dossier ne
 * survivent a cette ligne de texte.
 *
 * Ou le controle vit. Ici, c'est-a-dire du cote de la projection, parce
 * qu'elle est le seul ecrivain du document public : un champ qui ne passe pas
 * le controle ne sort simplement pas. Le document interne garde la valeur
 * saisie, donc rien n'est perdu et l'administration voit ce que l'utilisateur
 * a voulu publier.
 *
 * Ce que ce module ne fait pas, et qui est assume :
 *
 * - Il ne remplace pas un controle a la saisie. Un refus immediat avec un
 *   message qui dit pourquoi vaut mieux qu'une disparition silencieuse, mais
 *   il appartient au client et ne peut pas etre l'autorite : un client se
 *   contourne, cette fonction non.
 * - Il ne detecte pas les chiffres ecrits en lettres (« sept six un deux »)
 *   ni les translitterations inventives. C'est la limite connue, et c'est le
 *   role du signalement en moderation : la detection ferme la porte courante,
 *   l'humain traite ce qui passe au travers.
 * - Il ne juge pas d'intention. Un numero de licence a huit chiffres dans une
 *   biographie sera retire comme un numero de telephone. C'est le bon
 *   arbitrage : le champ dedie existe, la biographie n'est pas l'endroit.
 */

/** Champs libres publies dont le texte est controle avant projection. */
export const CONTACT_SCANNED_FIELDS = [
  "nom",
  "bio",
  "position",
  "performances",
  "clubActuel",
  "currentClubName",
  "nomClub",
  "ligue",
  "entreprise",
  "team",
  "city",
  "region",
] as const;

/**
 * Nombre de chiffres a partir duquel une suite devient un numero.
 *
 * Huit est la longueur d'un mobile malien. Le seuil est pose a sept pour
 * attraper les saisies partielles et les numeros fixes courts, sans descendre
 * jusqu'a six ou les annees collees et les cotes commencent a mordre.
 */
const PHONE_MIN_DIGITS = 7;

/**
 * Suites d'annees, neutralisees avant l'analyse des chiffres.
 *
 * « 2022-2023 » porte huit chiffres et serait lu comme un numero. Une saison
 * est precisement ce qu'une biographie de joueur contient, donc le faux
 * positif ne serait pas rare : il serait la regle.
 */
const YEAR_RANGE =
  /\b(?:19|20)\d{2}\s*(?:[-\u2013\u2014/]|\s+a\s+)\s*(?:19|20)?\d{2}\b/g;

/**
 * Suite de chiffres eventuellement ponctuee, candidate a etre un numero.
 *
 * Les separateurs admis couvrent les ecritures reelles : « 76 12 34 56 »,
 * « 76.12.34.56 », « 76-12-34-56 », « (+223) 76123456 ». Le nombre de
 * chiffres est compte ensuite, la longueur de la suite ne decidant rien par
 * elle-meme.
 */
const DIGIT_RUN = /\(?\+?\d[\d\s.\-()/]{3,}\d/g;

/** Adresse e-mail sous sa forme ordinaire. */
const EMAIL_PLAIN = /[\w.%+-]+@[\w-]+(?:\.[\w-]+)+/gi;

/**
 * Adresse e-mail dont l'arobase ou le point sont ecrits en mots.
 *
 * « nom (at) gmail.com », « nom arobase gmail point com ». C'est le
 * contournement le plus courant des que le premier controle se fait sentir.
 *
 * Le separateur final est obligatoire, et c'est ce qui rend ce motif
 * utilisable. Rendu optionnel, il faisait de « player at Real Madrid » une
 * adresse e-mail : un prefixe, le mot « at », un domaine, une extension. Une
 * biographie de joueur en anglais aurait ete expurgee a chaque phrase. Exiger
 * un point, « point » ou « dot » entre le domaine et l'extension demande au
 * texte de ressembler vraiment a une adresse, pas seulement d'en avoir la
 * forme grammaticale.
 */
const EMAIL_OBFUSCATED = new RegExp(
  [
    "[\\w.%+\\-]+",
    "\\s*(?:\\(|\\[)?\\s*\\b(?:at|arobase|arrobase)\\b\\s*(?:\\)|\\])?\\s*",
    "[\\w\\-]+",
    // eslint-disable-next-line max-len
    "(?:\\.(?!\\s)|\\s+\\.\\s+|\\s*(?:\\(|\\[)?\\s*\\b(?:point|dot)\\b\\s*(?:\\)|\\])?\\s*)",
    "[a-z]{2,6}\\b",
  ].join(""),
  "gi",
);

/**
 * Canaux de messagerie nommes.
 *
 * Un lien wa.me ou un « whatsapp 76... » contourne l'intermediation aussi
 * surement qu'un numero nu, et se lit comme une invitation explicite a sortir
 * de la plateforme.
 *
 * Seul le nom du canal est retire, pas ce qui le suit : l'identifiant qui
 * l'accompagne est de toute facon une suite de chiffres, que la passe
 * suivante traite. Manger le mot d'apres couterait des phrases entieres pour
 * ne rien gagner.
 */
const MESSAGING_HANDLE =
  /\b(?:wa\.me|t\.me|whats?app|telegram|viber|imo)\b/gi;

/** Remplacant insere a la place du texte retire. */
const PLACEHOLDER = "";

/**
 * Normalise le texte avant analyse, sans en changer le sens visible.
 *
 * Deux passes, et chacune ferme une evasion gratuite. Les caracteres
 * invisibles partent d'abord, sinon un numero seme d'espaces de largeur nulle
 * s'affiche comme un numero et ne se lit pas comme tel. NFKC ensuite, qui
 * ramene les chiffres pleine largeur et les variantes typographiques sur
 * leurs equivalents ASCII.
 *
 * @param {string} value Texte saisi.
 * @return {string} Texte normalise.
 */
function normalize(value: string): string {
  return stripInvisibleCharacters(value).normalize("NFKC");
}

/**
 * Compte les chiffres d'une chaine.
 * @param {string} value Chaine a mesurer.
 * @return {number} Nombre de chiffres.
 */
function countDigits(value: string): number {
  let total = 0;
  for (const char of value) {
    if (char >= "0" && char <= "9") total += 1;
  }
  return total;
}

/**
 * Resserre les espaces laisses par un retrait.
 * @param {string} value Texte deja expurge.
 * @return {string} Texte lisible.
 */
function tidy(value: string): string {
  return value
    .replace(/[ \t\u00a0]{2,}/g, " ")
    .replace(/\s+([,;.!?])/g, "$1")
    .replace(/^[\s,;:.-]+|[\s,;:.-]+$/g, "")
    .trim();
}

/**
 * Ce que l'appelant demande d'examiner, quand tout n'a pas de sens.
 *
 * Un seul reglage, et il ferme un faux positif precis : une remuneration est
 * le champ dont la raison d'etre est de porter un nombre, et « 1 500 000 FCFA
 * par mois » compte sept chiffres, donc le seuil telephonique l'emporterait
 * sur le sens du champ. Le reste des passes continue de s'y appliquer : une
 * adresse e-mail ou un identifiant de messagerie dans un champ de salaire
 * n'est jamais legitime.
 *
 * Exemption declaree, comme les deux du lot L3 -- le telephone et le compteur
 * de recrutements -- et non une tolerance implicite.
 */
export type ContactScanOptions = {
  /** Si une suite de chiffres est lue comme un numero. Vrai par defaut. */
  scanDigitRuns?: boolean;
};

/** Resultat de l'examen d'un champ. */
export type ContactScanResult = {
  /** Texte debarrasse de ce qui permettait un contact direct. */
  cleaned: string;
  /** Si quelque chose a ete retire. */
  redacted: boolean;
};

/**
 * Retire d'un texte libre ce qui permet un contact hors plateforme.
 *
 * L'ordre des passes compte. Les suites d'annees sont neutralisees d'abord,
 * sinon une saison serait lue comme un numero. Les adresses e-mail passent
 * avant les chiffres, sinon « nom2024@domaine.com » perdrait ses chiffres et
 * resterait une adresse valide.
 *
 * @param {unknown} value Valeur telle qu'elle vit sur le document interne.
 * @param {ContactScanOptions} options Passes a appliquer.
 * @return {ContactScanResult} Texte publiable et verdict.
 */
export function scanFreeText(
  value: unknown,
  options: ContactScanOptions = {},
): ContactScanResult {
  if (typeof value !== "string" || value.length === 0) {
    return {cleaned: typeof value === "string" ? value : "", redacted: false};
  }

  const source = normalize(value);
  let working = source;

  // Les annees sont mises de cote, puis remises telles quelles.
  //
  // Le marqueur est encadre par deux points de code de la zone a usage prive,
  // et non par des espaces : un index entoure d'espaces serait indistinguable
  // d'un nombre legitime du texte, et la restitution aurait remplace
  // « 5 buts » par le contenu de l'index 5, c'est-a-dire le plus souvent par
  // rien. La zone a usage prive n'apparait pas dans une saisie, NFKC ne la
  // touche pas, et aucune classe de separateurs admise par DIGIT_RUN ne la
  // contient. Des caracteres de controle auraient fait le meme travail, au
  // prix d'un fichier que grep tient pour binaire et que la regle
  // no-control-regex refuse.
  const preservedYears: string[] = [];
  working = working.replace(YEAR_RANGE, (match) => {
    preservedYears.push(match);
    return `\ue000${preservedYears.length - 1}\ue001`;
  });

  working = working.replace(EMAIL_PLAIN, PLACEHOLDER);
  working = working.replace(EMAIL_OBFUSCATED, PLACEHOLDER);
  working = working.replace(MESSAGING_HANDLE, PLACEHOLDER);
  if (options.scanDigitRuns !== false) {
    working = working.replace(DIGIT_RUN, (match) =>
      countDigits(match) >= PHONE_MIN_DIGITS ? PLACEHOLDER : match,
    );
  }

  working = working.replace(
    /\ue000(\d+)\ue001/g,
    (_match, index) => preservedYears[Number(index)] ?? "",
  );

  const cleaned = tidy(working);
  return {cleaned, redacted: cleaned !== tidy(source)};
}

/** Champs portant un identifiant metier (chiffres admis, e-mail/canal non). */
const NON_DIGIT_CONTACT_SCANNED_FIELDS = [
  "clubFederationId",
  "agentLicenceNumber",
] as const;

/**
 * Champs du document interne qui portaient des coordonnees.
 *
 * Volontairement separe de redactProjectionFreeText() : celui-la nettoie le
 * document public, celui-ci produit le signalement destine a
 * l'administration. Le verdict n'a rien a faire dans la projection, qui est
 * lisible par tout le monde : « cet utilisateur a tente de publier son
 * numero » est une information de moderation, pas une information de
 * profil.
 *
 * @param {Record<string, unknown>} source Document utilisateur interne.
 * @return {string[]} Champs concernes, tries.
 */
export function findContactLeakFields(
  source: Record<string, unknown>,
): string[] {
  const found: string[] = [];
  for (const field of CONTACT_SCANNED_FIELDS) {
    if (scanFreeText(source[field]).redacted) found.push(field);
  }
  for (const field of NON_DIGIT_CONTACT_SCANNED_FIELDS) {
    if (scanFreeText(source[field], {scanDigitRuns: false}).redacted) {
      found.push(field);
    }
  }
  for (const field of NESTED_CONTACT_FIELDS) {
    redactNestedText(source[field], field, found);
  }
  return found.sort();
}

/**
 * Applique le controle a tous les champs libres d'une projection.
 *
 * La projection est modifiee sur place : elle est construite juste avant, et
 * n'est encore lue par personne.
 *
 * @param {Record<string, unknown>} projection Projection en construction.
 * @return {string[]} Champs expurges, tries, pour le signalement.
 */
export function redactProjectionFreeText(
  projection: Record<string, unknown>,
): string[] {
  const redactedFields: string[] = [];
  for (const field of CONTACT_SCANNED_FIELDS) {
    if (!Object.prototype.hasOwnProperty.call(projection, field)) continue;
    const result = scanFreeText(projection[field]);
    if (!result.redacted) continue;
    redactedFields.push(field);
    if (result.cleaned.length > 0) {
      projection[field] = result.cleaned;
    } else {
      // Un champ vide publie une chaine vide la ou le client attend parfois
      // une absence. Le retirer dit la meme chose sans ambiguite, et le
      // signalement porte l'information utile a l'administration.
      delete projection[field];
    }
  }
  for (const field of NON_DIGIT_CONTACT_SCANNED_FIELDS) {
    if (!Object.prototype.hasOwnProperty.call(projection, field)) continue;
    const result = scanFreeText(projection[field], {scanDigitRuns: false});
    if (!result.redacted) continue;
    redactedFields.push(field);
    if (result.cleaned.length > 0) {
      projection[field] = result.cleaned;
    } else {
      delete projection[field];
    }
  }
  for (const field of NESTED_CONTACT_FIELDS) {
    if (projection[field] != null) {
      projection[field] = redactNestedText(
        projection[field], field, redactedFields,
      );
    }
  }
  return redactedFields.sort();
}

const NESTED_CONTACT_FIELDS = [
  "languages",
  "clubAffiliation", "currentSeason", "seasonHistory", "playerProfile",
  "clubProfile", "agentProfile", "eventOrganizerProfile",
];

// Only known technical identifier/enum keys are exempted from free-text
// scanning inside nested objects so arbitrary client-invented *Url/*Id keys
// inside legacy profile maps cannot smuggle direct contact details.
const NESTED_TECHNICAL_KEYS = new Set([
  "linkId",
  "clubUid",
  "playerUid",
  "status",
  "createdAt",
  "updatedAt",
  "declaredAt",
  "confirmedAt",
  "endedAt",
  "positionCodes",
  "clubLevel",
  "ageCategory",
  "countryCode",
  "provenanceRevoked",
]);

/**
 * Copy published nested text without modifying the private source.
 * @param {unknown} value Value to scan.
 * @param {string} path Published field path.
 * @param {string[]} found Changed field paths.
 * @return {unknown} Sanitized copy.
 */
function redactNestedText(
  value: unknown,
  path: string,
  found: string[],
): unknown {
  if (Array.isArray(value)) {
    return value.map((entry, index) =>
      redactNestedText(entry, `${path}.${index}`, found));
  }
  if (value && typeof value === "object") {
    // Firestore timestamps are values, never football free-text records.
    if (typeof (value as {toDate?: unknown}).toDate === "function" ||
      value instanceof Date) return value;
    return Object.fromEntries(Object.entries(value).map(([key, entry]) => [
      key,
      NESTED_TECHNICAL_KEYS.has(key) ? entry :
        redactNestedText(entry, path + "." + key, found),
    ]));
  }
  if (typeof value !== "string") return value;
  const result = scanFreeText(value);
  if (result.redacted) found.push(path);
  return result.redacted ? result.cleaned : value;
}
