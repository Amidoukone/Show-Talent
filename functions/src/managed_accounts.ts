/* eslint-disable linebreak-style */
/* eslint-disable max-len */
/* eslint-disable require-jsdoc */

import {HttpsError, onCall} from "firebase-functions/v2/https";
import {Timestamp} from "firebase-admin/firestore";
import * as logger from "firebase-functions/logger";

import {auth, db, fieldValue} from "./firebase";
import {
  LOW_CPU_CALLABLE_OPTIONS,
  assertAdminCaller,
  assertAdminProvisionedRole,
  buildTemporaryPassword,
  generateHostedEmailVerificationLink,
  generateHostedPasswordResetLink,
  getString,
  isPrivilegedClaims,
  isUserNotFound,
  normalizeRole,
  privateContactRef,
  privateGuardianConsentRef,
} from "./admin_account_support";
import {EMAIL_SECRETS, sendAccountInviteEmail} from "./email_delivery";
import {completePendingMinorMediaPurge, purgeMinorPublicMedia} from "./admin_account_actions";
import {readProfileAccess, writeProfileAccess} from "./profile_access_sync";
import {accountDeletionRef, deleteAccountAuthOrQueue, reserveClubPlayerUid} from "./account_auth_deletion";
import {CLUB_LINKS_COLLECTION, LINK_STATUS, readClubEnrollmentRight} from "./club_enrollment";
import {
  isBelowMinimumPlayerAge,
  isUnderEighteen,
  MINOR_CONSENT_POLICY_VERSION,
  parseManagedBirthDate,
  validateGuardianConsent,
} from "./minor_consent";

type ProvisionedManagedAccount = {
  uid: string;
  email: string;
  role: string;
  existingUser: boolean;
  passwordSetupLink?: string;
  emailVerificationLink?: string | null;
  /**
   * Whether the invitation was e-mailed to the new member.
   *
   * `passwordSetupLink` stays in the response whatever this says. The portal
   * shows it either way, so an SMTP outage costs an extra copy-paste and
   * never an account nobody can reach.
   */
  inviteEmailSent: boolean;
  /** Coarse reason the invitation was not sent, when it was not. */
  inviteEmailReason: string | null;
};

/** Qui provisionne un compte, et a quel titre. */
export type ProvisionActor = {
  /** uid de l'acteur : administrateur, ou club habilite. */
  uid: string;
  /** Nature de l'acteur. */
  kind: "admin" | "club";
};

/** Ce dont le coeur de provisionnement a besoin, deja valide. */
export type ProvisionAccountParams = {
  email: string;
  displayName: string;
  role: string;
  phone: string;
  rawBirthDate: unknown;
  rawGuardianConsent: unknown;
  actor: ProvisionActor;
  clubDeclaration?: {
    linkId: string;
    clubUid: string;
    agreementRef: string | null;
    declaredFacts: Record<string, unknown>;
  };
};

/**
 * Cree ou met a jour un compte provisionne, et envoie son invitation.
 *
 * Extrait de provisionManagedAccount sans changer une ligne de sa logique,
 * pour que l'enrolement par un club emprunte exactement le meme chemin.
 *
 * C'est le seul endroit de la plateforme ou un compte nait. Le dupliquer pour
 * les clubs aurait cree un second chemin ou chaque garde-fou lie aux mineurs
 * serait a reimplementer, et ou l'oubli d'un seul ne se verrait pas : un
 * consentement de tuteur non exige, une purge de medias non declenchee, une
 * projection de mineur non supprimee. Un chemin, donc, et un appelant de plus.
 *
 * L'acteur remplace l'administrateur dans les champs de provenance. Ce que
 * `createdByAdmin` signifie n'a pas change pour autant : il dit « ce compte a
 * ete provisionne, il ne s'est pas inscrit seul », ce qui est ce que tous ses
 * lecteurs en font, de assertManagedTarget a la purge des comptes non
 * verifies. `provisionedBy` dit la verite plus fine, sans renommer un champ
 * que les deux depots lisent.
 *
 * @param {ProvisionAccountParams} params Donnees deja validees par l'appelant.
 * @return {Promise<{success: boolean, code: string, message: string, data: ProvisionedManagedAccount}>} Compte provisionne.
 */
export async function provisionAccountCore(
  params: ProvisionAccountParams,
): Promise<{
  success: boolean;
  code: string;
  message: string;
  data: ProvisionedManagedAccount;
}> {
  const {email, displayName, role, phone, actor} = params;
  const actorUid = actor.uid;
  if (actor.kind === "club" && params.rawGuardianConsent != null) {
    throw new HttpsError(
      "permission-denied",
      "L'accord parental doit etre examine par l'administration Adfoot.",
    );
  }
  const rawBirthDate = params.rawBirthDate;
  let birthDate: Date | null = null;
  let guardianConsent: ReturnType<typeof validateGuardianConsent> | null = null;
  let isMinor = false;
  if (role === "joueur") {
    birthDate = parseManagedBirthDate(rawBirthDate);
    if (!birthDate) {
      throw new HttpsError(
        "invalid-argument",
        "Une date de naissance valide est requise pour provisionner un joueur.",
      );
    }
    if (isBelowMinimumPlayerAge(birthDate)) {
      throw new HttpsError(
        "failed-precondition",
        "Adfoot accueille les joueurs à partir de 13 ans.",
      );
    }
    isMinor = isUnderEighteen(birthDate);
    if (isMinor && params.rawGuardianConsent != null) {
      guardianConsent = validateGuardianConsent(
        params.rawGuardianConsent,
      );
    }
  }

  let userRecord;
  let existingUser = false;
  let reservedUid: string | undefined;

  try {
    userRecord = await auth.getUserByEmail(email);
    existingUser = true;
  } catch (error) {
    if (!isUserNotFound(error)) {
      logger.error("managed account lookup failed", error);
      throw error;
    }

    if (params.clubDeclaration) reservedUid = await reserveClubPlayerUid(email);
    try {
      userRecord = await auth.createUser({
        ...(reservedUid ? {uid: reservedUid} : {}),
        email,
        displayName,
        password: buildTemporaryPassword(),
        disabled: isMinor && !guardianConsent,
        emailVerified: true,
      });
    } catch (creationError) {
      const code = (creationError as {code?: string}).code;
      if (reservedUid && (code === "auth/uid-already-exists" ||
          code === "auth/email-already-exists")) {
        await accountDeletionRef(reservedUid).delete();
      }
      if (params.clubDeclaration && code === "auth/email-already-exists") {
        throw new HttpsError("already-exists", "Un compte existe déjà avec cette adresse.");
      }
      throw creationError;
    }
  }

  if (existingUser && (actor.kind === "club" || params.clubDeclaration)) {
    throw new HttpsError(
      "already-exists",
      "Un compte existe deja. Proposez un rattachement a son titulaire.",
    );
  }

  if (!reservedUid && (await accountDeletionRef(userRecord.uid).get()).exists) {
    throw new HttpsError("failed-precondition", "La suppression de ce compte est en cours ou finalisee.");
  }

  if (existingUser && isPrivilegedClaims(userRecord.customClaims)) {
    throw new HttpsError(
      "permission-denied",
      "Un compte avec claims admin ne peut pas etre provisionne " +
        "comme compte metier.",
    );
  }

  const existingDoc = reservedUid ? null :
    await db.collection("users").doc(userRecord.uid).get();
  const existingData = existingDoc?.data() ?? {};
  const existingRole = normalizeRole(
    getString(existingData, "role"),
  );

  if (existingRole && existingRole !== role) {
    throw new HttpsError(
      "already-exists",
      "Un compte existe déjà avec un autre rôle."
    );
  }

  if (
    existingUser &&
    (userRecord.displayName !== displayName || userRecord.disabled === true)
  ) {
    userRecord = await auth.updateUser(userRecord.uid, {
      displayName,
      disabled: userRecord.disabled && (isMinor || existingData.isMinorProfile === true ||
        existingData.minorProtectionRequired === true),
    });
  }

  // The address is trusted the moment an admin provisions it, and saying so
  // here is what makes the account usable immediately.
  //
  // There is no self-signup on this platform: an admin types the address
  // and the invitation is delivered to it, so nobody arrives without an
  // admin vouching for their mailbox. Leaving the flag false only moved the
  // cost around. The profile below was written `estActif: false`, the
  // portal showed the member "Inactif / Acces limite", and it stayed that
  // way even after the password was set -- completing a reset updates
  // Firebase Auth and nothing else. The profile was reconciled only on the
  // member's first mobile sign-in, by the repair callable, so an operator
  // looking at the portal in between saw an account that appeared broken
  // and had no button that would fix it.
  //
  // It grants no new access. The account still holds the random temporary
  // password from createUser, which nobody knows, so the only way in
  // remains the link e-mailed to that same address. What changes is that
  // the verification link is no longer minted at all: setting the password
  // is the single action asked of the member.
  if (!userRecord.emailVerified) {
    userRecord = await auth.updateUser(userRecord.uid, {
      emailVerified: true,
    });
  }

  const previouslyExisted = existingDoc?.exists === true;
  const initiallyDisabled = existingData.authDisabled === true;
  const {purgeMinorMedia, purgeUserData, consentPending} = await db.runTransaction(async (provisionBatch) => {
    // Every value preserved below comes from this transaction's snapshot,
    // including privacy, counters and parental consent withdrawn meanwhile.
    const userRef = db.collection("users").doc(userRecord.uid);
    const existingDoc = await provisionBatch.get(userRef);
    const existingData = existingDoc.data() ?? {};
    const contact = await provisionBatch.get(privateContactRef(userRecord.uid));
    const existingContactData = contact.data() ?? {};
    const guardian = await provisionBatch.get(privateGuardianConsentRef(userRecord.uid));
    const deletion = await provisionBatch.get(accountDeletionRef(userRecord.uid));
    const declaration = params.clubDeclaration;
    const club = declaration ? await provisionBatch.get(
      db.collection("users").doc(declaration.clubUid),
    ) : null;
    if (reservedUid ? deletion.get("state") !== "provisioning" : deletion.exists) {
      throw new HttpsError("failed-precondition", "La suppression de ce compte est en cours ou finalisee.");
    }
    if (declaration) {
      const right = readClubEnrollmentRight(club?.data());
      if (!club?.exists || club.get("role") !== "club" ||
        club.get("authDisabled") === true ||
        (actor.kind === "club" && (!right.active ||
          right.agreementRef !== declaration.agreementRef))) {
        throw new HttpsError("failed-precondition", "Le droit du club a change. Rechargez son dossier.");
      }
    }
    if (previouslyExisted && !existingDoc.exists) {
      throw new HttpsError("not-found", "Le compte a ete supprime.");
    }
    const currentRole = normalizeRole(getString(existingData, "role"));
    if ((currentRole && currentRole !== role) ||
      ((actor.kind === "club" || declaration) && existingDoc.exists)) {
      throw new HttpsError("already-exists", "Le compte existe deja. Rechargez son profil.");
    }
    if (!initiallyDisabled && existingData.authDisabled === true) {
      throw new HttpsError("failed-precondition", "Le compte vient d'etre desactive. Rechargez son profil.");
    }
    const currentBirthDate = parseManagedBirthDate(existingContactData.birthDate);
    const effectiveBirthDate = birthDate ?? currentBirthDate;
    const isMinor = effectiveBirthDate ? isUnderEighteen(effectiveBirthDate) :
      existingData.isMinorProfile === true || existingData.minorProtectionRequired === true;
    const purgeMinorMedia = isMinor && (
      existingData.minorMediaPurgePending === true ||
      existingData.minorMediaConsentApproved !== true ||
      guardianConsent?.mediaAllowed === false
    );
    const guardianApprovalRecorded = isMinor && (
      guardianConsent !== null || existingData.minorProfileApproved === true
    );
    const identityChanged = existingDoc.exists && (
      existingData.nom !== displayName ||
      (Boolean(phone) && phone !== existingContactData.phone) ||
      (birthDate !== null && currentBirthDate?.getTime() !== birthDate.getTime())
    );
    const verified = existingData.profileVerified === true ||
      existingData.profileVerificationStatus === "verified";
    const related = await readProfileAccess(provisionBatch, userRecord.uid);
    const updates = {
      uid: userRecord.uid,
      nom: displayName,
      role,
      photoProfil: purgeMinorMedia ? "" : existingData.photoProfil ?? "",
      estActif: userRecord.emailVerified && userRecord.disabled !== true,
      authDisabled: userRecord.disabled === true,
      emailVerified: userRecord.emailVerified,
      emailVerifiedAt: existingData.emailVerifiedAt ?? fieldValue.serverTimestamp(),
      dateInscription: existingDoc.exists ?
        (existingData.dateInscription ?? fieldValue.serverTimestamp()) :
        fieldValue.serverTimestamp(),
      dernierLogin: existingDoc.exists ?
        (existingData.dernierLogin ?? fieldValue.serverTimestamp()) :
        fieldValue.serverTimestamp(),
      followers: existingData.followers ?? 0,
      followings: existingData.followings ?? 0,
      followersList: existingData.followersList ?? [],
      followingsList: existingData.followingsList ?? [],
      profilePublic: existingData.profilePublic ?? true,
      allowMessages: isMinor ? false : existingData.allowMessages ?? true,
      minorProfileApproved: guardianApprovalRecorded,
      isMinorProfile: isMinor,
      minorMediaConsentApproved: isMinor && (
        guardianConsent?.mediaAllowed ??
      existingData.minorMediaConsentApproved === true
      ),
      ...(isMinor && guardianConsent ? {
        minorConsentWithdrawnAt: fieldValue.delete(),
        minorConsentWithdrawnByAdminUid: fieldValue.delete(),
      } : {}),
      ...(purgeMinorMedia ? {
        cvUrl: fieldValue.delete(),
        videosPubliees: [],
        minorMediaPurgePending: true,
      } : {}),
      createdByAdmin: true,
      ...(existingDoc.exists ? {} : {profileSubmissionRequired: true}),
      createdByAdminUid: existingData.createdByAdminUid ??
      (existingDoc.exists ? null : actorUid),
      adminCreatedAt: existingData.adminCreatedAt ??
      (existingDoc.exists ? null : fieldValue.serverTimestamp()),
      invitedBy: actorUid,
      provisionedBy: existingData.provisionedBy ??
      (existingDoc.exists ? null : {uid: actorUid, kind: actor.kind}),
      ...(isMinor && !guardianApprovalRecorded ? {} : {
        invitedAt: existingData.invitedAt ?? fieldValue.serverTimestamp(),
      }),
      ...(identityChanged && verified ? {
        profileVerified: false,
        profileVerificationStatus: "pending",
        profileVerificationUpdatedAt: fieldValue.serverTimestamp(),
        profileVerificationUpdatedBy: actorUid,
        profileVerificationInvalidatedAt: fieldValue.serverTimestamp(),
        profileVerificationInvalidatedBy: actorUid,
        profileVerificationInvalidationReason: "profile_updated_by_admin",
      } : {}),
      updatedAt: fieldValue.serverTimestamp(),
    };
    if (reservedUid) provisionBatch.delete(deletion.ref);
    provisionBatch.set(userRef, updates, {merge: true});
    if (declaration && club) {
      provisionBatch.set(db.collection(CLUB_LINKS_COLLECTION).doc(declaration.linkId), {
        id: declaration.linkId,
        clubUid: declaration.clubUid,
        clubName: String(club.get("nomClub") ?? club.get("nom") ?? "").trim(),
        playerUid: userRecord.uid,
        status: LINK_STATUS.declared,
        declaredFacts: declaration.declaredFacts,
        declaredUnderAgreementRef: declaration.agreementRef,
        declaredAt: fieldValue.serverTimestamp(),
        declaredBy: actorUid,
        declaredByAdmin: actor.kind === "admin",
        updatedAt: fieldValue.serverTimestamp(),
      });
    }
    provisionBatch.set(privateContactRef(userRecord.uid), {
      email,
      phone: phone || existingContactData.phone || null,
      ...(birthDate ? {birthDate: Timestamp.fromDate(birthDate)} : {}),
    }, {merge: true});
    if (isMinor && guardianConsent) {
      provisionBatch.set(privateGuardianConsentRef(userRecord.uid), {
        ...guardianConsent,
        status: "admin_recorded",
        consentScope: {
          footballProfileVisibleToVerifiedRecruiters: true,
          contactMediatedByAdmin: true,
          mediaAllowed: guardianConsent.mediaAllowed,
        },
        recordedByAdminUid: actorUid,
        recordedAt: fieldValue.serverTimestamp(),
        policyVersion: MINOR_CONSENT_POLICY_VERSION,
        withdrawnAt: fieldValue.delete(),
        withdrawnByAdminUid: fieldValue.delete(),
        withdrawalSource: fieldValue.delete(),
      }, {merge: true});
    } else if (isMinor && !guardianApprovalRecorded && !guardian.exists) {
      provisionBatch.set(privateGuardianConsentRef(userRecord.uid), {
        status: "pending",
        consentScope: {
          footballProfileVisibleToVerifiedRecruiters: false,
          contactMediatedByAdmin: true,
          mediaAllowed: false,
        },
        requestedByAdminUid: actorUid,
        requestedAt: fieldValue.serverTimestamp(),
        policyVersion: MINOR_CONSENT_POLICY_VERSION,
      });
    } else {
      if (!isMinor) {
        provisionBatch.delete(privateGuardianConsentRef(userRecord.uid));
      }
    }
    if (isMinor) {
      provisionBatch.delete(
        db.collection("public_profiles").doc(userRecord.uid),
      );
    }
    writeProfileAccess(provisionBatch, userRecord.uid, {
      ...existingData, ...updates,
    }, related);
    return {purgeMinorMedia, purgeUserData: existingData,
      consentPending: isMinor && !guardianApprovalRecorded};
  }).catch(async (error) => {
    if (!existingUser) {
      try {
        const current = await db.collection("users").doc(userRecord.uid).get();
        if (!current.exists) {
          await deleteAccountAuthOrQueue(userRecord.uid, "failed_provisioning");
        }
      } catch (cleanupError) {
        logger.error("failed provisioning Auth cleanup incomplete", {
          uid: userRecord.uid, error: cleanupError,
        });
      }
    }
    throw error;
  });

  if (purgeMinorMedia) {
    try {
      await completePendingMinorMediaPurge(userRecord.uid, purgeMinorPublicMedia, purgeUserData);
    } catch (error) {
      if (!params.clubDeclaration) throw error;
      logger.error("declared player media purge pending", {uid: userRecord.uid, error});
      return {
        success: true,
        code: "managed_account_created",
        message: "Joueur déclaré. Traitement des médias en attente.",
        data: {
          uid: userRecord.uid, email, role, existingUser,
          inviteEmailSent: false, inviteEmailReason: "minor_media_purge_pending",
        },
      };
    }
  }

  if (consentPending || userRecord.disabled) {
    return {
      success: true,
      code: existingUser ? "managed_account_updated" : "managed_account_created",
      message: "Dossier enregistré. L’administration doit valider l’accès avant l’invitation.",
      data: {uid: userRecord.uid, email, role, existingUser, inviteEmailSent: false,
        inviteEmailReason: consentPending ? "guardian_consent_pending" : "account_disabled"},
    };
  }

  const latest = await db.collection("users").doc(userRecord.uid).get();
  if (!latest.exists || latest.get("authDisabled") === true ||
      ((latest.get("isMinorProfile") || latest.get("minorProtectionRequired")) &&
       (latest.get("minorProfileApproved") !== true ||
        (await privateGuardianConsentRef(userRecord.uid).get()).get("status") !== "admin_recorded"))) {
    throw new HttpsError("failed-precondition", "L’accès doit être validé avant l’invitation.");
  }

  let passwordSetupLink: string | undefined;
  let emailVerificationLink: string | null = null;
  let invite: {sent: boolean; reason?: string} = {
    sent: false, reason: "activation_link_unavailable",
  };
  try {
    passwordSetupLink = await generateHostedPasswordResetLink(email);
    emailVerificationLink = userRecord.emailVerified ?
      null : await generateHostedEmailVerificationLink(email);
  } catch (error) {
    if (actor.kind !== "club") throw error;
    // The account and declaration are already committed. A club cannot
    // recreate this player on retry; report the invitation failure honestly
    // so the operator can resend it through the existing admin action.
    logger.error("club player activation link unavailable", {
      uid: userRecord.uid, error,
    });
  }

  // Last, and after the commit above on purpose. The account exists in Auth
  // and Firestore by now, so a relay that refuses the message costs an
  // e-mail, not a half-created member. sendAccountInviteEmail never throws
  // for the same reason.
  if (passwordSetupLink) {
    invite = await sendAccountInviteEmail({
      to: email,
      displayName,
      passwordSetupLink,
    });
  }

  return {
    success: true,
    code: existingUser ?
      "managed_account_updated" :
      "managed_account_created",
    message: existingUser ?
      "Compte géré mis à jour." :
      "Compte géré créé.",
    data: {
      uid: userRecord.uid,
      email,
      role,
      existingUser,
      ...(actor.kind === "admin" ? {
        passwordSetupLink,
        emailVerificationLink,
      } : {}),
      inviteEmailSent: invite.sent,
      inviteEmailReason: invite.reason ?? null,
    } satisfies ProvisionedManagedAccount,
  };
}

/**
 * Provisionne un compte sur demande d'un administrateur.
 *
 * Enveloppe qui lit la charge utile et valide le role, puis delegue a
 * provisionAccountCore. La logique de creation n'est pas ici : elle est
 * partagee avec l'enrolement par un club, voir club_enrollment.ts.
 */
export const provisionManagedAccount = onCall(
  {...LOW_CPU_CALLABLE_OPTIONS, secrets: EMAIL_SECRETS},
  async (request) => {
    const adminUid = await assertAdminCaller(request);

    const email = getString(request.data, "email").toLowerCase();
    const displayName =
      getString(request.data, "nom") || getString(request.data, "displayName");
    const rawRole = getString(request.data, "role");
    const phone = getString(request.data, "phone");

    if (!email || !displayName || !rawRole) {
      throw new HttpsError(
        "invalid-argument",
        "email, nom et rôle sont requis."
      );
    }

    return provisionAccountCore({
      email,
      displayName,
      role: assertAdminProvisionedRole(rawRole),
      phone,
      rawBirthDate: request.data?.birthDate,
      rawGuardianConsent: request.data?.guardianConsent,
      actor: {uid: adminUid, kind: "admin"},
    });
  },
);
