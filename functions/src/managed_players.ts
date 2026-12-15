/* eslint-disable linebreak-style */

/**
 * Le joueur gere : declare et entierement pilote par sa structure, sans
 * jamais avoir de compte propre.
 *
 * Different du rattachement (club_links.ts) sur le point qui en est la
 * raison d'etre : il n'y a personne pour confirmer un rattachement, ni pour
 * consentir a une video. La structure en est l'unique titulaire, de facon
 * directe et exclusive, et c'est son accord signe avec Adfoot -- celui-la
 * meme qui porte clubEnrollment -- qui l'engage a avoir recueilli l'accord
 * des parents avant de declarer un mineur. Adfoot ne recollecte pas cet
 * accord auprès du parent lui-meme : il n'existe aucun canal pour le faire
 * sans compte joueur ni portail parent. Ce que ce fichier reproduit en
 * revanche, c'est la meme formalite d'enregistrement que pour tout autre
 * joueur mineur enrole par un club (voir validateGuardianConsent) : une
 * attestation structuree, horodatee et imputable, que l'administration
 * consigne au moment de valider la fiche -- pas une case cochee par la
 * structure elle-meme dans sa propre declaration.
 *
 * Le joueur gere est un document `users/{autoId}` ordinaire, sans
 * UserRecord Auth derriere : updateManagedAccountProfile et
 * assertManagedTarget supportent deja ce cas (createdByAdmin suffit, voir
 * managed_accounts.ts). Aucune nouvelle collection "joueur" n'etait donc
 * necessaire -- hasSubmittedProfileForReview, canFavoritePlayer et la
 * projection publique traitent deja l'uid comme une chaine opaque.
 *
 * Ce que la structure declare ne touche jamais le profil directement : ses
 * faits vivent en quarantaine dans `managed_player_declarations`, exactement
 * comme player_club_links le fait pour le rattachement, jusqu'a ce que
 * l'administration les examine. `allow write: if false` sur cette
 * collection : tout passe par les callables d'ici.
 */

import {accountUnavailable} from "./account_access";
import {HttpsError, onCall} from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";
import {createHash} from "node:crypto";
import {isDeepStrictEqual} from "node:util";

import {db, fieldValue} from "./firebase";
import {
  isActiveAdminProfile,
  LOW_CPU_CALLABLE_OPTIONS,
  assertAdminCaller,
  getPlainObject,
  getString,
  isSafeDocumentId,
  privateContactRef,
  privateGuardianConsentRef,
} from "./admin_account_support";
import {resolveCallableAuth} from "./callable_auth";
import {assertEnrollerCaller, readClubEnrollmentRight} from "./club_enrollment";
import {sanitizeDeclaredFacts} from "./club_links";
import {readProfileAccess, writeProfileAccess} from "./profile_access_sync";
import {
  isProfileCurrentlyVerified,
  TRUST_SENSITIVE_PROFILE_FIELDS,
} from "./admin_account_actions";
import {
  isBelowMinimumPlayerAge,
  isUnderEighteen,
  MINOR_CONSENT_POLICY_VERSION,
  parseManagedBirthDate,
  validateGuardianConsent,
} from "./minor_consent";

/** Collection de quarantaine des declarations de joueurs geres. */
export const MANAGED_PLAYER_DECLARATIONS_COLLECTION =
  "managed_player_declarations";

// An interrupted response may be retried after a successful commit. Keep
// the original creation key format for clients already using request IDs.
const declarationForRequest = (scope: string[], requestId: string) => {
  if (requestId && !/^[a-zA-Z0-9_-]{16,80}$/.test(requestId)) {
    throw new HttpsError("invalid-argument",
      "Identifiant de demande invalide.");
  }
  const declarations = db.collection(MANAGED_PLAYER_DECLARATIONS_COLLECTION);
  if (!requestId) return declarations.doc();
  return declarations.doc(createHash("sha256")
    .update(JSON.stringify([...scope, requestId])).digest("hex"));
};

/**
 * Reject incomplete profiles before they can disappear from recruiter search.
 * @param {Record<string, unknown>} facts Sanitized football facts.
 * @param {boolean} review Whether the admin is reviewing a saved declaration.
 */
function requireSearchFacts(facts: Record<string, unknown>, review = false) {
  if (!facts["positionCodes"] || !facts["nationalities"]) {
    throw new HttpsError(review ? "failed-precondition" : "invalid-argument",
      review ?
        "Le club doit renseigner poste et nationalité dans Joueurs gérés." :
        "Sélectionnez au moins un poste et une nationalité.");
  }
}

/**
 * @param {FirebaseFirestore.DocumentData} data Managing club's account.
 * @return {string} Club affiliation for the player profile.
 */
function managingClubName(data: FirebaseFirestore.DocumentData = {}): string {
  const name = getString(data, "nomClub").trim() ||
    getString(data, "nom").trim();
  if (!name || data.role !== "club" || accountUnavailable(data)) {
    throw new HttpsError("failed-precondition",
      "Vérifiez le nom et le statut du club avant de soumettre la fiche.");
  }
  return name;
}

/**
 * Un club peut avoir au plus ce nombre de joueurs geres actifs a la fois.
 * @param {FirebaseFirestore.Transaction} tx Transaction de declaration.
 * @param {string} clubUid uid de la structure declarante.
 * @param {Record<string, unknown>} clubData Document de la structure.
 * @return {Promise<void>} Rien, ou une erreur si le plafond est atteint.
 */
async function assertUnderManagedPlayerLimit(
  tx: FirebaseFirestore.Transaction,
  clubUid: string,
  clubData: Record<string, unknown>,
): Promise<void> {
  const limit = readClubEnrollmentRight(clubData).managedPlayerLimit;
  if (limit <= 0) {
    throw new HttpsError(
      "permission-denied",
      "Votre structure n'a pas de plafond de joueurs geres dans son accord " +
        "avec Adfoot. Contactez Adfoot pour l'ouvrir.",
    );
  }
  const countSnap = await tx.get(
    db.collection("users")
      .where("managedByClubUid", "==", clubUid)
      .where("isManagedProfile", "==", true)
      .where("managedPlayerArchived", "==", false)
      .count(),
  );
  if (countSnap.data().count >= limit) {
    throw new HttpsError(
      "resource-exhausted",
      `Le plafond de ${limit} joueur(s) gere(s) prevu par votre accord ` +
        "avec Adfoot est atteint.",
    );
  }
}

/**
 * Une structure declare un nouveau joueur sans compte propre.
 *
 * La date de naissance est requise ici et nulle part ailleurs dans ce
 * fichier : c'est le seul moment ou elle est connue, et elle determine tout
 * le reste (minorProfileApproved, authDisabled initial). Elle part dans le
 * document prive de contact, au meme endroit que pour tout autre compte,
 * pour que isMinorProfile soit correct des le premier instant plutot que
 * suspendu a un trigger asynchrone.
 */
export const declareManagedPlayer = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const caller = await assertEnrollerCaller(request);
    const clubUid = caller.isAdmin ?
      getString(request.data, "clubUid") :
      caller.clubUid;
    if (!isSafeDocumentId(clubUid)) {
      throw new HttpsError(
        "invalid-argument",
        "clubUid est requis quand l'administration declare pour une structure.",
      );
    }

    const nom = getString(request.data, "nom").trim().slice(0, 120);
    if (!nom) {
      throw new HttpsError("invalid-argument", "Le nom du joueur est requis.");
    }

    const birthDate = parseManagedBirthDate(
      (request.data as Record<string, unknown> | undefined)?.["birthDate"],
    );
    if (!birthDate) {
      throw new HttpsError(
        "invalid-argument",
        "Une date de naissance valide est requise.",
      );
    }
    if (isBelowMinimumPlayerAge(birthDate)) {
      throw new HttpsError(
        "failed-precondition",
        "Adfoot accueille les joueurs à partir de 13 ans.",
      );
    }
    const isMinor = isUnderEighteen(birthDate);

    const declaredFacts = sanitizeDeclaredFacts(
      getPlainObject(request.data, "declaredFacts"),
    );
    requireSearchFacts(declaredFacts);

    const requestId = getString(request.data, "requestId");
    const playerRef = db.collection("users").doc();
    const declarationRef = declarationForRequest([clubUid, caller.uid],
      requestId);

    const result = await db.runTransaction(async (tx) => {
      const club = await tx.get(db.collection("users").doc(clubUid));
      if (!club.exists || club.get("role") !== "club" ||
        accountUnavailable(club.data())) {
        throw new HttpsError("permission-denied", "Structure indisponible.");
      }
      const clubData = club.data() ?? {};
      const clubEnrollment = readClubEnrollmentRight(clubData);
      if (!caller.isAdmin && !clubEnrollment.active) {
        throw new HttpsError("permission-denied", "Habilitation inactive.");
      }
      if (requestId) {
        const previous = await tx.get(declarationRef);
        if (previous.exists) {
          const uid = previous.get("managedPlayerUid");
          const contact = await tx.get(privateContactRef(uid));
          const savedDate = parseManagedBirthDate(contact.get("birthDate"));
          const savedFacts = previous.get("declaredFacts");
          if (previous.get("clubUid") !== clubUid ||
              previous.get("declaredBy") !== caller.uid ||
              previous.get("managedPlayerNom") !== nom ||
              previous.get("managedPlayerArchived") === true ||
              !isDeepStrictEqual(savedFacts, declaredFacts) ||
              savedDate?.getTime() !== birthDate.getTime()) {
            throw new HttpsError("already-exists",
              "Cette demande a déjà été traitée. Vérifiez votre effectif.");
          }
          return {
            managedPlayerUid: uid, status: previous.get("status"), replay: true,
          };
        }
      }
      await assertUnderManagedPlayerLimit(tx, clubUid, clubData);
      // Jamais necessaire pour un uid que cette meme transaction vient de
      // minter -- aucune video ni conversation ne peut encore le
      // referencer -- mais appele quand meme : c'est le reflexe que toute
      // autre mutation de ce depot applique sans distinguer les cas ou il
      // ne peut rien trouver, et un code qui raisonne au cas par cas sur
      // "ca ne peut pas arriver ici" est exactement celui qui casse au
      // premier refactor. Voir provisionAccountCore,
      // updateManagedAccountProfile.
      const related = await readProfileAccess(tx, playerRef.id);

      const stamp = fieldValue.serverTimestamp();
      const playerProfile = {
        uid: playerRef.id,
        nom,
        role: "joueur",
        isManagedProfile: true,
        managedByClubUid: clubUid,
        currentClubName: managingClubName(clubData),
        managedPlayerArchived: false,
        // Pris sur le club relu dans cette transaction, jamais sur
        // caller.enrollment : un admin qui declare au nom du club a
        // caller.enrollment === null (assertEnrollerCaller ne lit pas le
        // club pour un admin), donc lire caller perdait systematiquement
        // la reference d'accord dans ce cas.
        managedPlayerDeclaredUnderAgreementRef: clubEnrollment.agreementRef,
        // Reserve pour une eventuelle conversion future vers un compte
        // propre. Aucun code ne lit ce champ aujourd'hui.
        futureAuthClaimUid: null,
        createdByAdmin: true,
        provisionedBy: {uid: clubUid, kind: "club"},
        estActif: !isMinor,
        authDisabled: isMinor,
        emailVerified: true,
        profilePublic: true,
        allowMessages: false,
        isMinorProfile: isMinor,
        minorProfileApproved: false,
        minorMediaConsentApproved: false,
        profileSubmissionRequired: true,
        followers: 0,
        followings: 0,
        dateInscription: stamp,
        dernierLogin: stamp,
        updatedAt: stamp,
      };
      tx.set(playerRef, playerProfile);
      writeProfileAccess(tx, playerRef.id, playerProfile, related);
      tx.set(privateContactRef(playerRef.id), {birthDate});
      tx.set(declarationRef, {
        id: declarationRef.id,
        managedPlayerUid: playerRef.id,
        clubUid,
        // Reference seule, pour que la structure retrouve qui est qui dans
        // sa propre liste : elle ne peut pas relire users/{uid} (reserve a
        // l'administration), et public_profiles/{uid} n'existe pas encore
        // avant la premiere approbation. Deja ecrit sur le joueur lui-meme
        // a la creation ; ce doublon ne nourrit jamais le profil.
        managedPlayerNom: nom,
        declaredFacts,
        // Meme source que managedPlayerDeclaredUnderAgreementRef ci-dessus,
        // pour la meme raison.
        declaredUnderAgreementRef: clubEnrollment.agreementRef,
        status: "pending_review",
        declaredAt: stamp,
        declaredBy: caller.uid,
        reviewedAt: null,
        reviewedBy: null,
        rejectionReason: null,
        updatedAt: stamp,
      });
      return {
        managedPlayerUid: playerRef.id, status: "pending_review", replay: false,
      };
    });

    const event = result.replay ?
      "managed player request replayed" : "managed player declared";
    logger.info(event, {
      clubUid,
      playerUid: result.managedPlayerUid,
      declarationId: declarationRef.id,
      isMinor,
      byAdmin: caller.isAdmin,
    });

    return {
      success: true,
      code: "managed_player_declared",
      message: result.replay ? "Cette déclaration a déjà été enregistrée." :
        "Joueur déclaré. Adfoot va examiner sa fiche.",
      data: {
        managedPlayerUid: result.managedPlayerUid,
        declarationId: declarationRef.id,
        status: result.status,
      },
    };
  },
);

/**
 * La structure corrige les faits sportifs d'un joueur qu'elle gere.
 *
 * Jamais une reecriture du document live : exactement la meme doctrine que
 * pour le rattachement, une nouvelle declaration en attente d'examen. Ne
 * touche pas a l'identite (nom, date de naissance), hors de portee de ce
 * callable -- une correction d'identite change le statut mineur et doit
 * rester un geste d'administration.
 */
export const submitManagedPlayerDeclaration = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const {uid: callerUid} = await resolveCallableAuth(request);
    const playerUid = getString(request.data, "playerUid");
    const replaces = getString(request.data, "replacesDeclarationId").trim();
    if (!isSafeDocumentId(playerUid)) {
      throw new HttpsError("invalid-argument", "playerUid est requis.");
    }

    const declaredFacts = sanitizeDeclaredFacts(
      getPlainObject(request.data, "declaredFacts"),
    );

    const playerRef = db.collection("users").doc(playerUid);
    const requestId = getString(request.data, "requestId");
    const declarationRef = declarationForRequest(
      ["correction", callerUid, playerUid], requestId);

    const result = await db.runTransaction(async (tx) => {
      const [player, club] = await tx.getAll(
        playerRef, db.collection("users").doc(callerUid),
      );
      if (accountUnavailable(club.data()) || club.get("role") !== "club" ||
          !readClubEnrollmentRight(club.data()).active) {
        throw new HttpsError("permission-denied", "Habilitation inactive.");
      }
      if (!player.exists || player.get("isManagedProfile") !== true) {
        throw new HttpsError("not-found", "Joueur gere introuvable.");
      }
      if (player.get("managedByClubUid") !== callerUid) {
        throw new HttpsError(
          "permission-denied",
          "Ce joueur n'est pas gere par votre structure.",
        );
      }
      if (player.get("managedPlayerArchived") === true ||
          player.get("accountErasurePending") === true) {
        throw new HttpsError(
          "failed-precondition",
          "Ce joueur n'est plus gere par votre structure.",
        );
      }
      requireSearchFacts(declaredFacts);
      if (requestId) {
        const previous = await tx.get(declarationRef);
        if (previous.exists) {
          const saved = previous.data() ?? {};
          if (saved.clubUid !== callerUid ||
              saved.managedPlayerUid !== playerUid ||
              (saved.replacesDeclarationId ?? "") !== replaces ||
              !isDeepStrictEqual(saved.declaredFacts, declaredFacts)) {
            throw new HttpsError("already-exists",
              "Cette demande a déjà été traitée. Vérifiez votre effectif.");
          }
          return {status: saved.status, replay: true};
        }
      }
      const pending = await tx.get(
        db.collection(MANAGED_PLAYER_DECLARATIONS_COLLECTION)
          .where("managedPlayerUid", "==", playerUid)
          .where("status", "==", "pending_review")
          .limit(1),
      );
      if (replaces && (pending.empty || pending.docs[0].id !== replaces ||
          pending.docs[0].get("clubUid") !== callerUid)) {
        throw new HttpsError("failed-precondition",
          "La déclaration a changé. Actualisez la fiche du joueur.");
      }
      if (!pending.empty && !replaces) {
        throw new HttpsError(
          "already-exists",
          "Une declaration est deja en attente d'examen pour ce joueur.",
        );
      }

      const stamp = fieldValue.serverTimestamp();
      // A fresh id prevents an administrator from approving unseen edits
      // through a review dialog opened before this correction.
      if (replaces) {
        tx.update(pending.docs[0].ref, {
          status: "withdrawn", replacedBy: declarationRef.id, updatedAt: stamp,
        });
      }
      tx.set(declarationRef, {
        id: declarationRef.id,
        managedPlayerUid: playerUid,
        ...(replaces ? {replacesDeclarationId: replaces} : {}),
        clubUid: callerUid,
        managedPlayerNom: player.get("nom"),
        declaredFacts,
        declaredUnderAgreementRef:
          player.get("managedPlayerDeclaredUnderAgreementRef") ?? null,
        status: "pending_review",
        declaredAt: stamp,
        declaredBy: callerUid,
        reviewedAt: null,
        reviewedBy: null,
        rejectionReason: null,
        updatedAt: stamp,
      });
      return {status: "pending_review", replay: false};
    });

    logger.info("managed player declaration submitted", {
      replay: result.replay,
      playerUid,
      declarationId: declarationRef.id,
      clubUid: callerUid,
    });

    return {
      success: true,
      code: "managed_player_declaration_submitted",
      message: result.replay ? "Cette correction a déjà été enregistrée." :
        "Correction envoyée. Adfoot va l’examiner.",
      data: {declarationId: declarationRef.id, status: result.status},
    };
  },
);

/**
 * L'administration examine une declaration : approuve ou refuse.
 *
 * Approuver fait exactement ce que confirmClubLink fait pour un joueur a
 * compte -- publier les faits acceptes et valoir soumission du dossier --
 * sauf qu'il n'y a personne d'autre pour le faire ici. Pour un mineur,
 * approuver exige l'accord parental au meme format que partout ailleurs
 * dans ce depot (validateGuardianConsent) : c'est le moment ou
 * l'administration consigne que la structure, responsable de l'avoir
 * obtenu par son accord signe, l'a effectivement obtenu -- jamais une
 * simple case cochee dans la declaration elle-meme.
 */
export const reviewManagedPlayerDeclaration = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const adminUid = await assertAdminCaller(request);
    const declarationId = getString(request.data, "declarationId");
    if (!isSafeDocumentId(declarationId)) {
      throw new HttpsError("invalid-argument", "declarationId est requis.");
    }
    const payload = (request.data ?? {}) as Record<string, unknown>;
    const decision = payload["decision"];
    if (decision !== "approve" && decision !== "reject") {
      throw new HttpsError(
        "invalid-argument",
        "decision doit etre 'approve' ou 'reject'.",
      );
    }
    const rejectionReason = getString(request.data, "rejectionReason")
      .trim().slice(0, 500);
    if (decision === "reject" && !rejectionReason) {
      throw new HttpsError(
        "invalid-argument",
        "Un motif est requis pour refuser une declaration.",
      );
    }

    const declarationRef = db
      .collection(MANAGED_PLAYER_DECLARATIONS_COLLECTION)
      .doc(declarationId);

    const result = await db.runTransaction(async (tx) => {
      const declarationSnap = await tx.get(declarationRef);
      if (!declarationSnap.exists) {
        throw new HttpsError("not-found", "Declaration introuvable.");
      }
      const declaration = declarationSnap.data() ?? {};
      if (declaration["status"] !== "pending_review") {
        throw new HttpsError(
          "failed-precondition",
          "Cette declaration a deja ete examinee.",
        );
      }
      const playerUid = String(declaration["managedPlayerUid"] ?? "");
      const playerRef = db.collection("users").doc(playerUid);
      const playerSnap = await tx.get(playerRef);
      if (!playerSnap.exists || playerSnap.get("isManagedProfile") !== true) {
        throw new HttpsError("failed-precondition", "Joueur gere introuvable.");
      }
      const playerData = playerSnap.data() ?? {};
      // Legacy declarations can still say pending_review after withdrawal.
      // Recheck the player so a stale decision cannot reactivate the profile.
      if (playerData["managedPlayerArchived"] === true ||
          playerData["accountErasurePending"] === true) {
        throw new HttpsError(
          "failed-precondition",
          "La structure a retire ce joueur de sa gestion ; cette " +
            "declaration ne peut plus etre examinee.",
        );
      }
      const isFirstDecision = playerData["profileSubmittedAt"] == null;
      const stamp = fieldValue.serverTimestamp();

      if (decision === "reject") {
        tx.update(declarationRef, {
          status: "rejected",
          reviewedAt: stamp,
          reviewedBy: adminUid,
          rejectionReason,
          updatedAt: stamp,
        });
        if (isFirstDecision) {
          tx.update(playerRef, {
            profileVerificationStatus: "rejected",
            profileVerificationUpdatedAt: stamp,
            profileVerificationUpdatedBy: adminUid,
            updatedAt: stamp,
          });
        }
        return {status: "rejected" as const, playerUid};
      }

      // A sports review must never undo a withdrawal or an admin suspension.
      // A new consent after withdrawal is recorded via the profile editor.
      if (playerData["minorConsentWithdrawnAt"] != null ||
          playerData["minorMediaPurgePending"] === true) {
        throw new HttpsError("failed-precondition",
          "Vérifiez les autorisations parentales dans la fiche du joueur.");
      }
      const initialMinorHold = isFirstDecision &&
        playerData["isMinorProfile"] === true &&
        !playerData["authDisabledBy"] && !playerData["authDisabledAt"];
      if (playerData["authDisabled"] === true && !initialMinorHold) {
        throw new HttpsError("failed-precondition",
          "Le profil du joueur est désactivé.");
      }
      // Lu avant toute mutation : seule l'approbation d'un mineur peut
      // changer authDisabled/estActif (voir plus bas), et seulement a la
      // toute premiere decision -- mais le lire ici plutot que de
      // raisonner au cas par cas garde cette fonction correcte si cette
      // logique evolue un jour. Les corrections ulterieures ne touchent
      // que des faits sportifs, hors criteres de publicVideoAudience.
      const related = await readProfileAccess(tx, playerUid);

      const declaredFacts = sanitizeDeclaredFacts(declaration["declaredFacts"]);
      // Older corrections may only contain the fields that changed.
      requireSearchFacts({
        ...sanitizeDeclaredFacts(playerData), ...declaredFacts,
      }, true);
      // The declaring club owns this accountless profile. Derive affiliation
      // from the reviewed link, never from a field submitted by the client.
      const clubUid = String(declaration["clubUid"] ?? "");
      if (!isSafeDocumentId(clubUid) ||
          clubUid !== playerData["managedByClubUid"]) {
        throw new HttpsError("failed-precondition",
          "Structure de gestion incohérente.");
      }
      const club = await tx.get(db.collection("users").doc(clubUid));
      const clubName = managingClubName(club.data());
      const isMinor = playerData["isMinorProfile"] === true;
      const guardianAlreadyApproved =
        playerData["minorProfileApproved"] === true;
      const guardianConsent = isMinor && !guardianAlreadyApproved ?
        validateGuardianConsent(payload["guardianConsent"]) :
        null;

      const verifiedBefore = isProfileCurrentlyVerified(playerData);
      const reviewedFields = {...declaredFacts, currentClubName: clubName};
      const updates: Record<string, unknown> = {
        ...reviewedFields,
        updatedAt: stamp,
      };
      if (isFirstDecision) {
        updates["profileSubmissionRequired"] = false;
        updates["profileSubmittedAt"] = stamp;
        if (!isMinor) updates["profileVerificationStatus"] = "unverified";
      }
      if (guardianConsent) {
        updates["minorProfileApproved"] = true;
        updates["minorMediaConsentApproved"] = guardianConsent.mediaAllowed;
      }
      if (initialMinorHold && (guardianConsent || guardianAlreadyApproved)) {
        updates["authDisabled"] = false;
        updates["estActif"] = true;
      }
      const trustChanged = Object.entries(reviewedFields).some(
        ([key, value]) => TRUST_SENSITIVE_PROFILE_FIELDS.includes(key) &&
          !isDeepStrictEqual(playerData[key], value));
      if (verifiedBefore && trustChanged) {
        // This decision already approves publication, just like the first
        // review. The prior certification does not cover the new facts.
        updates["profileVerified"] = false;
        updates["profileVerificationStatus"] = "unverified";
        updates["profileVerifiedAt"] = fieldValue.delete();
        updates["profileVerifiedBy"] = fieldValue.delete();
        updates["profileVerificationUpdatedAt"] = stamp;
        updates["profileVerificationUpdatedBy"] = adminUid;
        updates["profileVerificationInvalidatedAt"] = stamp;
        updates["profileVerificationInvalidatedBy"] = adminUid;
        updates["profileVerificationInvalidationReason"] =
          "profile_updated_by_admin";
      }

      tx.update(playerRef, updates);
      writeProfileAccess(tx, playerUid, {...playerData, ...updates}, related);
      tx.update(declarationRef, {
        status: "approved",
        mediaAllowed: !isMinor || (guardianConsent?.mediaAllowed ??
          playerData["minorMediaConsentApproved"] === true),
        reviewedAt: stamp,
        reviewedBy: adminUid,
        updatedAt: stamp,
      });
      if (guardianConsent) {
        tx.set(privateGuardianConsentRef(playerUid), {
          ...guardianConsent,
          status: "admin_recorded",
          consentScope: {
            footballProfileVisibleToVerifiedRecruiters: true,
            contactMediatedByAdmin: true,
            mediaAllowed: guardianConsent.mediaAllowed,
          },
          recordedByAdminUid: adminUid,
          recordedAt: stamp,
          policyVersion: MINOR_CONSENT_POLICY_VERSION,
        }, {merge: true});
      }
      return {status: "approved" as const, playerUid};
    });

    logger.info("managed player declaration reviewed", {
      declarationId,
      adminUid,
      ...result,
    });

    return {
      success: true,
      code: result.status === "approved" ?
        "managed_player_declaration_approved" :
        "managed_player_declaration_rejected",
      message: result.status === "approved" ?
        "Déclaration approuvée." : "Déclaration refusée.",
      data: result,
    };
  },
);

/**
 * Met fin a la gestion d'un joueur par sa structure.
 *
 * La structure le fait quand le joueur part, l'administration en cas de
 * litige. Contrairement a endClubLink, aucune reciprocite n'est possible :
 * il n'y a personne d'autre qui pourrait s'y opposer. Le document reste --
 * l'historique est conserve -- mais il repasse par le meme mecanisme que
 * tout compte desactive (authDisabled), donc il disparait de la recherche
 * et des favoris exactement comme un compte reel qu'on desactiverait, et
 * libere la place qu'il occupait sur le plafond de la structure.
 */
export const archiveManagedPlayer = onCall(
  LOW_CPU_CALLABLE_OPTIONS,
  async (request) => {
    const {uid: callerUid, token} = await resolveCallableAuth(request);
    const playerUid = getString(request.data, "playerUid");
    if (!isSafeDocumentId(playerUid)) {
      throw new HttpsError("invalid-argument", "playerUid est requis.");
    }
    const claims = token as Record<string, unknown> | null;
    const adminClaim = claims?.["admin"] === true ||
      claims?.["platformAdmin"] === true ||
      claims?.["superAdmin"] === true;

    const playerRef = db.collection("users").doc(playerUid);
    await db.runTransaction(async (tx) => {
      const caller = await tx.get(db.collection("users").doc(callerUid));
      if (!caller.exists || accountUnavailable(caller.data())) {
        throw new HttpsError("permission-denied", "Compte inactif.");
      }
      const isAdmin = adminClaim && isActiveAdminProfile(caller.data());
      const player = await tx.get(playerRef);
      if (!player.exists || player.get("isManagedProfile") !== true) {
        throw new HttpsError("not-found", "Joueur gere introuvable.");
      }
      if (!isAdmin && (caller.get("role") !== "club" ||
          player.get("managedByClubUid") !== callerUid)) {
        throw new HttpsError(
          "permission-denied",
          "Seule la structure qui gere ce joueur, ou Adfoot, peut y mettre " +
            "fin.",
        );
      }
      if (player.get("managedPlayerArchived") === true) {
        // Older releases left a withheld document behind. A retry repairs
        // that marker without changing the original time or author.
        const projection = db.collection("public_profiles").doc(playerUid);
        if ((await tx.get(projection)).exists) tx.delete(projection);
        return;
      }

      // Sans ceci, la structure continuerait de voir "Corriger" et
      // "Ajouter une video" sur une fiche qu'elle vient elle-meme de
      // retirer : managed_player_declarations est tout ce qu'elle peut
      // relire (users/{uid} lui est ferme), et rien n'y signalait jusqu'ici
      // qu'un joueur avait ete archive. Un mirroir, pas une reecriture des
      // faits ou du statut d'examen : ce que la declaration dit rester
      // vrai historiquement, seul l'etat courant du joueur change.
      const latestDeclaration = await tx.get(
        db.collection(MANAGED_PLAYER_DECLARATIONS_COLLECTION)
          .where("managedPlayerUid", "==", playerUid)
          .orderBy("declaredAt", "desc")
          .limit(1),
      );

      // Sans ceci, les videos deja publiees de ce joueur restent visibles
      // dans le fil public indefiniment : rien d'autre ne les retouche une
      // fois son profil desactive -- syncVideoAudience ne se declenche que
      // sur une ecriture du document video lui-meme, jamais sur celle de
      // son proprietaire. Meme geste que disableManagedAccountAuth.
      const related = await readProfileAccess(tx, playerUid);
      const updates = {
        managedPlayerArchived: true,
        managedPlayerArchivedAt: fieldValue.serverTimestamp(),
        managedPlayerArchivedBy: callerUid,
        profilePublic: false,
        isSearchable: false,
        authDisabled: true,
        estActif: false,
        updatedAt: fieldValue.serverTimestamp(),
      };
      tx.update(playerRef, updates);
      tx.delete(db.collection("public_profiles").doc(playerUid));
      writeProfileAccess(
        tx, playerUid, {...player.data(), ...updates}, related,
      );
      if (!latestDeclaration.empty) {
        const declarationDoc = latestDeclaration.docs[0];
        tx.update(declarationDoc.ref, {
          managedPlayerArchived: true,
          // Sans ceci, une declaration retiree avant tout examen reste
          // "pending_review" pour toujours : le portail compte cette ligne
          // dans ses dossiers "en attente" tout en refusant de la laisser
          // examiner (voir le garde-fou sur declaration.archived cote
          // portail), un etat bloque que rien ne resorbe jamais. "withdrawn"
          // et non "rejected" : la structure a retire sa propre declaration,
          // Adfoot ne l'a jamais refusee.
          ...(declarationDoc.get("status") === "pending_review" ?
            {status: "withdrawn"} : {}),
          updatedAt: fieldValue.serverTimestamp(),
        });
      }
    });

    logger.info("managed player archived", {playerUid, by: callerUid});

    return {
      success: true,
      code: "managed_player_archived",
      message: "Joueur retiré de l’effectif de la structure.",
      data: {playerUid},
    };
  },
);
