import test from 'node:test';
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {emptyFollowFields, isArchivedMarker, verifyProductionPlan} from '../../scripts/repair-profile-residue.mjs';

test('production rejects changed profiles, populated lists and unrelated fields', () => {
  const ids = ['a', 'b', 'c', 'd', 'e'];
  const digest = createHash('sha256').update(JSON.stringify(ids)).digest('hex');
  const rows = ids.map(id => ({doc: {id, ref: {path: 'users/' + id}}, fields: {followersList: []}}));
  verifyProductionPlan([...rows].reverse(), digest);
  assert.throws(() => verifyProductionPlan(rows.slice(1), digest));
  assert.throws(() => verifyProductionPlan(rows, '0'.repeat(64)));
  for (const patch of [{owner: {}}, {doc: {id: 'f', ref: {path: 'users/f'}}},
    {doc: {id: 'a', ref: {path: 'public_profiles/a'}}},
    {fields: {followersList: ['link']}}, {fields: {videos: []}}]) {
    assert.throws(() => verifyProductionPlan([{...rows[0], ...patch}, ...rows.slice(1)], digest));
  }
});

test('only empty legacy lists are eligible, never counters or active links', () => {
  assert.deepEqual(emptyFollowFields({followers: 5}), {});
  assert.deepEqual(emptyFollowFields({followers: 5, followersList: []}), {followersList: []});
  for (const value of [['member'], 0, {}, null]) {
    assert.throws(() => emptyFollowFields({followersList: [], followingsList: value}));
  }
});

test('only a disabled archived profile with a matching minimal marker is eligible', () => {
  const user = {isManagedProfile: true, managedPlayerArchived: true, authDisabled: true};
  const marker = {uid: 'p', profileState: 'withheld', profileWithholdReason: 'account_disabled', allowMessages: false};
  assert.ok(isArchivedMarker('p', user, marker));
  for (const edit of [{managedPlayerArchived: false}, {isSearchable: true}, {authDisabled: false}]) {
    assert.equal(isArchivedMarker('p', {...user, ...edit}, marker), false);
  }
  for (const edit of [{uid: 'x'}, {nom: 'X'}, {profileState: 'published'}, {allowMessages: true}]) {
    assert.equal(isArchivedMarker('p', user, {...marker, ...edit}), false);
  }
});
