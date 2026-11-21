import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {test} from 'node:test';
import {assertLegalPublication} from '../../scripts/legal-publication.mjs';

const config = {
  requiredVersion: '1.3', termsUrl: 'terms.html', termsUrlEn: 'terms.en.html',
  privacyUrl: 'privacy-policy.html', privacyUrlEn: 'privacy-policy.en.html',
};
const local = async name => new Response(await readFile(new URL('../../site_pub/legal/' + name, import.meta.url)));

test('published terms and privacy match their own release in both languages', async () => {
  const visited = [];
  await assertLegalPublication(config, name => { visited.push(name); return local(name); });
  assert.equal(new Set(visited).size, 4);
});

test('a 200 serving older terms or the wrong privacy language blocks activation', async () => {
  await assert.rejects(assertLegalPublication(config, () => new Response('<p>Version 1.2</p>')), /Refusing to arm/);
  await assert.rejects(assertLegalPublication(config, name =>
    local(name === config.privacyUrlEn ? config.privacyUrl : name)), /privacy-policy.en.html/);
  await assert.rejects(assertLegalPublication({...config, requiredVersion:'9.9'}, local), /Gate version/);
});
