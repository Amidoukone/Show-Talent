import assert from 'node:assert/strict';
import {isDeepStrictEqual} from 'node:util';
import test from 'node:test';
import {checkGroupFields} from '../../scripts/check-deployed-firestore-indexes.mjs';

test('receipt erasure requires both collection-group indexes ready', async () => {
  const queryScope = 'COLLECTION_GROUP';
  const order = 'ASCENDING';
  const fields = ['senderUid', 'recipientUid'].map(fieldPath => ({
    collectionGroup: 'messages', fieldPath, indexes: [{order, queryScope}],
  }));
  const config = (fieldPath, state, scope = queryScope) => ({indexConfig: {indexes: [
    {state, queryScope: scope, fields: [{fieldPath, order}]},
  ]}});
  assert.deepEqual(await checkGroupFields(fields, (_, field) => config(field, 'READY')), []);
  assert.deepEqual(await checkGroupFields(fields, (_, field) => field === 'senderUid' ?
    config(field, 'READY', 'COLLECTION') : config(field, 'CREATING')),
  ['messages/senderUid (ABSENT)', 'messages/recipientUid (CREATING)']);
  await assert.rejects(checkGroupFields(fields, async () => {throw Error('offline');}), /offline/);
});
import {planProjectionRepair, validatePlan} from '../../scripts/projection-maintenance.mjs';
import {errorMetadata, readLogPage, requestMetrics, requestSummary, scanPages} from '../../scripts/runtime-summary.mjs';
import {compareAdminClaims} from '../../scripts/admin-claim-consistency.mjs';

test('admin audit follows Auth pages and reports discrepancies in both directions', async () => {
  const profiles = new Map(['valid', 'missing', 'orphan', 'disabled'].map(id => [id, {role: 'admin'}]));
  const result = await compareAdminClaims(profiles, async (_, token) => token ?
    {users: [{uid: 'disabled', disabled: true, customClaims: {admin: true}},
      {uid: 'auth-only', customClaims: {platformAdmin: true}}]} :
    {users: [{uid: 'valid', customClaims: {superAdmin: true}}, {uid: 'missing'}], pageToken: 'more'});
  assert.equal(result.checked, 4);
  assert.equal(result.active, 1);
  assert.deepEqual(result.issues, {missingAdminRole: 1, orphanProfiles: 1,
    missingAdminClaim: 1, suspensionMismatch: 1});
  assert.doesNotMatch(JSON.stringify(result), /auth-only|valid/);
});

test('repair allows only missing flags or an absent withheld record', () => {
  const fields = {profileState: 'published', isManagedProfile: false};
  const expected = {uid: 'p', ...fields};
  const plan = (stored, target = expected) => planProjectionRepair(stored, target, isDeepStrictEqual);
  assert.deepEqual(plan({uid: 'p'}), {kind: 'metadata', fields});
  assert.equal(plan(expected), null);
  assert.throws(() => plan(undefined));
  assert.throws(() => plan({uid: 'other'}));
  assert.throws(() => plan({uid: 'p', isManagedProfile: true}));
  assert.throws(() => plan({uid: 'p', extra: true}));
  const hidden = {uid: 'p', profileState: 'withheld', isMinorProfile: false, allowMessages: false};
  assert.equal(plan(undefined, hidden).kind, 'withheld');
  assert.throws(() => plan(undefined, {...hidden, nom: 'private'}));
  assert.throws(() => plan(undefined, {...hidden, isMinorProfile: true}));
  validatePlan({metadata: 0, withheld: 0}, {metadata: 6, withheld: 1});
  assert.throws(() => validatePlan({metadata: 5, withheld: 1}, {metadata: 6, withheld: 1}));
});

test('runtime errors keep quota codes without logging request data', () => {
  const error = errorMetadata({logName: 'projects/p/logs/cloudaudit.googleapis.com%2Factivity',
    protoPayload: {methodName: 'UpdateFunction', status: {code: 8, message: 'quota PRIVATE'}},
    httpRequest: {requestUrl: 'PRIVATE'}, textPayload: 'PRIVATE'});
  assert.equal(error.source, 'audit');
  assert.equal(error.rpcCode, 8);
  assert.equal(error.quota, true);
  assert.doesNotMatch(JSON.stringify(error), /PRIVATE/);
});

test('a read quota retries only the affected page once and propagates persistent errors', async () => {
  const calls = [];
  const list = async (_, token) => {
    calls.push(token);
    throw Object.assign(new Error('throttled'), {original: {original: {status: 429}}});
  };
  await assert.rejects(readLogPage(list, 'filter', 'page2', async ms => calls.push(ms)), /throttled/);
  assert.deepEqual(calls, ['page2', 65000, 'page2']);
  await assert.rejects(readLogPage(async () => { throw new Error('denied'); }, '', '', assert.fail), /denied/);
});

test('runtime scan follows empty pages and fails closed on truncation', async () => {
  const page = async (_, token) => token ? {entries: [1]} : {nextPageToken: 'more'};
  const seen = [];
  assert.equal(await scanPages(page, '', v => seen.push(v), 1), false);
  assert.equal(await scanPages(page, '', v => seen.push(v), 2), true);
  assert.deepEqual(seen, [1]);
});

test('runtime metrics distinguish no traffic from missing latency and 5xx', () => {
  const probe = requestMetrics({status: 404, requestUrl: 'https://example.com/v/invalid?key=PRIVATE'});
  assert.equal(requestSummary([probe]).invalidLinkChecks, 1);
  assert.doesNotMatch(JSON.stringify(probe), /PRIVATE/);
  assert.equal(requestSummary([]).p95Ms, null);
  const result = requestSummary([{status: 200, latency: '0.120s'}, {status: 404},
    {status: 503, latency: '2s'}]);
  assert.equal(result.p50Ms, 120);
  assert.equal(result.p95Ms, 2000);
  assert.equal(result.measured, 2);
  assert.equal(result.serverErrors, 1);
});
