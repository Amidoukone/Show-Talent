import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import vm from 'node:vm';

const source = await readFile(new URL('../../site_pub/auth-action.js', import.meta.url), 'utf8');
const flush = () => new Promise(resolve => setImmediate(resolve));
function page(fetch, location = {}, domains) {
  const nodes = new Map();
  let timeout;
  let cleared = false;
  const node = id => {
    if (!nodes.has(id)) nodes.set(id, {textContent: '', hidden: true, className: '',
      handlers: {}, addEventListener(type, handler) { this.handlers[type] = handler; }, value: ''});
    return nodes.get(id);
  };
  const windowObject = {location: {pathname: '/account/verify',
    origin: 'https://adfoot.org', host: 'adfoot.org', hostname: 'adfoot.org',
    href: 'https://adfoot.org/account/verify?oobCode=test&apiKey=test', ...location}};
  if (domains) windowObject.__ADFOOT_AUTH_DOMAINS__ = domains;
  vm.runInNewContext(source, {window: windowObject,
    document: {getElementById: node}, URL, URLSearchParams, AbortController, fetch,
    setTimeout: (callback, milliseconds) => {assert.equal(milliseconds, 15000); timeout = callback; return 1;},
    clearTimeout: () => {cleared = true;},
  });
  return {node, expire: () => timeout(), cleared: () => cleared};
}

test('auth action exposes timeout instead of hanging on verification', async () => {
  const fixture = page((_url, options) => new Promise((_resolve, reject) => {
    options.signal.addEventListener('abort', () => reject(Object.assign(new Error('timeout'), {name: 'AbortError'})));
  }));
  fixture.expire();
  await flush();
  assert.match(fixture.node('action-status').textContent, /trop de temps/);
  assert.equal(fixture.node('success-panel').hidden, true);
  assert.equal(fixture.cleared(), true);
});

test('auth action only shows success after Firebase confirmation and clears timeout', async () => {
  const fixture = page(async () => ({ok: true, json: async () => ({})}));
  await flush();
  assert.match(fixture.node('action-status').textContent, /succès/);
  assert.equal(fixture.node('success-panel').hidden, false);
  assert.equal(fixture.cleared(), true);
});

test('password creation ignores repeated submissions while Firebase is pending', async () => {
  let submissions = 0;
  let finish;
  const fixture = page(async(_url,options)=>{
    if (!JSON.parse(options.body).newPassword) return {ok:true,json:async()=>({email:'player@example.invalid'})};
    submissions++;
    return new Promise(resolve=>{finish=()=>resolve({ok:true,json:async()=>({email:'player@example.invalid'})});});
  },{pathname:'/account/reset',href:'https://adfoot.org/account/reset?oobCode=test&apiKey=test'});
  await flush();
  fixture.node('new-password').value = 'valid-secret';
  fixture.node('confirm-password').value = 'valid-secret';
  const submit = fixture.node('reset-form').handlers.submit;
  submit({preventDefault(){}});
  submit({preventDefault(){}});
  assert.equal(submissions,1);
  finish();
  await flush();
  assert.equal(fixture.node('success-panel').hidden,false);
});

test('a link whose apiKey belongs to a different project than this domain is refused before any request', async () => {
  let called = false;
  const fixture = page(
    async () => { called = true; return {ok: true, json: async () => ({})}; },
    {href: 'https://adfoot.org/account/verify?oobCode=test&apiKey=attacker-project-key'},
    {'adfoot.org': {apiKey: 'real-production-key', projectId: 'adfoot-production'}},
  );
  await flush();
  assert.equal(called, false);
  assert.match(fixture.node('action-status').textContent, /invalide ou expiré/);
  assert.equal(fixture.node('success-panel').hidden, true);
});

test('a link whose apiKey matches this domain still proceeds normally', async () => {
  const fixture = page(
    async () => ({ok: true, json: async () => ({})}),
    {href: 'https://adfoot.org/account/verify?oobCode=test&apiKey=real-production-key'},
    {'adfoot.org': {apiKey: 'real-production-key', projectId: 'adfoot-production'}},
  );
  await flush();
  assert.match(fixture.node('action-status').textContent, /succès/);
  assert.equal(fixture.node('success-panel').hidden, false);
});

test('an unmapped hostname is not blocked -- there is nothing to compare against', async () => {
  const fixture = page(
    async () => ({ok: true, json: async () => ({})}),
    {hostname: 'adfoot-preview-channel.web.app',
      href: 'https://adfoot-preview-channel.web.app/account/verify?oobCode=test&apiKey=anything'},
    {'adfoot.org': {apiKey: 'real-production-key', projectId: 'adfoot-production'}},
  );
  await flush();
  assert.match(fixture.node('action-status').textContent, /succès/);
  assert.equal(fixture.node('success-panel').hidden, false);
});

test('a completed password action clears credentials and cannot be submitted again', async () => {
  let submissions = 0;
  const fixture = page(async(_url,options)=>{
    if (JSON.parse(options.body).newPassword) submissions++;
    return {ok:true,json:async()=>({email:'player@example.invalid'})};
  },{pathname:'/account/reset',href:'https://adfoot.org/account/reset?oobCode=test&apiKey=test'});
  await flush();
  fixture.node('new-password').value = 'valid-secret';
  fixture.node('confirm-password').value = 'valid-secret';
  const submit = fixture.node('reset-form').handlers.submit;
  submit({preventDefault(){}});
  await flush();
  assert.equal(fixture.node('new-password').value,'');
  assert.equal(fixture.node('confirm-password').value,'');
  submit({preventDefault(){}});
  await flush();
  assert.equal(submissions,1);
  assert.equal(fixture.node('success-panel').hidden,false);
});
