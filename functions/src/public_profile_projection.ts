/* eslint-disable linebreak-style */

import {isDeepStrictEqual} from "node:util";
import {Timestamp} from "firebase-admin/firestore";
import {onDocumentWritten} from "firebase-functions/v2/firestore";

import {db, fieldValue} from "./firebase";
import {unpublishedManagedPlayer} from "./account_access";
import {LOW_CPU_REGION_OPTIONS} from "./function_runtime";
import {
  contactAgeChanged,
  deriveBirthYearAndMinorStatus,
} from "./user_search_fields";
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

/** Eligibility for the adult public projection and its protected documents.
 * Older already-published records lack profileSubmissionRequired. Retain
 * those identities until a review decision is recorded.
 * @param {FirebaseFirestore.DocumentData} source Internal user document.
 * @return {boolean} Whether the adult profile may be published.
 */
export function hasSubmittedProfileForReview(
  source: FirebaseFirestore.DocumentData,
): boolean {
  if (source.accountErasurePending === true ||
      unpublishedManagedPlayer(source)) return false;
  const status = String(source.profileVerificationStatus ?? "")
    .trim().toLowerCase();
  if (source.isMinorProfile === true && source.minorProfileApproved === true &&
      source.profileSubmittedAt != null) return true;
  if (status === "rejected" || status === "pending") return false;
  if (source.profileVerified === true || status === "verified") return true;
  return source.profileSubmissionRequired !== true &&
    source.profileSubmittedAt != null;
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
  if (source.profileSubmittedAt != null || unpublishedManagedPlayer(source)) {
    return false;
  }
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

/** Closed set of reasons an adult profile is withheld from third parties.
 * Each one maps to its own explicit, localized message on the client -- see
 * ProfileWithholdReason in lib/models/profile_withhold_reason.dart. The
 * minor branch never produces one of these: see the isMinor guard in
 * buildPublicProfileProjection for why its withholding stays a true
 * absence instead. */
export type ProfileWithholdReason =
  | "account_disabled"
  | "pending_review"
  | "rejected"
  | "not_submitted";

/**
 * Builds the minimal document written in place of the old delete-on-hide,
 * for an adult profile only -- see the isMinor guard in
 * buildPublicProfileProjection for why a minor's withholding must stay a
 * true absence instead. Carries only the reason a third party cannot see
 * this profile -- never a factual field -- so the document's mere existence
 * cannot leak anything that the full projection itself would not already
 * have published. isMinorProfile/allowMessages are always set (never left
 * absent) because firestore.rules dot-accesses them unconditionally on
 * `public_profiles/{userId}` (the get/list rules' age gate, and
 * canReceiveMessages()) -- an absent field there is an evaluation error, not
 * a default.
 * @param {string} uid User ID.
 * @param {ProfileWithholdReason} reason Why this profile is withheld.
 * @param {string} [role] Public role, when known.
 * @return {FirebaseFirestore.DocumentData} Tombstone projection.
 */
export function withheldProjection(
  uid: string,
  reason: ProfileWithholdReason,
  role?: string,
): FirebaseFirestore.DocumentData {
  const tombstone: FirebaseFirestore.DocumentData = {
    uid,
    profileState: "withheld",
    profileWithholdReason: reason,
    isMinorProfile: false,
    allowMessages: false,
  };
  if (role !== undefined) tombstone.role = role;
  return tombstone;
}

/**
 * Narrows the generic "not submitted for review" gate into the specific
 * reason a third party should be told, for an adult profile.
 * @param {FirebaseFirestore.DocumentData} source Internal user document.
 * @return {ProfileWithholdReason} The adult-specific withhold reason.
 */
function resolveAdultWithholdReason(
  source: FirebaseFirestore.DocumentData,
): ProfileWithholdReason {
  const status = String(source.profileVerificationStatus ?? "")
    .trim().toLowerCase();
  if (status === "pending") return "pending_review";
  if (status === "rejected") return "rejected";
  return "not_submitted";
}

/**
 * Builds the only user shape mobile clients may read for another account.
 * Private profiles keep a small messaging directory identity; their profile,
 * CV reference, social graph and account administration data are omitted.
 *
 * Returns null only for the minor branch: a minor's withholding (not yet
 * approved, or masked by the owner) must stay indistinguishable from "no
 * projection at all" to any reader who is not a verified recruiter --
 * firestore.rules' `allow get`/`allow list` on public_profiles let a null
 * `resource` through unconditionally (see the comment there), but gate a
 * *present* document's minor branch to `isVerifiedRecruiter()`. Writing a
 * tombstone here would leak the mere existence of an unapproved minor
 * profile to every other signed-in reader. The adult branch has no such
 * audience split, so it always returns a tombstone instead of null -- see
 * withheldProjection().
 *
 * @param {string} uid User ID.
 * @param {FirebaseFirestore.DocumentData} source Full internal user document.
 * @param {boolean} isMinor Whether the private birth date requires protection.
 * @return {FirebaseFirestore.DocumentData|null} Projection, withheld-adult
 *   tombstone, or null (minor branch only).
 */
export function buildPublicProfileProjection(
  uid: string,
  source: FirebaseFirestore.DocumentData,
  isMinor = false,
): FirebaseFirestore.DocumentData | null {
  if (source.accountErasurePending === true ||
      unpublishedManagedPlayer(source)) return null;
  const role = typeof source.role === "string" ? source.role : undefined;
  if (isMinor) {
    if (source.authDisabled === true || source.estActif === false) {
      return null;
    }
    if (
      source.minorProfileApproved !== true || source.profilePublic !== true
    ) {
      return null;
    }
    const minorMediaAllowed = source.minorMediaConsentApproved === true &&
      source.minorMediaPurgePending !== true;
    const minorProjection: FirebaseFirestore.DocumentData = {
      uid,
      profileState: "published",
      nom: source.nom,
      role: "joueur",
      profilePublic: true,
      isMinorProfile: true,
      isManagedProfile: source.isManagedProfile === true,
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

  if (source.authDisabled === true || source.estActif === false) {
    return withheldProjection(uid, "account_disabled", role);
  }

  // Aucune projection avant soumission du dossier. Un profil non soumis
  // n'existe pas publiquement : il n'est ni liste dans l'annuaire, ni
  // consultable par son uid, ni joignable par messagerie, puisque
  // canReceiveMessages() exige justement l'existence de cette projection.
  //
  // La branche mineur au-dessus n'a pas besoin de ce controle : elle exige
  // deja minorProfileApproved, qui est une decision d'administration, donc une
  // decision de publication plus forte que la soumission.
  if (!hasSubmittedProfileForReview(source)) {
    return withheldProjection(uid, resolveAdultWithholdReason(source), role);
  }

  const projection: FirebaseFirestore.DocumentData = {
    uid,
    profileState: "published",
  };
  for (const field of DIRECTORY_FIELDS) copyField(source, projection, field);
  projection.emailVerified = source.emailVerified === true;
  projection.isMinorProfile = false;
  // Pilote, cote mobile, le basculement vers le contact medie
  // (contact_intakes) plutot qu une messagerie directe : voir
  // targetIsManagedProfile() dans firestore.rules et son usage dans
  // chat_repository.dart.
  projection.isManagedProfile = source.isManagedProfile === true;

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

/** Compare persisted projection content, including any unexpected fields.
 * @param {FirebaseFirestore.DocumentData|undefined} stored Stored snapshot.
 * @param {FirebaseFirestore.DocumentData|null} expected Recomputed projection.
 * @return {boolean} True if no write is necessary.
 */
export function projectionIsCurrent(
  stored: FirebaseFirestore.DocumentData | undefined,
  expected: FirebaseFirestore.DocumentData | null,
): boolean {
  if (!stored || !expected) return !stored && !expected;
  const {updatedAt, ...content} = stored;
  return updatedAt instanceof Timestamp && isDeepStrictEqual(content, expected);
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
  if (!isDeepStrictEqual(before?.profileSubmittedAt,
    after?.profileSubmittedAt)) return true;
  const oldProjection = before ?
    buildPublicProfileProjection(uid, before, before.isMinorProfile === true) :
    null;
  const newProjection = after ?
    buildPublicProfileProjection(uid, after, after.isMinorProfile === true) :
    null;
  const protection = (data: FirebaseFirestore.DocumentData | null) => data && [
    unpublishedManagedPlayer(data),
    data.accountErasurePending === true,
    data.authDisabled === true,
    data.estActif === false,
    data.profilePublic === false,
    data.minorProfileApproved === true,
    data.isMinorProfile === false,
    data.isMinorProfile === true,
    data.minorProtectionRequired === true,
    data.minorMediaConsentApproved === true,
    data.minorMediaPurgePending === true,
  ];
  const oldProtectionState = protection(before);
  const newProtectionState = protection(after);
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
  // buildPublicProfileProjection calls are withheld (a "not_submitted"
  // tombstone for an adult, or null for a minor) before profileSubmittedAt
  // is stamped. Compare the would-be projections so syncPublicProfile can
  // apply inline grandfathering and propagate the edit instead of dropping it.
  const oldWithheld = oldProjection === null ||
    oldProjection.profileState === "withheld";
  const newWithheld = newProjection === null ||
    newProjection.profileState === "withheld";
  let grandfatheredProjectionChanged = false;
  if (
    before &&
    after &&
    oldWithheld &&
    newWithheld &&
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
    if (user.exists && userData.profileSubmissionRequired === true &&
      userData.profileSubmittedAt != null && userData.isMinorProfile !== true &&
      userData.profileVerified !== true &&
      (!userData.profileVerificationStatus ||
        userData.profileVerificationStatus === "unverified") &&
      !userData.profileVerificationUpdatedAt) {
      userData.profileVerificationStatus = "pending";
      tx.update(userRef, {profileVerificationStatus: "pending"});
    }
    const now = new Date();
    if (user.exists && previousProjection.exists &&
      previousProjection.get("profileState") !== "withheld" &&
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
    // projection is null when the user document does not exist (real
    // account deletion) or for a withheld minor (see the isMinor guard in
    // buildPublicProfileProjection) -- both delete. A withheld adult is
    // still a document, carrying only its withhold reason.
    if (!projectionIsCurrent(previousProjection.data(), projection)) {
      if (projection) {
        tx.set(ref, {...projection, updatedAt: fieldValue.serverTimestamp()});
      } else {
        tx.delete(ref);
      }
    }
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
    retry: true,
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
    retry: true,
  },
  async (event) => {
    if (!event.data?.after?.exists && !event.data?.before?.exists) return;
    if (!contactAgeChanged(event.data)) return;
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
