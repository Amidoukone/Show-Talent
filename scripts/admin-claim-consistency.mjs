export const adminKeys = ['admin', 'platformAdmin', 'superAdmin'];

// Retain only candidate UIDs and access flags while paging through Auth.
export async function compareAdminClaims(profiles, listUsers) {
  const pending = new Map(profiles);
  const issues = {};
  const note = name => { issues[name] = (issues[name] ?? 0) + 1; };
  let checked = 0;
  let privileged = 0;
  let active = 0;
  let token;
  do {
    const page = await listUsers(1000, token);
    token = page.pageToken;
    for (const account of page.users) {
      checked++;
      const profile = pending.get(account.uid);
      const claim = adminKeys.some(key => account.customClaims?.[key] === true);
      if (claim) privileged++;
      if (!claim && !profile) continue;
      pending.delete(account.uid);
      if (!profile || profile.role !== 'admin') note('missingAdminRole');
      if (!claim) note('missingAdminClaim');
      if (!profile) continue;
      if (!!account.disabled !== (profile.authDisabled === true)) note('suspensionMismatch');
      if (profile.managedPlayerArchived === true || profile.accountErasurePending === true) {
        note('unavailableAdmin');
      } else if (!account.disabled && !profile.authDisabled && profile.role === 'admin' && claim) {
        active++;
      }
    }
  } while (token);
  if (pending.size) issues.orphanProfiles = pending.size;
  if (!active) note('noActiveAdmin');
  return {checked, privileged, active, signals: profiles.size, issues};
}
