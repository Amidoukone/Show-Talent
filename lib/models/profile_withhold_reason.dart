/// Mirrors the ProfileWithholdReason union in
/// functions/src/public_profile_projection.ts. Only an adult profile is ever
/// withheld this way -- a minor's withholding stays a true absence of
/// document, so no wire value for it exists here. `unknown` is the forward
/// compatibility fallback for a reason this build predates.
enum ProfileWithholdReason {
  accountDisabled,
  pendingReview,
  rejected,
  notSubmitted,
  unknown,
}

ProfileWithholdReason profileWithholdReasonFromWire(Object? value) {
  switch (value) {
    case 'account_disabled':
      return ProfileWithholdReason.accountDisabled;
    case 'pending_review':
      return ProfileWithholdReason.pendingReview;
    case 'rejected':
      return ProfileWithholdReason.rejected;
    case 'not_submitted':
      return ProfileWithholdReason.notSubmitted;
    default:
      return ProfileWithholdReason.unknown;
  }
}

/// Thrown by [ProfileRepository.fetchUser] when a third party's
/// `public_profiles` document exists but is a withheld tombstone (see
/// withheldProjection() in functions/src/public_profile_projection.ts)
/// rather than a publishable profile. Distinct from the document being
/// entirely absent, which still means "not found" and returns null.
class ProfileWithheldException implements Exception {
  const ProfileWithheldException(this.reason);

  final ProfileWithholdReason reason;

  @override
  String toString() => 'ProfileWithheldException($reason)';
}
