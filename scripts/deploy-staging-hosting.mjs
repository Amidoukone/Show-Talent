// Isolate the test certificate from the production domain, even on failure.
import {execFileSync} from 'node:child_process';
import {cpSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync} from 'node:fs';
import {createRequire} from 'node:module';
import {dirname, join} from 'node:path';

const require = createRequire(import.meta.url);
const cli = join(dirname(require.resolve('firebase-tools/package.json')), 'lib/bin/firebase.js');
const {hosting} = JSON.parse(readFileSync('firebase.json', 'utf8'));
if (hosting.public !== 'site_pub' || hosting.target !== 'marketing') {
  throw new Error('Unexpected Firebase Hosting configuration');
}
mkdirSync('build', {recursive: true});
const dir = mkdtempSync('build/hosting-staging-');
const site = join(dir, 'site');
cpSync(hosting.public, site, {recursive: true});
execFileSync(process.execPath, ['scripts/generate-auth-action-domain-config.mjs', 'staging'],
  {stdio: 'inherit', env: {...process.env, ADFOOT_STAGING_SITE: site}});
cpSync('config/assetlinks.staging.json', join(site, '.well-known', 'assetlinks.json'));
const config = join(dir, 'firebase.json');
writeFileSync(config, JSON.stringify({hosting: {
  ...hosting, public: 'site', target: undefined, site: 'adfoot-staging', predeploy: undefined,
}}));
execFileSync(process.execPath, [cli, 'deploy', '--only', 'hosting',
  '--config', config, '--project', 'adfoot-staging', '--non-interactive'], {stdio: 'inherit'});
