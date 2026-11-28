/** Identifies the provisioned support inbox for admin invitations.
 * @param {string} uid Firebase Auth identity.
 * @param {string} role Normalized profile role.
 * @param {string | undefined} email Address from Firebase Auth.
 * @return {boolean} Whether the support invitation is available.
 */
export function isSupportInvitationTarget(
  uid: string, role: string, email?: string,
): boolean {
  return uid === "adfoot-support" && role === "fan" &&
    email?.toLowerCase() === "support@adfoot.org";
}

/** Limits certification decisions on an adult outside the managed roles.
 * @param {string} role Normalized profile role.
 * @param {object} data Current user document.
 * @param {object} patch Requested profile update.
 * @return {boolean} Whether this certification change is permitted.
 */
export function canReviewSubmittedAccount(
  role: string, data: Record<string, unknown>, patch: Record<string, unknown>,
): boolean {
  if ((role !== "joueur" && role !== "fan") || data.isMinorProfile !== false ||
      Object.keys(patch).some((key) => ![
        "profileVerified", "profileVerificationStatus",
        "profileVerificationNote",
      ].includes(key))) return false;

  if (data.profileVerified === true) {
    return patch.profileVerified === false &&
      patch.profileVerificationStatus === "unverified";
  }
  return data.profileVerificationStatus === "pending" &&
    patch.profileVerified === true &&
    patch.profileVerificationStatus === "verified";
}
