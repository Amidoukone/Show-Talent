import test from 'node:test';
import assert from 'node:assert/strict';
import {canReviewSubmittedAccount, isSupportInvitationTarget} from '../../functions/src/admin_account_permissions.ts';

test('only the provisioned support identity receives the special invitation', () => {
  assert.equal(isSupportInvitationTarget('adfoot-support', 'fan', 'support@adfoot.org'), true);
  for (const args of [
    ['other', 'fan', 'support@adfoot.org'],
    ['adfoot-support', 'admin', 'support@adfoot.org'],
    ['adfoot-support', 'fan', 'other@example.org'],
    ['adfoot-support', 'fan', undefined],
  ]) assert.equal(isSupportInvitationTarget(...args), false);
});

test('review of a non-managed account only approves a pending adult dossier', () => {
  const user = {isMinorProfile: false, profileVerificationStatus: 'pending'};
  const approval = {profileVerified: true, profileVerificationStatus: 'verified', profileVerificationNote: 'ok'};
  for (const role of ['joueur', 'fan']) assert.equal(canReviewSubmittedAccount(role, user, approval), true);
  for (const [role, data, patch] of [
    ['admin', user, approval],
    ['joueur', {...user, isMinorProfile: true}, approval],
    ['joueur', {...user, profileVerificationStatus: 'rejected'}, approval],
    ['fan', user, {...approval, nom: 'Change'}],
    ['fan', user, {...approval, guardianConsent: {}}],
    ['fan', user, {...approval, profileVerified: false}],
  ]) assert.equal(canReviewSubmittedAccount(role, data, patch), false);
});

test('withdrawal of an adult badge only changes its certification', () => {
  const adult = {profileVerified: true, profileVerificationStatus: 'verified', isMinorProfile: false};
  const withdrawal = {profileVerified: false, profileVerificationStatus: 'unverified'};
  assert.equal(canReviewSubmittedAccount('joueur', adult, withdrawal), true);
  assert.equal(canReviewSubmittedAccount('joueur', adult, {...withdrawal, role: 'club'}), false);
  assert.equal(canReviewSubmittedAccount('joueur', {...adult, profileVerified: false}, withdrawal), false);
});
