/* eslint-disable linebreak-style */

/**
 * Le rattachement d'un joueur a un club, de la declaration a la cloture.
 *
 * Le club declare, le joueur confirme, et la fiche se publie sans qu'Adfoot
 * intervienne. C'est ce qui fait passer la charge de verification du nombre de
 * joueurs au nombre de clubs.
 *
 * **Le club n'ecrit jamais dans le document du joueur.** Ses declarations
 * vivent ici, dans `player_club_links`, qui est une zone de quarantaine : rien
 * de ce qu'il saisit ne touche le profil public avant confirmation. Ouvrir
 * l'ecriture du document d'un utilisateur a un tiers entrerait en collision
 * frontale avec l'invariant d'invalidation du badge verifie, qui suppose que
 * seul le proprietaire ou l'administration y touche.
 *
 * Aucune ecriture cliente n'est permise sur cette collection : tout passe par
 * les callables de ce fichier, qui sont les seuls a connaitre les transitions
 * autorisees.
 *
 * Le joueur peut mettre fin a son rattachement quand il veut, sans l'accord du
 * club. Le club peut contester, ce qui ouvre une exception pour
 * l'administration, jamais un blocage. C'est le point qui tient toute la ligne
 * de ce lot : un rattachement qu'on ne peut quitter qu'avec l'accord de celui
 * qu'on quitte n'est plus une plateforme.
 */

import {accountUnavailable} from "./account_access";
import {revokeVideoLinks} from "./video_media_revocation";
import {HttpsError, onCall} from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";
import {FieldPath} from "firebase-admin/firestore";
import {isDeepStrictEqual} from "node:util";

import {auth, db, fieldValue} from "./firebase";
import {scanFreeText} from "./contact_redaction";
import {
  isActiveAdminProfile,
  LOW_CPU_CALLABLE_OPTIONS,
  getString,
  isSafeDocumentId,
  isUserNotFound,
  normalizeRole,
} from "./admin_account_support";
import {resolveCallableAuth} from "./callable_auth";
import {
  CLUB_LINKS_COLLECTION,
  ENROLLER_ROLE,
  LINK_STATUS,
  OPEN_LINK_STATUSES,
  assertEnrollerCaller,
  readClubEnrollmentRight,
  toDate,
} from "./club_enrollment";
import {EMAIL_SECRETS} from "./email_delivery";
import {provisionAccountCore} from "./managed_accounts";
import {
  CLUB_LEVEL_CODES,
  MAX_NATIONALITIES,
  MAX_POSITION_CODES,
  POSITION_CODES,
  STRONG_FOOT_CODES,
  toCode,
  toCodeList,
  toCountryCodeList,
} from "./football_vocabulary";

// Les etats et le nom de la collection vivent dans club_enrollment.ts, qui
// est un module feuille : upload_session.ts en a besoin, et les lire depuis
// ici l'aurait fait importer un module qui importe managed_accounts.
export {LINK_STATUS} from "./club_enrollment";

const LINKS = CLUB_LINKS_COLLECTION;
const OPEN_STATUSES = OPEN_LINK_STATUSES;

// Approval to appear in a public directory is separate from confirmation
// of a squad place. Only the current club may resolve this name.
export const confirmedSquadName = onCall(
  LOW_CPU_CALLABLE_OPTIONS, async (request) => {
    const {uid} = await resolveCallableAuth(request);
    const id = getString(request.data, "linkId");
    if (!isSafeDocumentId(id)) {
      throw new HttpsError("invalid-argument", "Rattachement invalide.");
    }
    return db.runTransaction(async (tx) => {
      const [club, link] = await tx.getAll(
        db.collection("users").doc(uid), db.collection(LINKS).doc(id));
      const playerUid = link.get("playerUid");
      const unavailable = {nom: null};
      if (club.get("role") !== ENROLLER_ROLE ||
          club.get("authDisabled") !== false || club.get("estActif") !== true ||
          club.get("accountErasurePending") === true ||
          !readClubEnrollmentRight(club.data()).active ||
          link.get("clubUid") !== uid || link.get("reviewRequired") === true ||
          link.get("status") !== LINK_STATUS.confirmed ||
          !isSafeDocumentId(playerUid)) return unavailable;
      const player = await tx.get(db.collection("users").doc(playerUid));
      if (player.get("role") !== "joueur" ||
          player.get("clubAffiliation.linkId") !== id ||
          player.get("clubAffiliation.clubUid") !== uid ||
          player.get("isMinorProfile") !== false ||
          player.get("authDisabled") !== false ||
          player.get("estActif") !== true ||
          player.get("profilePublic") !== true ||
          player.get("profileVerificationStatus") === "rejected" ||
          player.get("accountErasurePending") === true) return unavailable;
      const blocks = await tx.getAll(db.doc("blocks/" + uid + "_" + playerUid),
        db.doc("blocks/" + playerUid + "_" + uid));
      if (blocks.some((block) => block.exists)) return unavailable;
      const name = getString(player.data() ?? {}, "nom").trim();
      return {nom: name && !scanFreeText(name).redacted ? name : null};
    });
  });

/**
 * Faits sportifs qu'un club peut declarer.
 *
 * Volontairement restreint a des champs qui existent deja et sont deja
 * mirrores entre les deux depots. Ajouter un fait footballistique traverse les
 * cinq endroits documentes dans CLAUDE.md, et ce lot n'a pas besoin d'en
 * ajouter un : ce que le club connait par coeur est deja modelise.
 *
 * `currentClubName` n'est pas dans cette liste et c'est voulu : il est deduit
 * du club declarant a la confirmation, et le laisser declarer librement
 * permettrait a un club de rattacher un joueur a un autre club que lui.
 *
 * @param {unknown} raw Charge utile du callable.
 * @return {Record<string, unknown>} Faits retenus, canonises.
 */
export function sanitizeDeclaredFacts(
  raw: unknown,
): Record<string, unknown> {
  const source = (typeof raw === "object" && raw !== null ?
    raw :
    {}) as Record<string, unknown>;
  const facts: Record<string, unknown> = {};

  const positionCodes = toCodeList(
    POSITION_CODES,
    source["positionCodes"],
    MAX_POSITION_CODES,
  );
  if (positionCodes.length > 0) facts["positionCodes"] = positionCodes;

  const nationalities = toCountryCodeList(
    source["nationalities"],
    MAX_NATIONALITIES,
  );
  if (nationalities.length > 0) facts["nationalities"] = nationalities;

  const strongFoot = toCode(STRONG_FOOT_CODES, source["strongFoot"]);
  if (strongFoot) facts["strongFoot"] = strongFoot;

  const clubLevel = toCode(CLUB_LEVEL_CODES, source["currentClubLevel"]);
  if (clubLevel) facts["currentClubLevel"] = clubLevel;

  // Un gabarit hors de ces bornes est une faute de saisie, pas un joueur. Le
  // refus silencieux vaut mieux qu'un refus global : le club corrige un seul
  // champ sans perdre le reste de sa declaration.
  const heightCm = Number(source["heightCm"]);
  if (Number.isFinite(heightCm) && heightCm >= 120 && heightCm <= 230) {
    facts["heightCm"] = Math.round(heightCm);
  }

  const weightKg = Number(source["weightKg"]);
  if (Number.isFinite(weightKg) && weightKg >= 30 && weightKg <= 150) {
    facts["weightKg"] = Math.round(weightKg);
  }

  return facts;
}

/**
 * Lit l'identite du club declarant, et son nom affichable.
 * @param {string} clubUid uid du club.
 * @return {Promise<{nom: string}>} Nom du club.
 */
async function loadClub(clubUid: string): Promise<{nom: string}> {
  const snapshot = await db.collection("users").doc(clubUid).get();
  if (!snapshot.exists) {
    throw new HttpsError("not-found", "Club introuvable.");
  }
  const data = snapshot.data() ?? {};
  if (normalizeRole(String(data["role"] ?? "")) !== "club") {
    throw new HttpsError(
      "failed-precondition",
      "Le declarant doit etre un compte club.",
    );
  }
  const nom = String(data["nomClub"] ?? data["nom"] ?? "").trim();
  return {nom};
}

/**
 * Lit le joueur vise, et refuse ce qui n'est pas un joueur rattachable.
 * @param {string} playerUid uid du joueur.
 * @return {Promise<Record<string, unknown>>} Document du joueur.
 */
async function loadPlayer(
  playerUid: string,
): Promise<Record<string, unknown>> {
  const snapshot = await db.collection("users").doc(playerUid).get();
  if (!snapshot.exists) {
    throw new HttpsError("not-found", "Joueur introuvable.");
  }
  const data = snapshot.data() ?? {};
  if (normalizeRole(String(data["role"] ?? "")) !== "joueur") {
    throw new HttpsError(
      "failed-precondition",
      "Seul un compte joueur peut etre rattache a un club.",
    );
  }
  if (accountUnavailable(data)) {
    throw new HttpsError("failed-precondition", "Ce compte est inactif.");
  }
  return data;
}

/**
 * Refuse un second rattachement en cours sur le meme joueur.
 *
 * Un joueur n'a qu'un club a la fois. Deux clubs qui le declarent est
 * exactement le litige que l'administration doit trancher, et le detecter ici
 * evite de le decouvrir sur une fiche qui affiche deux affiliations.
 *
 * @param {string} playerUid uid du joueur.
 * @param {string} clubUid uid du club declarant.
 * @param {FirebaseFirestore.Transaction} tx Transaction de declaration.
 * @return {Promise<void>} Rien, ou une erreur.
 */
async function assertNoOpenLink(
  playerUid: string,
  clubUid: string,
  tx: FirebaseFirestore.Transaction,
): Promise<void> {
  const existing = await tx.get(db
    .collection(LINKS)
    .where("playerUid", "==", playerUid)
    .where("status", "in", OPEN_STATUSES)
    .limit(1));

  if (existing.empty) return;

  const current = existing.docs[0].data();
  if (current["clubUid"] === clubUid) {
    throw new HttpsError(
      "already-exists",
      "Ce joueur est deja rattache a votre club.",
    );
  }
  throw new HttpsError(
    "failed-precondition",
    "Ce joueur est deja rattache a un autre club. Adfoot doit trancher " +
      "avant un nouveau rattachement.",
  );
}

/**
 * Un club propose un rattachement a un joueur qui a deja un compte.
 *
 * La seconde des deux entrees prevues : le joueur existe, donc rien n'est cree
 * sinon le rattachement, en attente de sa reponse. Aucun fait ne touche son
 * profil a cette etape.
 */
export const proposeClubLink = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const caller = await assertEnrollerCaller(request);
    const playerUid = getString(request.data, "playerUid");
    if (!isSafeDocumentId(playerUid)) {
      throw new HttpsError("invalid-argument", "playerUid est requis.");
    }

    // Un administrateur agit pour le compte d'un club, qu'il doit donc nommer.
    // Un club habilite ne peut declarer que pour lui-meme : laisser passer un
    // clubUid dans sa charge utile lui permettrait de declarer au nom d'un
    // autre club.
    const clubUid = caller.isAdmin ?
      getString(request.data, "clubUid") :
      caller.clubUid;
    if (!isSafeDocumentId(clubUid)) {
      throw new HttpsError(
        "invalid-argument",
        "clubUid est requis quand l'administration declare pour un club.",
      );
    }

    const club = await loadClub(clubUid);
    await loadPlayer(playerUid);

    const declaredFacts = sanitizeDeclaredFacts(request.data ?
      (request.data as Record<string, unknown>)["declaredFacts"] :
      null);

    const linkRef = db.collection(LINKS).doc();
    await db.runTransaction(async (tx) => {
      const playerRef = db.collection("users").doc(playerUid);
      const player = await tx.get(playerRef);
      const currentClub = await tx.get(db.collection("users").doc(clubUid));
      if (!currentClub.exists || currentClub.get("role") !== "club" ||
        accountUnavailable(currentClub.data())) {
        throw new HttpsError("permission-denied", "Club indisponible.");
      }
      if (!player.exists || accountUnavailable(player.data()) ||
        player.get("role") !== "joueur") {
        throw new HttpsError("failed-precondition", "Joueur indisponible.");
      }
      const clubEnrollment = readClubEnrollmentRight(currentClub.data());
      if (!caller.isAdmin && !clubEnrollment.active) {
        throw new HttpsError("permission-denied", "Habilitation inactive.");
      }
      await assertNoOpenLink(playerUid, clubUid, tx);
      // Serialise aussi deux propositions concurrentes sur un joueur.
      tx.update(playerRef, {clubLinkUpdatedAt: fieldValue.serverTimestamp()});
      tx.set(linkRef, {
        id: linkRef.id,
        clubUid,
        clubName: club.nom,
        playerUid,
        status: LINK_STATUS.declared,
        declaredFacts,
        // La reference de l'accord sous lequel cette declaration a ete faite.
        // C'est elle qui rend la cascade de revocation possible : retirer
        // l'habilitation d'un club doit pouvoir retrouver ce qu'il a declare.
        // Prise sur currentClub relu dans cette transaction, jamais sur
        // caller.enrollment : pour un admin agissant au nom du club, ce
        // dernier est toujours null (assertEnrollerCaller ne le peuple que
        // pour un appelant club), ce qui effacait silencieusement la
        // reference pour toute declaration faite par l'administration.
        declaredUnderAgreementRef: clubEnrollment.agreementRef,
        declaredAt: fieldValue.serverTimestamp(),
        declaredBy: caller.uid,
        declaredByAdmin: caller.isAdmin,
        updatedAt: fieldValue.serverTimestamp(),
      });
    });

    logger.info("club link proposed", {
      linkId: linkRef.id,
      clubUid,
      playerUid,
      byAdmin: caller.isAdmin,
    });

    return {
      success: true,
      code: "club_link_proposed",
      message: "Rattachement propose. Le joueur doit le confirmer.",
      data: {linkId: linkRef.id, status: LINK_STATUS.declared},
    };
  },
);

/**
 * Le joueur confirme le rattachement, et corrige au besoin.
 *
 * C'est le seul geste qui fait passer les faits declares dans son profil, et
 * c'est lui qui supprime le double travail : le joueur ne ressaisit rien, il
 * accepte ou corrige ce que le club a ecrit.
 *
 * Les corrections qu'il envoie remplacent les faits declares, champ par champ.
 * Il reste le dernier mot sur ce qui le concerne, et une correction ne
 * transforme pas le rattachement en litige : contester le rattachement
 * lui-meme est une autre action.
 */
export const confirmClubLink = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const {uid} = await resolveCallableAuth(request);
    const linkId = getString(request.data, "linkId");
    if (!isSafeDocumentId(linkId)) {
      throw new HttpsError("invalid-argument", "linkId est requis.");
    }

    const ref = db.collection(LINKS).doc(linkId);
    await db.runTransaction(async (tx) => {
      const snapshot = await tx.get(ref);
      if (!snapshot.exists) {
        throw new HttpsError("not-found", "Rattachement introuvable.");
      }
      const data = snapshot.data() ?? {};
      if (data["playerUid"] !== uid) {
        throw new HttpsError(
          "permission-denied",
          "Seul le joueur concerne peut confirmer son rattachement.",
        );
      }
      if (data["status"] !== LINK_STATUS.declared &&
      data["status"] !== LINK_STATUS.contested) {
        throw new HttpsError(
          "failed-precondition",
          "Ce rattachement n'est plus en attente de confirmation.",
        );
      }

      const raw = request.data?.corrections;
      const corrections = sanitizeDeclaredFacts(raw);
      for (const key of ["positionCodes", "nationalities"]) {
        if (Array.isArray(raw?.[key]) && raw[key].length === 0) {
          corrections[key] = [];
        }
      }
      const declared = sanitizeDeclaredFacts(data["declaredFacts"]);
      const accepted = {...declared, ...corrections};

      const playerRef = db.collection("users").doc(uid);
      const playerSnapshot = await tx.get(playerRef);
      const clubSnapshot = await tx.get(db.collection("users")
        .doc(String(data["clubUid"])));
      const right = readClubEnrollmentRight(clubSnapshot.data());
      if (!playerSnapshot.exists ||
      accountUnavailable(playerSnapshot.data()) ||
      playerSnapshot.get("role") !== "joueur") {
        throw new HttpsError("permission-denied", "Compte joueur inactif.");
      }
      // Comparer declaredUnderAgreementRef a right.agreementRef bloquerait
      // aussi un simple renouvellement : setClubEnrollmentRight peut
      // reattribuer une nouvelle reference a un club reste habilite sans
      // interruption, sans que la cascade de revokeClubEnrollment ait jamais
      // tourne. C'est la revocation qui doit invalider une declaration, pas
      // le changement de reference qui l'accompagne parfois. Une revocation
      // intervenue avant cette declaration ne la concerne pas : le club a pu
      // redeclarer depuis sous le droit retrouve. Une declaration "declared"
      // deja touchee par la cascade est de toute facon passee a "ended" plus
      // haut ; seule une declaration "contested" anterieure a une revocation
      // peut encore arriver ici.
      const revokedAt = toDate(clubSnapshot.get("clubEnrollmentRevokedAt"));
      const declaredAt = toDate(data["declaredAt"]);
      const revokedSinceDeclaration = revokedAt != null &&
        (declaredAt == null || revokedAt.getTime() > declaredAt.getTime());
      if (!clubSnapshot.exists || clubSnapshot.get("role") !== "club" ||
      accountUnavailable(clubSnapshot.data()) ||
      (data["declaredByAdmin"] !== true &&
        (!right.active || revokedSinceDeclaration))) {
        throw new HttpsError("failed-precondition",
          "Le droit du club a change. Adfoot doit examiner le rattachement.");
      }
      const otherLinks = await tx.get(db.collection(LINKS)
        .where("playerUid", "==", uid)
        .where("status", "==", LINK_STATUS.confirmed));
      if (otherLinks.docs.some((link) => link.id !== linkId)) {
        throw new HttpsError("failed-precondition",
          "Un autre rattachement est actif. Contactez Adfoot.");
      }
      const alreadySubmitted =
      (playerSnapshot.data() ?? {})["profileSubmittedAt"] != null;

      tx.update(ref, {
        status: LINK_STATUS.confirmed,
        confirmedFacts: accepted,
        corrections,
        confirmedAt: fieldValue.serverTimestamp(),
        updatedAt: fieldValue.serverTimestamp(),
      });

      // Les faits acceptes entrent dans le profil, et le nom du club vient du
      // club declarant, jamais de sa declaration : c'est ce qui empeche un club
      // de rattacher un joueur a un autre club que lui.
      //
      // Confirmer vaut soumission du dossier, et c'est ce qui publie la fiche.
      //
      // Sans cette ligne, le lot perdrait son objet : la projection refuse un
      // profil majeur sans `profileSubmittedAt` depuis le lot precedent,
      // joueur enrole par son club aurait confirme ses faits sans jamais
      // apparaitre nulle part, et il aurait fallu lui demander un second geste
      // dont il ne comprendrait pas la necessite. Le geste existe deja : il
      // vient de relire ce que son club a declare et de l'accepter.
      //
      // `profileSubmittedAt` n'ecrase pas une soumission plus ancienne : un
      // joueur deja publie n'a pas a voir sa date de soumission avancer parce
      // qu'il rejoint un club, cette date servant a mesurer un delai de
      // traitement.
      const facts = {...accepted, currentClubName: data["clubName"] ?? null};
      const changed = Object.entries(facts).some(([key, value]) =>
        !isDeepStrictEqual(playerSnapshot.get(key), value));
      const verified = playerSnapshot.get("profileVerified") === true ||
      playerSnapshot.get("profileVerificationStatus") === "verified";
      tx.update(playerRef, {
        ...accepted,
        ...(alreadySubmitted ? {} : {
          profileSubmittedAt: fieldValue.serverTimestamp(),
          ...(!verified && playerSnapshot.get("isMinorProfile") !== true ?
            {profileVerificationStatus: "pending"} : {}),
        }),
        currentClubName: data["clubName"] ?? null,
        clubAffiliation: {
          linkId,
          clubUid: data["clubUid"],
          clubName: data["clubName"] ?? null,
          status: LINK_STATUS.confirmed,
          confirmedAt: fieldValue.serverTimestamp(),
        },
        ...(changed && verified ? {
          profileVerified: false,
          profileVerificationStatus: "pending",
          profileVerificationUpdatedAt: fieldValue.serverTimestamp(),
          profileVerificationUpdatedBy: uid,
          profileVerificationInvalidatedAt: fieldValue.serverTimestamp(),
          profileVerificationInvalidatedBy: uid,
          profileVerificationInvalidationReason: "profile_updated_by_user",
        } : {}),
        updatedAt: fieldValue.serverTimestamp(),
      });
    });

    logger.info("club link confirmed", {linkId, playerUid: uid});

    return {
      success: true,
      code: "club_link_confirmed",
      message: "Rattachement confirme.",
      data: {linkId, status: LINK_STATUS.confirmed},
    };
  },
);

/**
 * Le joueur conteste le rattachement.
 *
 * L'etat public ne bouge pas : une contestation ne publie ni ne depublie, elle
 * gele. Depublier donnerait a un tiers le moyen de faire disparaitre une fiche
 * en la contestant, publier donnerait au club le benefice du doute.
 */
export const contestClubLink = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const {uid} = await resolveCallableAuth(request);
    const linkId = getString(request.data, "linkId");
    if (!isSafeDocumentId(linkId)) {
      throw new HttpsError("invalid-argument", "linkId est requis.");
    }

    const reason = getString(request.data, "reason").trim().slice(0, 500);
    if (!reason) {
      throw new HttpsError(
        "invalid-argument",
        "Un motif est requis pour contester ce rattachement.",
      );
    }

    const ref = db.collection(LINKS).doc(linkId);
    await db.runTransaction(async (tx) => {
      const snapshot = await tx.get(ref);
      if (!snapshot.exists) {
        throw new HttpsError("not-found", "Rattachement introuvable.");
      }
      const data = snapshot.data() ?? {};
      const player = await tx.get(db.collection("users").doc(uid));
      if (!player.exists || accountUnavailable(player.data())) {
        throw new HttpsError("permission-denied", "Compte inactif.");
      }
      if (data["playerUid"] !== uid) {
        throw new HttpsError(
          "permission-denied",
          "Seul le joueur concerne peut contester son rattachement.",
        );
      }
      if (!OPEN_STATUSES.includes(String(data["status"] ?? ""))) {
        throw new HttpsError(
          "failed-precondition",
          "Ce rattachement est deja clos.",
        );
      }

      tx.update(ref, {
        status: LINK_STATUS.contested,
        contestReason: reason,
        contestedAt: fieldValue.serverTimestamp(),
        updatedAt: fieldValue.serverTimestamp(),
      });
    });

    logger.info("club link contested", {linkId, playerUid: uid});

    return {
      success: true,
      code: "club_link_contested",
      message: "Contestation enregistree. Adfoot va examiner le dossier.",
      data: {linkId, status: LINK_STATUS.contested},
    };
  },
);

/**
 * Met fin a un rattachement.
 *
 * Le joueur le fait seul, sans l'accord du club, et c'est le point qui tient
 * toute la ligne de ce lot. Le club peut contester ensuite, ce qui ouvre une
 * exception, jamais un blocage.
 *
 * L'affiliation passe en historique avec ses dates et n'est pas effacee : le
 * parcours d'un joueur est precisement ce qu'un recruteur vient lire.
 */
export const endClubLink = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const {uid, token} = await resolveCallableAuth(request);
    const linkId = getString(request.data, "linkId");
    if (!isSafeDocumentId(linkId)) {
      throw new HttpsError("invalid-argument", "linkId est requis.");
    }

    const ref = db.collection(LINKS).doc(linkId);
    await db.runTransaction(async (tx) => {
      const snapshot = await tx.get(ref);
      if (!snapshot.exists) {
        throw new HttpsError("not-found", "Rattachement introuvable.");
      }
      const data = snapshot.data() ?? {};
      const claims = token as Record<string, unknown> | null;
      const caller = await tx.get(db.collection("users").doc(uid));
      const isAdmin = isActiveAdminProfile(caller.data()) &&
        (claims?.["admin"] === true ||
      claims?.["platformAdmin"] === true ||
      claims?.["superAdmin"] === true);

      // Le club declarant peut aussi clore, pour enregistrer un depart qu'il
      // constate. Il ne peut pas empecher le joueur de clore.
      const isPlayer = data["playerUid"] === uid;
      const isClub = data["clubUid"] === uid;
      if (!isPlayer && !isClub && !isAdmin) {
        throw new HttpsError(
          "permission-denied",
          "Seuls le joueur, son club ou Adfoot peuvent clore un rattachement.",
        );
      }
      if (!OPEN_STATUSES.includes(String(data["status"] ?? ""))) {
        throw new HttpsError(
          "failed-precondition",
          "Ce rattachement est deja clos.",
        );
      }

      const playerUid = String(data["playerUid"] ?? "");
      const playerRef = playerUid ?
        db.collection("users").doc(playerUid) : null;
      const player = playerRef ? await tx.get(playerRef) : null;
      if (!isAdmin && (!caller.exists ||
      accountUnavailable(caller.data()))) {
        throw new HttpsError("permission-denied", "Compte inactif.");
      }

      tx.update(ref, {
        status: LINK_STATUS.ended,
        endedAt: fieldValue.serverTimestamp(),
        endedBy: uid,
        updatedAt: fieldValue.serverTimestamp(),
      });

      // Le club courant disparait de la fiche, l'historique reste dans le
      // rattachement clos. Les faits sportifs restent au joueur : son poste et
      // sa nationalite ne changent pas parce qu'il a quitte un club.
      if (playerRef && player?.exists &&
      player.get("clubAffiliation.linkId") === linkId) {
        tx.update(playerRef, {
          currentClubName: fieldValue.delete(),
          clubAffiliation: fieldValue.delete(),
          ...((player.get("profileVerified") === true ||
            player.get("profileVerificationStatus") === "verified") ? {
              profileVerified: false,
              profileVerificationStatus: "pending",
              profileVerificationUpdatedAt: fieldValue.serverTimestamp(),
              profileVerificationUpdatedBy: uid,
              profileVerificationInvalidatedAt: fieldValue.serverTimestamp(),
              profileVerificationInvalidatedBy: uid,
              profileVerificationInvalidationReason: "profile_updated_by_user",
            } : {}),
          updatedAt: fieldValue.serverTimestamp(),
        });
      }
    });

    logger.info("club link ended", {linkId, endedBy: uid});

    return {
      success: true,
      code: "club_link_ended",
      message: "Rattachement clos et conserve en historique.",
      data: {linkId, status: LINK_STATUS.ended},
    };
  },
);

/**
 * Un club declare un joueur qui n'a pas encore de compte.
 *
 * La premiere des deux entrees prevues par la conception. Le compte nait, la
 * fiche est declaree, l'invitation part, et le joueur n'a plus qu'a reclamer
 * puis confirmer.
 *
 * **Le compte est cree par le meme chemin que celui de l'administration.**
 * provisionAccountCore est le seul endroit de la plateforme ou un compte nait.
 * Le dupliquer pour les clubs aurait cree un second chemin ou chaque garde-fou
 * lie aux mineurs serait a reimplementer, et ou l'oubli d'un seul ne se
 * verrait pas.
 *
 * Un mineur peut etre declare avant que l'accord parental soit recueilli, et
 * ce n'est pas une entorse a la regle « pas de fiche sans consentement ». Le
 * compte existe, la fiche publique non : la projection d'un mineur exige
 * minorProfileApproved, que seule l'administration accorde, et le depot de
 * media exige un accord distinct. Exiger l'accord au moment de la saisie
 * pousserait surtout les clubs a cocher une case qu'ils n'ont pas obtenue.
 *
 * Une adresse deja connue est refusee, et c'est deliberement plus strict que
 * le chemin administrateur. provisionAccountCore met a jour un compte existant
 * quand il en trouve un : un club pourrait alors renommer le compte d'un
 * joueur deja inscrit et declencher chez lui un e-mail de reinitialisation. Un
 * joueur deja inscrit se rattache par proposeClubLink, qui ne touche pas a son
 * compte.
 */
export const enrollClubPlayer = onCall(
  {...LOW_CPU_CALLABLE_OPTIONS, secrets: EMAIL_SECRETS},
  async (request) => {
    const caller = await assertEnrollerCaller(request);

    const clubUid = caller.isAdmin ?
      getString(request.data, "clubUid") :
      caller.clubUid;
    if (!clubUid) {
      throw new HttpsError(
        "invalid-argument",
        "clubUid est requis quand l'administration declare pour un club.",
      );
    }

    const email = getString(request.data, "email").toLowerCase();
    const displayName =
      getString(request.data, "nom") || getString(request.data, "displayName");
    if (!email || !displayName) {
      throw new HttpsError(
        "invalid-argument",
        "L'adresse e-mail et le nom du joueur sont requis.",
      );
    }

    const clubSnapshot = await db.collection("users").doc(clubUid).get();
    if (!clubSnapshot.exists) {
      throw new HttpsError("not-found", "Club introuvable.");
    }
    const clubData = clubSnapshot.data() ?? {};
    if (normalizeRole(String(clubData["role"] ?? "")) !== ENROLLER_ROLE) {
      throw new HttpsError(
        "failed-precondition",
        "Le declarant doit etre un compte club.",
      );
    }
    const clubEnrollment = readClubEnrollmentRight(clubData);

    // Voir le commentaire de tete : refuser une adresse connue evite qu'un
    // club touche au compte d'un joueur deja inscrit.
    try {
      await auth.getUserByEmail(email);
      throw new HttpsError(
        "already-exists",
        "Un compte existe deja avec cette adresse. Proposez-lui un " +
          "rattachement plutot que de le declarer a nouveau.",
      );
    } catch (error) {
      if (error instanceof HttpsError) throw error;
      if (!isUserNotFound(error)) {
        logger.error("club enrollment email lookup failed", error);
        throw error;
      }
    }

    const payload = (request.data ?? {}) as Record<string, unknown>;
    const declaredFacts = sanitizeDeclaredFacts(payload["declaredFacts"]);
    const linkRef = db.collection(CLUB_LINKS_COLLECTION).doc();
    const provisioned = await provisionAccountCore({
      email,
      displayName,
      role: "joueur",
      phone: getString(request.data, "phone"),
      rawBirthDate: payload["birthDate"],
      rawGuardianConsent: payload["guardianConsent"],
      actor: {uid: caller.uid, kind: caller.isAdmin ? "admin" : "club"},
      clubDeclaration: {
        linkId: linkRef.id,
        clubUid,
        // Sur clubData relu ci-dessus, jamais sur caller.enrollment : voir
        // le commentaire equivalent de proposeClubLink plus haut.
        agreementRef: clubEnrollment.agreementRef,
        declaredFacts,
      },
    });

    const playerUid = provisioned.data.uid;
    logger.info("club player enrolled", {
      clubUid,
      playerUid,
      linkId: linkRef.id,
      byAdmin: caller.isAdmin,
    });

    let message = "Joueur declare. Son invitation est partie.";
    if (provisioned.data.inviteEmailReason === "guardian_consent_pending") {
      message = "Joueur déclaré. Son invitation attend l’accord parental " +
        "enregistré par Adfoot.";
    } else if (provisioned.data.inviteEmailReason ===
      "minor_media_purge_pending") {
      message = "Joueur déclaré. Son invitation attend le traitement des " +
        "médias. Contactez Adfoot pour terminer l’opération sur son dossier.";
    } else if (!provisioned.data.inviteEmailSent) {
      message = "Joueur declare. L'invitation n'a pas pu etre envoyee. " +
        "Contactez Adfoot pour la renvoyer.";
    }
    return {
      success: true,
      code: "club_player_enrolled",
      message,
      data: {
        ...provisioned.data,
        linkId: linkRef.id,
        status: LINK_STATUS.declared,
      },
    };
  },
);

/** Motif inscrit sur ce qu'une revocation a touche. */
export const REVOCATION_REASON = "club_enrollment_revoked";

/** Ce qu'une revocation a change. */
export type RevocationCascade = {
  /** Declarations annulees faute d'avoir ete confirmees. */
  cancelled: number;
  /** Affiliations confirmees signalees pour reexamen. */
  flaggedForReview: number;
  /** Contestations laissees en place pour l'administration. */
  leftContested: number;
};

/**
 * Applique a l'existant le retrait de l'habilitation d'un club.
 *
 * Retirer le droit d'enroler empeche les declarations futures, et cela seul ne
 * suffit pas : il reste ce que le club a declare pendant qu'il etait habilite.
 * Trois cas, et trois traitements differents.
 *
 * **Une declaration non confirmee est annulee.** Elle n'a jamais commence : le
 * joueur ne s'est pas prononce, et la faire vivre reviendrait a laisser un
 * club sans accord obtenir une affiliation apres coup. Statut `ended` plutot
 * qu'un etat neuf, avec le motif en clair : un quatrieme etat obligerait
 * chaque garde-fou a apprendre une nuance dont il n'a pas besoin, et tout ce
 * qui compte ici est « ce rattachement n'est plus en cours ».
 *
 * **Une affiliation confirmee n'est pas defaite**, et c'est une correction de
 * ce que le document de conception annoncait.
 *
 * Le joueur a lu ce que son club declarait et l'a accepte. Sa confirmation ne
 * devient pas fausse parce que l'accord de son club a ete retire : il est bien
 * dans ce club, et le lui retirer serait le punir d'une paperasse qui n'est pas
 * la sienne. Ce que la revocation retire, c'est la caution d'Adfoot sur cette
 * provenance, pas le fait lui-meme. L'affiliation reste donc en place,
 * signalee pour reexamen, et la fiche cesse de presenter ce rattachement comme
 * adosse a un club habilite.
 *
 * **Une contestation est laissee telle quelle.** Elle attend deja
 * l'administration, et la clore ferait perdre la parole du joueur.
 *
 * Idempotent, et pagine : un club peut avoir declare des centaines de joueurs,
 * et une revocation interrompue doit pouvoir etre relancee.
 *
 * @param {string} clubUid Club dont l'habilitation est retiree.
 * @param {string} operationId Identifiant de la decision a reprendre.
 * @return {Promise} Compteurs cumules et etat de la cascade.
 */
export async function cascadeClubEnrollmentRevocation(
  clubUid: string, operationId: string,
) {
  const club = db.collection("users").doc(clubUid);
  // A bounded call also fits inside the callable timeout. A scheduler picks
  // up the next page when a club has a large roster or a request times out.
  const pageSize = 25;
  for (let page = 0; page < 4; page++) {
    const result = await db.runTransaction(async (tx) => {
      const snapshot = await tx.get(club);
      const job = snapshot.get("clubEnrollmentRevocation");
      if (!job || job.id !== operationId) {
        throw new HttpsError("failed-precondition", "Ce retrait a changé.");
      }
      const counts: RevocationCascade = {...job.counts};
      if (job.state === "completed") return {...counts, cascadePending: false};
      // Document IDs stay ordered even when the status or timestamp changes.
      let query = db.collection(LINKS).where("clubUid", "==", clubUid)
        .orderBy(FieldPath.documentId()).limit(pageSize);
      if (job.cursor) query = query.startAfter(job.cursor);
      const links = await tx.get(query);
      const linksToFlagPlayers = links.docs.filter((doc) =>
        (doc.get("status") === LINK_STATUS.confirmed ||
          doc.get("status") === LINK_STATUS.contested) &&
        doc.get("playerUid"));
      const players = new Map<string, FirebaseFirestore.DocumentSnapshot>();
      for (const doc of linksToFlagPlayers) {
        const ref = db.collection("users").doc(doc.get("playerUid"));
        players.set(doc.id, await tx.get(ref));
      }
      const stamp = fieldValue.serverTimestamp();
      const reason = snapshot.get("clubEnrollmentRevokedReason") ?? null;
      const adminUid = snapshot.get("clubEnrollmentRevokedBy");
      for (const doc of links.docs) {
        switch (doc.get("status")) {
        case LINK_STATUS.contested: {
          const player = players.get(doc.id);
          if (player?.get("clubAffiliation.linkId") === doc.id) {
            tx.update(player.ref, {
              "clubAffiliation.provenanceRevoked": true,
              "clubAffiliation.provenanceRevokedAt": stamp,
              "updatedAt": stamp,
            });
          }
          counts.leftContested++;
          break;
        }
        case LINK_STATUS.declared:
          tx.update(doc.ref, {
            status: LINK_STATUS.ended, endedReason: REVOCATION_REASON,
            endedAt: stamp, endedBy: adminUid, revocationReason: reason,
            updatedAt: stamp,
          });
          counts.cancelled++;
          break;
        case LINK_STATUS.confirmed: {
          tx.update(doc.ref, {
            reviewRequired: true, reviewReason: REVOCATION_REASON,
            reviewRequestedAt: stamp, reviewRequestedBy: adminUid,
            revocationReason: reason, updatedAt: stamp,
          });
          const player = players.get(doc.id);
          if (player?.get("clubAffiliation.linkId") === doc.id) {
            tx.update(player.ref, {
              "clubAffiliation.provenanceRevoked": true,
              "clubAffiliation.provenanceRevokedAt": stamp,
              "updatedAt": stamp,
            });
          }
          counts.flaggedForReview++;
          break;
        }
        }
      }
      const more = links.size === pageSize;
      tx.update(club, {
        clubEnrollmentRevocation: {id: operationId, counts,
          state: more ? "pending" : "completed",
          cursor: more ? links.docs[links.size - 1].id : null},
        clubEnrollmentRevocationPendingAt: more ? stamp : fieldValue.delete(),
      });
      return {...counts, cascadePending: more};
    });
    if (!result.cascadePending || page === 3) return result;
  }
  throw new Error("Revocation page limit unavailable.");
}

/**
 * Le joueur accepte ou refuse la publication d'une video deposee par son club.
 *
 * Une video soumise par un club ne vaut pas consentement du joueur. C'est
 * ecrit au point 7 du document strategique, et c'est le seul garde-fou qui
 * empeche un joueur de decouvrir sur sa propre fiche une sequence qu'il n'a
 * jamais vue.
 *
 * `adminSetVideoStatus` refuse d'approuver une video qui attend ce
 * consentement, donc accepter ici ne publie pas : cela debloque la moderation,
 * qui reste la decision d'Adfoot. Deux portes, et aucune ne remplace l'autre.
 *
 * Refuser ne supprime pas la video, cela retire la demande et la laisse en
 * moderation avec le refus inscrit. Supprimer donnerait au joueur un moyen
 * d'effacer une piece d'un litige en cours, et son refus suffit a ce que rien
 * ne soit publie.
 */
export const respondToClubVideo = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const {uid} = await resolveCallableAuth(request);
    const videoId = getString(request.data, "videoId");
    if (!isSafeDocumentId(videoId)) {
      throw new HttpsError("invalid-argument", "videoId est requis.");
    }

    const accepted =
      (request.data as Record<string, unknown> | undefined)?.["accepted"] ===
      true;

    const videoRef = db.collection("videos").doc(videoId);
    await db.runTransaction(async (tx) => {
      const snapshot = await tx.get(videoRef);
      if (!snapshot.exists) {
        throw new HttpsError("not-found", "Video introuvable.");
      }

      const data = snapshot.data() ?? {};
      const player = await tx.get(db.collection("users").doc(uid));
      if (!player.exists || accountUnavailable(player.data())) {
        throw new HttpsError("permission-denied", "Compte joueur inactif.");
      }
      if (data["playerUid"] !== uid) {
        throw new HttpsError(
          "permission-denied",
          "Seul le joueur concerne peut repondre sur cette video.",
        );
      }
      if (data["playerConsentRequired"] !== true) {
        throw new HttpsError(
          "failed-precondition",
          "Cette video n'attend aucune reponse de votre part.",
        );
      }
      const currentStatus = typeof data["status"] === "string" ?
        data["status"] : "";
      if (["hidden", "removed", "rejected"].includes(currentStatus)) {
        throw new HttpsError(
          "failed-precondition",
          "Cette video a deja ete retiree par la moderation.",
        );
      }
      if (accepted && (data["finalizedAt"] == null ||
        data["optimized"] !== true)) {
        throw new HttpsError("failed-precondition",
          "Attendez la fin du traitement avant de regarder et accepter.");
      }

      const preserveUnpublishedStatus =
        ["processing", "error", "failed", "failure"].includes(currentStatus);

      tx.update(videoRef, {
        playerConsentAt: accepted ? fieldValue.serverTimestamp() : null,
        playerConsentDecision: accepted ? "accepted" : "refused",
        playerConsentDecidedAt: fieldValue.serverTimestamp(),
        ...(!accepted ? {
          ...(preserveUnpublishedStatus ? {} : {
            status: "under_review",
            moderationStatus: "pending",
          }),
          visibility: "private",
          isPublic: false,
          publicFeedVisible: false,
        } : {}),
        updatedAt: fieldValue.serverTimestamp(),
      });
    });

    if (!accepted) {
      const restricted = await videoRef.get();
      if (restricted.exists) {
        await revokeVideoLinks(videoId, restricted.updateTime!);
      }
    }

    logger.info("club video consent recorded", {videoId, uid, accepted});

    return {
      success: true,
      code: accepted ? "club_video_accepted" : "club_video_refused",
      message: accepted ?
        "Accord enregistre. Adfoot examine la video avant publication." :
        "Refus enregistre. Cette video ne sera pas publiee.",
      data: {videoId, accepted},
    };
  },
);
