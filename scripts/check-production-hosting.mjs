// Read-only: compare the public bytes with the exact local release files.
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import {resolve} from 'node:path';
import {HOSTING_ENVIRONMENTS} from './hosting-domains.mjs';

const digest = (bytes) => createHash('sha256').update(bytes).digest('hex');
// Retry only interrupted GETs. Never retry a status or a content mismatch.
async function readHostedFile(url, timeout = 30000) {
  for (let attempt = 1; ; attempt++) {
    try {
      const response = await fetch(url, {
        signal: AbortSignal.timeout(timeout), headers: {'Cache-Control': 'no-cache'},
      });
      return {status: response.status, bytes: Buffer.from(await response.arrayBuffer())};
    } catch (error) {
      const code = error.cause?.code ?? error.name;
      if (attempt >= 3 || !['UND_ERR_CONNECT_TIMEOUT', 'UND_ERR_SOCKET',
        'ECONNRESET', 'ETIMEDOUT', 'EAI_AGAIN', 'TimeoutError'].includes(code)) throw error;
      console.warn(JSON.stringify({url, attempt, code, retry: true}));
      await new Promise(resolve => setTimeout(resolve, 1000 * attempt));
    }
  }
}
const environment = process.argv[2] ?? 'production';
assert.ok(['staging', 'production'].includes(environment), 'Expected staging or production');
const hostnames = HOSTING_ENVIRONMENTS[environment].hostnames;
const publicOrigins = hostnames.map((hostname) => `https://${hostname}`);
const adminOrigin = environment === 'production' ? 'https://adfoot-admin.web.app' : 'https://adfoot-admin-staging.web.app';
const adminRepo = process.env.ADFOOT_ADMIN_REPO || resolve('../..', 'WEB/Show_talent_web');
const adminBuild = resolve(adminRepo, 'build/web');
const checks = [];
for (const origin of publicOrigins) {
  // The six legal pages and their stylesheet are all listed on purpose. The
  // app, the invitation email and both store consoles link to these exact
  // URLs, and `legal/terms.html` was missing from this list for as long as it
  // was missing from the site — which is how a live 404 survived until
  // 2026-10-14. A page served without `legal/styles.css` renders unstyled,
  // which for a consent document is its own kind of broken.
  for (const file of ['index.html', 'auth-action.js',
    // The homepage is unreadable without its stylesheet and unbranded without
    // its icons, and all three were regenerated on 2026-10-14 — the site still
    // carried the old "AD.FOOT" green mark while Android and iOS shipped the
    // black ADFOOT logo.
    'styles.css', 'download/android/index.html', 'manifest.json', 'favicon.ico', 'apple-touch-icon.png',
    'legal/terms.html', 'legal/terms.en.html',
    'legal/privacy-policy.html', 'legal/privacy-policy.en.html',
    'legal/account-deletion.html', 'legal/account-deletion.en.html',
    'legal/styles.css',
    '.well-known/assetlinks.json', '.well-known/apple-app-site-association']) {
    const local = environment === 'staging' && file === '.well-known/assetlinks.json'
      ? resolve('config/assetlinks.staging.json') : resolve('site_pub', file);
    checks.push([`${origin}/${file}`, local]);
  }
}
for (const file of ['index.html', 'main.dart.js', 'flutter_bootstrap.js']) {
  checks.push([`${adminOrigin}/${file}`, resolve(adminBuild, file)]);
}
for (const [url, path] of checks) {
  const response = await readHostedFile(url, 60000);
  assert.equal(response.status, 200, url);
  const remote = response.bytes;
  const local = await readFile(path);
  assert.equal(digest(remote), digest(local), `Deployed content differs: ${url}`);
  console.log(JSON.stringify({url, status: response.status, bytes: remote.length, sha256: digest(remote)}));
}
const emailLinkOrigin = `https://${HOSTING_ENVIRONMENTS[environment].emailLinkHost}`;
for (const path of ['/account/reset', '/account/verify', '/cv/view/invalid', '/passport/view/invalid', '/v/invalid', '/legal/terms.draft.html']) {
  const expected = path.includes('invalid') || path.includes('.draft.') ? 404 : 200;
  const url = `${emailLinkOrigin}${path}`;
  const response = await readHostedFile(url);
  assert.equal(response.status, expected, path);
  console.log(JSON.stringify({url, status: response.status}));
}

// Verify that account links from the stores will work on the deployed domain.
{
  const url = `${emailLinkOrigin}/firebase-auth-domains.generated.js`;
  const response = await readHostedFile(url);
  assert.equal(response.status, 200, url);
  const body = response.bytes.toString('utf8');
  const match = body.match(/__ADFOOT_AUTH_DOMAINS__\s*=\s*(\{[\s\S]*\});/);
  assert.ok(match, `${url} did not contain the expected domain map`);
  const domains = JSON.parse(match[1]);
  for (const hostname of hostnames) {
    const entry = domains[hostname];
    assert.ok(entry?.apiKey, `${url} is missing an apiKey for ${hostname}`);
    assert.ok(entry.mobileApiKeys?.length, `${url}: mobile app keys missing for ${hostname}`);
    assert.equal(entry.projectId, HOSTING_ENVIRONMENTS[environment].alias, `${url}: wrong projectId for ${hostname}`);
  }
  console.log(JSON.stringify({url, status: response.status, hostnamesCovered: hostnames}));
}
