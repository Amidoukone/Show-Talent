// Read-only: compare the public bytes with the exact local release files.
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import {resolve} from 'node:path';
import {HOSTING_ENVIRONMENTS} from './hosting-domains.mjs';

const digest = (bytes) => createHash('sha256').update(bytes).digest('hex');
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
    checks.push([`${origin}/${file}`, resolve('site_pub', file)]);
  }
}
for (const file of ['index.html', 'main.dart.js', 'flutter_bootstrap.js']) {
  checks.push([`${adminOrigin}/${file}`, resolve(adminBuild, file)]);
}
for (const [url, path] of checks) {
  const response = await fetch(url, {signal: AbortSignal.timeout(60000), headers: {'Cache-Control': 'no-cache'}});
  assert.equal(response.status, 200, url);
  const remote = Buffer.from(await response.arrayBuffer());
  const local = await readFile(path);
  assert.equal(digest(remote), digest(local), `Deployed content differs: ${url}`);
  console.log(JSON.stringify({url, status: response.status, bytes: remote.length, sha256: digest(remote)}));
}
const emailLinkOrigin = `https://${HOSTING_ENVIRONMENTS[environment].emailLinkHost}`;
for (const path of ['/account/reset', '/account/verify', '/cv/view/invalid', '/passport/view/invalid', '/v/invalid', '/legal/terms.draft.html']) {
  const expected = path.includes('invalid') || path.includes('.draft.') ? 404 : 200;
  const url = `${emailLinkOrigin}${path}`;
  const response = await fetch(url, {signal: AbortSignal.timeout(30000)});
  assert.equal(response.status, expected, path);
  console.log(JSON.stringify({url, status: response.status}));
}

// The apiKey/domain anti-phishing check (auth-action.js) is a no-op if this
// generated file was never deployed, or is deployed stale -- and nothing
// else would notice, since the page just fails open silently in that case.
// Fetched fresh (never cached) and parsed the same way auth-action.js
// itself does, rather than trusted on the strength of deploy logs alone.
{
  const url = `${emailLinkOrigin}/firebase-auth-domains.generated.js`;
  const response = await fetch(url, {signal: AbortSignal.timeout(30000), headers: {'Cache-Control': 'no-cache'}});
  assert.equal(response.status, 200, url);
  const body = await response.text();
  const match = body.match(/__ADFOOT_AUTH_DOMAINS__\s*=\s*(\{[\s\S]*\});/);
  assert.ok(match, `${url} did not contain the expected domain map`);
  const domains = JSON.parse(match[1]);
  for (const hostname of hostnames) {
    const entry = domains[hostname];
    assert.ok(entry?.apiKey, `${url} is missing an apiKey for ${hostname}`);
    assert.equal(entry.projectId, HOSTING_ENVIRONMENTS[environment].alias, `${url}: wrong projectId for ${hostname}`);
  }
  console.log(JSON.stringify({url, status: response.status, hostnamesCovered: hostnames}));
}
