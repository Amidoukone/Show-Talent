import test from 'node:test';
import assert from 'node:assert/strict';
import {checkStoreVersion} from '../../scripts/check-store-version.mjs';
const baseline = {android:{version:'1.1.0',build:58},ios:{version:'1.1.0',build:59}};
test('a published iOS build cannot be reused', () => {
  assert.throws(() => checkStoreVersion('version: 1.1.1+59', baseline), /ios/);
});
test('a published marketing version cannot be reused for a new release', () => {
  assert.throws(() => checkStoreVersion('version: 1.1.0+60', baseline), /must exceed/);
});
test('a newer release and build are accepted on both stores', () => {
  assert.equal(checkStoreVersion('version: 1.1.1+60', baseline).build,60);
});
