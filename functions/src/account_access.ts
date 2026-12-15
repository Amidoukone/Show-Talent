// A pending purge can be retried by the account holder. Keep this state
// separate from an Auth suspension, which prevents self-service deletion.
export const accountUnavailable = (data?: FirebaseFirestore.DocumentData) =>
  !data || data.authDisabled === true || data.accountErasurePending === true ||
  data.managedPlayerArchived === true;

// A managed player needs a first approved submission.
export const unpublishedManagedPlayer = (
  data: FirebaseFirestore.DocumentData,
) =>
  data.managedPlayerArchived === true ||
  (data.isManagedProfile === true && data.profileSubmittedAt == null);
