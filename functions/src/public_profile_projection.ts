/* eslint-disable linebreak-style */

import {isDeepStrictEqual} from "node:util";
import {onDocumentWritten} from "firebase-functions/v2/firestore";

import {db} from "./firebase";
import {LOW_CPU_REGION_OPTIONS} from "./function_runtime";
import {deriveBirthYearAndMinorStatus} from "./user_search_fields";
import {readProfileAccess, writeProfileAccess} from "./profile_access_sync";
import {
  findContactLeakFields,
  redactProjectionFreeText,
} from "./contact_redaction";
import {publishedContractStatus} from "./contract_status_proof";

const DIRECTORY_FIELDS = [
  "nom",
  "role",
  "photoProfil",
  "profilePublic",
  "allowMessages",
  "profileVerified",
  "profileVerificationStatus",
  "followers",
  "followings",
] as const;

const PUBLIC_PROFILE_FIELDS = [
  "country",
  "city",
  "region",
  "languages",
  "openToOpportunities",
  "bio",
  "position",
  "clubActuel",
  "nombreDeMatchs",
  "buts",
  "assistances",
  "performances",
  "nationalities",
  "positionCodes",
  "strongFoot",
  "heightCm",
  "weightKg",
  // contractStatus et contractEndDate ne sont volontairement pas ici : ils
  // n'entrent dans la projection que sur piece approuvee, par
  // applyPublishedContractStatus() plus bas. Les remettre dans cette liste
  // republierait un statut que personne n'a verifie.
  "currentClubName",
  // La provenance de la declaration, et non seulement le nom du club.
  //
  // C'est la moitie du garde-fou qui rend la delegation aux clubs tenable :
  // une declaration fausse doit etre attribuable publiquement, sinon il ne
  // reste que la confirmation du joueur. `clubAffiliation` etait ecrit sur le
  // document interne par confirmClubLink et publie nulle part, donc la
  // provenance n'existait pour personne, pas meme pour l'administration.
  //
  // Le document ne porte rien de prive : l'identifiant et le nom du club, qui
  // sont publics, l'identifiant du rattachement, qui n'ouvre aucun acces, et
  // le drapeau de provenance revoquee pose par la cascade. La branche mineur
  // ne le recopie volontairement pas : sa fiche est reduite aux faits
  // sportifs, et nommer son club y ajouterait une donnee de localisation.
  "clubAffiliation",
  "currentClubLevel",
  "currentSeason",
  "seasonHistory",
  "birthYear",
  "isSearchable",
  "clubLevel",
  "clubAgeCategories",
  "clubFederationId",
  "agentLicenceNumber",
  "agentLicenceCountry",
  "agentCountries",
  "playerProfile",
  "clubProfile",
  "agentProfile",
  "eventOrganizerProfile",
  "nomClub",
  "ligue",
  "entreprise",
  "nombreDeRecrutements",
  "team",
  "cvUrl",
  // Never a tokenized download URL -- always a non-tokenized gs:// reference
  // (see ownerPassportPhotoUrlChangeIsSafe in firestore.rules), exactly like
  // cvUrl just above. Copying the raw value here is safe for the same
  // reason cvUrl's presence here is safe: it cannot be fetched without going
  // through createPassportViewLink, which re-checks authorization itself.
  "passportPhotoUrl",
] as const;

const POSITION_SEARCH_LABELS: Record<string, string> = {
  GK: "gardien goalkeeper",
  CB: "defenseur central centre back",
  LB: "lateral gauche left back",
  RB: "lateral droit right back",
  DM: "milieu defensif defensive midfielder",
  CM: "milieu central central midfielder",
  AM: "milieu offensif attacking midfielder",
  LW: "ailier gauche left winger",
  RW: "ailier droit right winger",
  ST: "attaquant striker",
};

/**
 * Reads the stored birth date without exposing it. A malformed supplied date
 * is treated conservatively as a protected profile as well.
 * @param {unknown} value Private birth date.
 * @return {boolean} Whether the profile must be withheld as a minor/unknown.
 */
export function requiresMinorProtection(value: unknown): boolean {
  let date: Date | null = null;
  if (value && typeof (value as {toDate?: unknown}).toDate === "function") {
    date = (value as {toDate: () => Date}).toDate();
  } else if (value instanceof Date) {
    date = value;
  } else if (typeof value === "string") {
    const parsed = new Date(value);
    if (!Number.isNaN(parsed.getTime())) date = parsed;
  }
  if (!date || Number.isNaN(date.getTime())) return value != null;

  const now = new Date();
  let age = now.getUTCFullYear() - date.getUTCFullYear();
  const beforeBirthday = now.getUTCMonth() < date.getUTCMonth() ||
    (now.getUTCMonth() === date.getUTCMonth() &&
      now.getUTCDate() < date.getUTCDate());
  if (beforeBirthday) age--;
  return age < 18;
}

/**
 * Normalizes a value for prefix search.
 * @param {unknown} value Raw value.
 * @return {string} Search text.
 */
function normalizeSearchText(value: unknown): string {
  return String(value ?? "")
    .normalize("NFD")
    .replace(/[\u0300-\u036f]/g, "")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

/**
 * Builds bounded word prefixes.
 * @param {FirebaseFirestore.DocumentData} source User data.
 * @return {string[]} Prefixes.
 */
function buildSearchPrefixes(source: FirebaseFirestore.DocumentData): string[] {
  const searchableValues = [
    source.nom,
    source.role,
    source.position,
    source.team,
    source.clubActuel,
    source.currentClubName,
    source.city,
    source.region,
    source.country,
    source.bio,
    ...(Array.isArray(source.positionCodes) ? source.positionCodes : []),
    ...(Array.isArray(source.positionCodes) ? source.positionCodes
      .map((code: unknown) => POSITION_SEARCH_LABELS[String(code)] ?? "") : []),
    ...(Array.isArray(source.nationalities) ? source.nationalities : []),
  ];
  const tokens = [...new Set(searchableValues.flatMap((value) =>
    normalizeSearchText(value).split(" ").filter(Boolean)))];
  const prefixes = new Set<string>();
  // Keep each complete searchable word first. Previously long names and the
  // first profile fields could consume all 200 slots before a club, locality
  // or football position label got even one entry.
  for (const token of tokens) {
    prefixes.add(token.slice(0, 24));
    if (prefixes.size >= 200) return [...prefixes];
  }
  // Distribute partial prefixes across all fields instead of exhausting the
  // budget one word at a time. Short queries remain useful for later fields.
  for (let length = 1; length <= 24; length++) {
    for (const token of tokens) {
      if (length > token.length) continue;
      prefixes.add(token.slice(0, length));
      if (prefixes.size >= 200) return [...prefixes];
    }
  }
  return [...prefixes];
}

/**
 * Copies an allow-listed field when it exists on the source document.
 * @param {FirebaseFirestore.DocumentData} source Full internal user document.
 * @param {FirebaseFirestore.DocumentData} target Public projection.
 * @param {string} field Field to copy.
 */
function copyField(
  source: FirebaseFirestore.DocumentData,
  target: FirebaseFirestore.DocumentData,
  field: string,
): void {
  if (Object.prototype.hasOwnProperty.call(source, field) &&
      source[field] !== undefined) {
    target[field] = source[field];
  }
}

/**
 * Si le dossier est entre dans le circuit d'examen.
 *
 * C'est la decision de publication, et la seule. Jusqu'ici un compte adulte
 * actif etait projete par defaut (`profilePublic !== false`), ce qui etait
 * sans danger tant que chaque compte existait parce qu'un administrateur
 * l'avait cree : l'invitation etait la decision. Des lors que des clubs
 * enrolent eux-memes leurs joueurs, la decision doit redevenir explicite,
 * faute de quoi chaque fiche declaree devient publique au passage.
 *
 * Trois etats comptent comme soumis, et le troisieme est une tolerance de
 * transition :
 *
 * - `profileSubmittedAt` present : le proprietaire a soumis son dossier. C'est
 *   le chemin normal, et la regle canSubmitOwnProfileForReview() en est la
 *   seule porte d'ecriture.
 * - `profileVerified` vrai, ou le statut « verified » : l'administration a
 *   tranche, ce qui vaut mieux qu'une soumission.
 * - le statut « pending » : l'etat dans lequel tombe un profil verifie que son
 *   proprietaire vient de modifier. Ces comptes avaient soumis avant que ce
 *   champ existe, et les depublier au deploiement serait une regression
 *   gratuite.
 *
 * « rejected » n'est volontairement pas de la liste : un dossier refuse a ete
 * decide, et decide contre. Et un compte « unverified » sans date de
 * soumission n'a jamais rien demande, ce qui est exactement le cas que cette
 * fonction existe pour fermer.
 *
 * @param {FirebaseFirestore.DocumentData} source Document utilisateur interne.
 * @return {boolean} Si le profil peut etre publie.
 */
export function hasSubmittedProfileForReview(
  source: FirebaseFirestore.DocumentData,
): boolean {
  if (source.profileSubmittedAt != null) return true;
  if (source.profileVerified === true) return true;
  const status = String(source.profileVerificationStatus ?? "")
    .trim()
    .toLowerCase();
  return status === "pending" || status === "verified";
}

/**
 * Si une fiche etait publiee avant que la soumission devienne la porte.
 *
 * Pose a cote de hasSubmittedProfileForReview() parce que c'est sa transition,
 * et que les deux doivent se lire ensemble : celle-la decide de la
 * publication, celle-ci dit qui a deja ete publie sous l'ancienne regle.
 *
 * La regle est celle que le lot L2 enonce lui-meme : jusqu'ici chaque compte
 * existait parce qu'un administrateur l'avait cree, donc l'invitation etait la
 * decision de publication. Un compte cree avant le rattrapage garde donc sa
 * fiche, un compte cree apres passe par la porte.
 *
 * Trois refus, et chacun porte une raison :
 *
 * - un dossier deja soumis n'a rien a rattraper, et le redater effacerait un
 *   delai de traitement reel ;
 * - un dossier « rejected » a ete decide, et decide contre ;
 * - un compte cree apres l'instant de reference arrive apres la fermeture de
 *   la porte, ce qui est tout l'objet du lot : un joueur declare par un club
 *   attend sa propre confirmation.
 *
 * Aucune visibilite nouvelle n'est accordee ici. authDisabled, estActif et la
 * branche mineur sont evalues avant la soumission dans
 * buildPublicProfileProjection, donc un compte desactive, inactif ou mineur
 * reste exactement ou il etait.
 *
 * @param {FirebaseFirestore.DocumentData} source Document utilisateur.
 * @param {Date} startedAt Instant du premier passage du rattrapage.
 * @return {boolean} Si ce compte doit etre considere comme soumis.
 */
export function shouldGrandfatherSubmission(
  source: FirebaseFirestore.DocumentData,
  startedAt: Date,
): boolean {
  if (source.profileSubmittedAt != null) return false;
  if (source.profileSubmissionRequired === true ||
    source.provisionedBy?.kind === "club") return false;

  const status = String(source.profileVerificationStatus ?? "")
    .trim()
    .toLowerCase();
  if (status === "rejected") return false;

  const created = source.dateInscription;
  if (created != null &&
    typeof (created as {toDate?: unknown}).toDate === "function") {
    const date = (created as {toDate: () => Date}).toDate();
    if (!Number.isNaN(date.getTime()) &&
      date.getTime() > startedAt.getTime()) {
      return false;
    }
  }

  return true;
}

/**
 * Publie le statut contractuel, et seulement sur piece approuvee.
 *
 * La decision elle-meme vit dans contract_status_proof.ts, qui en est la
 * seule autorite ; ce qui se passe ici est l'ecriture de ses deux champs.
 *
 * Rien n'est ecrit quand il n'y a rien a publier : pas de chaine vide, pas de
 * mention « non verifie ». Un champ absent ne ment pas, la ou une etiquette
 * prudente inquiete le recruteur et devalorise le joueur, et c'est ce que le
 * document de conception demande en toutes lettres.
 *
 * @param {FirebaseFirestore.DocumentData} source Document utilisateur.
 * @param {FirebaseFirestore.DocumentData} projection Projection en cours.
 */
function applyPublishedContractStatus(
  source: FirebaseFirestore.DocumentData,
  projection: FirebaseFirestore.DocumentData,
): void {
  const published = publishedContractStatus(source);
  if (published == null) return;
  projection.contractStatus = published.contractStatus;
  if (published.contractEndDate !== undefined) {
    projection.contractEndDate = published.contractEndDate;
  }
}

/**
 * Builds the only user shape mobile clients may read for another account.
 * Private profiles keep a small messaging directory identity; their profile,
 * CV reference, social graph and account administration data are omitted.
 *
 * @param {string} uid User ID.
 * @param {FirebaseFirestore.DocumentData} source Full internal user document.
 * @param {boolean} isMinor Whether the private birth date requires protection.
 * @return {FirebaseFirestore.DocumentData|null} Projection or null if hidden.
 */
export function buildPublicProfileProjection(
  uid: string,
  source: FirebaseFirestore.DocumentData,
  isMinor = false,
): FirebaseFirestore.DocumentData | null {
  if (source.authDisabled === true || source.estActif === false) return null;
  if (isMinor) {
    if (
      source.minorProfileApproved !== true || source.profilePublic !== true
    ) {
      return null;
    }
    const minorMediaAllowed = source.minorMediaConsentApproved === true &&
      source.minorMediaPurgePending !== true;
    const minorProjection: FirebaseFirestore.DocumentData = {
      uid,
      nom: source.nom,
      role: "joueur",
      profilePublic: true,
      isMinorProfile: true,
      minorMediaConsentApproved: minorMediaAllowed,
      allowMessages: false,
      profileVerified: false,
      profileVerificationStatus: "unverified",
      isSearchable: source.isSearchable === true,
      openToOpportunities: source.openToOpportunities === true,
      directoryPrefixes: [],
    };
    for (const field of [
      "positionCodes",
      "nationalities",
      "birthYear",
      "clubLevel",
      "currentClubLevel",
    ]) copyField(source, minorProjection, field);
    if (minorMediaAllowed) {
      copyField(source, minorProjection, "photoProfil");
      copyField(source, minorProjection, "cvUrl");
      copyField(source, minorProjection, "passportPhotoUrl");
    }
    redactProjectionFreeText(minorProjection);
    minorProjection.searchPrefixes = buildSearchPrefixes({
      positionCodes: source.positionCodes,
      nationalities: source.nationalities,
    });
    return minorProjection;
  }

  // Aucune projection avant soumission du dossier. Un profil non soumis
  // n'existe pas publiquement : il n'est ni liste dans l'annuaire, ni
  // consultable par son uid, ni joignable par messagerie, puisque
  // canReceiveMessages() exige justement l'existence de cette projection.
  //
  // La branche mineur au-dessus n'a pas besoin de ce controle : elle exige
  // deja minorProfileApproved, qui est une decision d'administration, donc une
  // decision de publication plus forte que la soumission.
  if (!hasSubmittedProfileForReview(source)) return null;

  const projection: FirebaseFirestore.DocumentData = {uid};
  for (const field of DIRECTORY_FIELDS) copyField(source, projection, field);
  projection.emailVerified = source.emailVerified === true;
  projection.isMinorProfile = false;

  const isPublic = source.profilePublic !== false;
  projection.profilePublic = isPublic;
  projection.allowMessages = source.allowMessages !== false;
  if (isPublic) {
    for (const field of PUBLIC_PROFILE_FIELDS) {
      copyField(source, projection, field);
    }
    applyPublishedContractStatus(source, projection);
  }

  // Le retrait des coordonnees precede la construction des index de
  // recherche, et les index se construisent sur la projection expurgee et non
  // sur `source`.
  //
  // Un numero retire du champ mais laisse dans `searchPrefixes` resterait
  // trouvable en tapant ce numero dans la recherche : le champ serait propre
  // et l'annuaire repondrait quand meme. Chercher un joueur par son numero
  // est precisement le contournement que ce controle existe pour fermer.
  //
  // Le verdict n'est volontairement pas reporte ici. Il se calcule a part,
  // dans syncPublicProfile, et s'ecrit sur le document interne : la
  // projection est lisible par tout le monde, et le fait qu'un utilisateur
  // ait tente de publier son numero releve de la moderation.
  redactProjectionFreeText(projection);
  projection.directoryPrefixes = buildSearchPrefixes({nom: projection.nom});
  if (isPublic) {
    projection.searchPrefixes = buildSearchPrefixes(projection);
  } else {
    projection.isSearchable = false;
  }
  return projection;
}

/**
 * Whether a user write changes any value visible in the projection.
 * @param {string} uid User ID.
 * @param {FirebaseFirestore.DocumentData|null} before Previous user data.
 * @param {FirebaseFirestore.DocumentData|null} after Current user data.
 * @return {boolean} Whether the public projection changed.
 */
export function publicProfileChanged(
  uid: string,
  before: FirebaseFirestore.DocumentData | null,
  after: FirebaseFirestore.DocumentData | null,
): boolean {
  const oldProjection = before ?
    buildPublicProfileProjection(uid, before, before.isMinorProfile === true) :
    null;
  const newProjection = after ?
    buildPublicProfileProjection(uid, after, after.isMinorProfile === true) :
    null;
  const oldProtectionState = before ? [
    before.authDisabled === true,
    before.estActif === false,
    before.profilePublic === false,
    before.minorProfileApproved === true,
    before.isMinorProfile === true,
    before.minorProtectionRequired === true,
    before.minorMediaConsentApproved === true,
    before.minorMediaPurgePending === true,
  ] : null;
  const newProtectionState = after ? [
    after.authDisabled === true,
    after.estActif === false,
    after.profilePublic === false,
    after.minorProfileApproved === true,
    after.isMinorProfile === true,
    after.minorProtectionRequired === true,
    after.minorMediaConsentApproved === true,
    after.minorMediaPurgePending === true,
  ] : null;
  // Le verdict de retrait entre dans la comparaison, sans quoi le
  // signalement ne serait jamais ecrit dans le cas le plus courant.
  //
  // Une biographie « Attaquant rapide » qui devient « Attaquant rapide
  // 76123456 » produit la meme projection expurgee qu'avant : le document
  // public est protege, mais publicProfileChanged repondait faux, la
  // synchronisation ne tournait pas, et l'administration n'apprenait rien.
  // Le verdict est la seule chose qui ait change, donc il doit etre ce que
  // l'on compare.
  const oldLeaks = before ? findContactLeakFields(before) : null;
  const newLeaks = after ? findContactLeakFields(after) : null;
  // Pre-backfill edits on grandfathered unverified adult accounts: both
  // buildPublicProfileProjection calls return null before profileSubmittedAt
  // is stamped. Compare the would-be projections so syncPublicProfile can
  // apply inline grandfathering and propagate the edit instead of dropping it.
  let grandfatheredProjectionChanged = false;
  if (
    before &&
    after &&
    oldProjection === null &&
    newProjection === null &&
    after.profileSubmissionRequired !== true &&
    !hasSubmittedProfileForReview(after)
  ) {
    const syntheticBefore = buildPublicProfileProjection(uid, {
      ...before,
      profileSubmittedAt: before.dateInscription ?? 1,
    });
    const syntheticAfter = buildPublicProfileProjection(uid, {
      ...after,
      profileSubmittedAt: after.dateInscription ?? 1,
    });
    grandfatheredProjectionChanged = !isDeepStrictEqual(
      syntheticBefore,
      syntheticAfter,
    );
  }
  return !isDeepStrictEqual(oldProjection, newProjection) ||
    grandfatheredProjectionChanged ||
    !isDeepStrictEqual(oldProtectionState, newProtectionState) ||
    !isDeepStrictEqual(oldLeaks, newLeaks);
}

/**
 * Synchronizes one projection from the internal user document.
 * @param {string} uid User ID.
 */
export async function syncPublicProfile(
  uid: string,
): Promise<void> {
  const userRef = db.collection("users").doc(uid);
  const ref = db.collection("public_profiles").doc(uid);
  await db.runTransaction(async (tx) => {
    // Reading the current user in the same transaction prevents an older
    // trigger or backfill page from restoring stale public data.
    const user = await tx.get(userRef);
    const contact = await tx.get(userRef.collection("private").doc("contact"));
    const userData = user.data() ?? {};
    const previousProjection = await tx.get(ref);
    const related = await readProfileAccess(tx, uid);
    // Preserve an existing public/directory identity in the very write that
    // activates the new gate, before any scheduled backfill can run.
    const now = new Date();
    if (user.exists && previousProjection.exists &&
      shouldGrandfatherSubmission(userData, now)) {
      userData.profileSubmittedAt = userData.dateInscription ?? now;
      tx.update(userRef, {
        profileSubmittedAt: userData.profileSubmittedAt,
        profileSubmissionGrandfathered: true,
      });
    }
    const birthDate = contact.data()?.birthDate;
    const age = deriveBirthYearAndMinorStatus(birthDate);
    const isMinor = age?.isMinor === true ||
      (age == null && (birthDate != null ||
        userData.isMinorProfile === true ||
        userData.minorProtectionRequired === true));
    const projection = user.exists ?
      buildPublicProfileProjection(
        uid,
        userData,
        isMinor,
      ) : null;
    if (user.exists && userData.isMinorProfile !== isMinor) {
      // The scheduled v5 backfill also materializes this marker on legacy
      // user documents. Storage and CV access fail closed until it is set.
      tx.set(userRef, {isMinorProfile: isMinor}, {merge: true});
    }

    // Signalement de moderation, sur le document interne et non sur la
    // projection : users/ est en lecture proprietaire et administration, ce
    // qui est exactement la bonne audience pour « cet utilisateur a tente de
    // publier des coordonnees ».
    //
    // Reecrit seulement quand le verdict change. La fonction est declenchee
    // par une ecriture sur ce meme document, donc une ecriture
    // inconditionnelle la relancerait ; la garde d'egalite ferme la boucle,
    // et ces deux champs n'entrent dans aucun des calculs que
    // publicProfileChanged compare, donc le tour suivant s'arrete de
    // lui-meme.
    if (user.exists) {
      const leaks = findContactLeakFields(userData);
      const storedLeaks = Array.isArray(userData.contactLeakFields) ?
        userData.contactLeakFields : [];
      if (!isDeepStrictEqual(leaks, storedLeaks)) {
        tx.set(
          userRef,
          {contactLeakFields: leaks, contactLeakFlagged: leaks.length > 0},
          {merge: true},
        );
      }
    }
    if (projection) tx.set(ref, projection);
    else tx.delete(ref);
    writeProfileAccess(tx, uid, {
      ...userData, isMinorProfile: user.exists ? isMinor : true,
    }, related);
  });
}

/** Keeps the public projection synchronized with every internal user write. */
export const syncPublicProfileOnUserWrite = onDocumentWritten(
  {
    ...LOW_CPU_REGION_OPTIONS,
    document: "users/{uid}",
  },
  async (event) => {
    if (!publicProfileChanged(
      event.params.uid,
      event.data?.before.data() ?? null,
      event.data?.after.data() ?? null,
    )) return;
    await syncPublicProfile(event.params.uid);
  },
);

/** Re-evaluates visibility whenever the private birth date changes. */
export const syncPublicProfileOnContactWrite = onDocumentWritten(
  {
    ...LOW_CPU_REGION_OPTIONS,
    document: "users/{uid}/private/contact",
  },
  async (event) => {
    if (!event.data?.after?.exists && !event.data?.before?.exists) return;
    const beforeBirthDate = event.data?.before?.get("birthDate");
    const wasBirthDateRecorded = beforeBirthDate != null;
    const userRef = db.collection("users").doc(event.params.uid);
    await db.runTransaction(async (tx) => {
      const user = await tx.get(userRef);
      const contact = await tx.get(
        userRef.collection("private").doc("contact"),
      );
      const birthDate = contact.data()?.birthDate;
      const protectionRequired = requiresMinorProtection(birthDate) ||
      (birthDate == null && (wasBirthDateRecorded ||
        user.data()?.minorProtectionRequired === true));
      if (
        user.exists &&
      user.data()?.minorProtectionRequired !== protectionRequired
      ) {
        tx.update(userRef, {minorProtectionRequired: protectionRequired});
      }
    });
    await syncPublicProfile(event.params.uid);
  },
);
