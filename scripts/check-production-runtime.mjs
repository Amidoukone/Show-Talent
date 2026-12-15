// Read-only inspection of errors emitted after the production deployment.
import {readFile} from 'node:fs/promises';
import {cert} from 'firebase-admin/app';
import {createRequire} from 'node:module';
import {errorMetadata, requestMetrics, requestSummary, scanPages} from './runtime-summary.mjs';

const since = process.argv[2];
if (!since || !Number.isFinite(Date.parse(since))) throw new Error('Expected deployment timestamp in ISO format');
const environment = process.argv[4] ?? 'production';
if (!['staging', 'production'].includes(environment) || process.argv.length > 5) {
  throw new Error('Expected staging or production');
}
const projectId = 'adfoot-' + environment;
const pageSize = 1000;
const until = new Date().toISOString();
if (Date.parse(since) >= Date.parse(until)) throw new Error('Expected a past timestamp');
const interval = `timestamp >= "${new Date(since).toISOString()}" AND timestamp < "${until}"`;
let listPage;
if (process.argv[3] === '--firebase-cli-auth') {
  // Reuse the authenticated Firebase CLI account without exposing its tokens.
  const require = createRequire(import.meta.url);
  const {getGlobalDefaultAccount} = require('firebase-tools/lib/auth');
  const {requireAuth} = require('firebase-tools/lib/requireAuth');
  const {listEntries} = require('firebase-tools/lib/gcp/cloudlogging');
  const account = getGlobalDefaultAccount();
  if (!account) throw new Error('No signed-in Firebase CLI account');
  await requireAuth({project: projectId, ...account});
  listPage = (filter, pageToken) => listEntries(projectId, filter, pageSize, 'desc', pageToken);
} else {
  if (process.argv[3]) throw new Error('Unknown authentication option');
  const credentialPath = process.env.GOOGLE_APPLICATION_CREDENTIALS;
  if (!credentialPath) throw new Error('Set GOOGLE_APPLICATION_CREDENTIALS or use --firebase-cli-auth');
  const account = JSON.parse(await readFile(credentialPath, 'utf8'));
  if (account.type !== 'service_account' || account.project_id !== projectId) throw new Error('Matching credentials required');
  const token = (await cert(account).getAccessToken()).access_token;
  listPage = async (filter, pageToken) => {
    const response = await fetch('https://logging.googleapis.com/v2/entries:list', {
      method: 'POST', headers: {Authorization: `Bearer ${token}`, 'Content-Type': 'application/json'},
      body: JSON.stringify({resourceNames: [`projects/${projectId}`], filter,
        orderBy: 'timestamp desc', pageSize, ...(pageToken ? {pageToken} : {})}),
      signal: AbortSignal.timeout(30000),
    });
    if (!response.ok) throw Object.assign(new Error('Cloud Logging failed'), {status: response.status});
    return response.json();
  };
}
const errors = [];
const requests = [];
const errorsComplete = await scanPages(listPage,
  `${interval} AND severity >= ERROR AND (resource.type="cloud_run_revision" OR resource.type="cloud_function")`,
  entry => errors.push(errorMetadata(entry)));
const trafficComplete = await scanPages(listPage,
  `${interval} AND resource.type="cloud_run_revision" AND log_id("run.googleapis.com/requests")`,
  entry => requests.push(requestMetrics(entry.httpRequest)));
const traffic = requestSummary(requests);
const complete = errorsComplete && trafficComplete;
console.log(JSON.stringify({projectId, since, until, checkedAt: new Date().toISOString(),
  complete, errorsComplete, trafficComplete, errorCount: errors.length, errors, traffic}, null, 2));
if (!complete || errors.length || traffic.serverErrors) process.exitCode = 1;
