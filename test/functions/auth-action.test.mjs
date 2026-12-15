import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import vm from 'node:vm';

const source = await readFile(new URL('../../site_pub/auth-action.js', import.meta.url), 'utf8');
const flush = () => new Promise(resolve => setImmediate(resolve));
function page(fetch, location = {}, domains = {'adfoot.org': {apiKey: 'test'}}) {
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
  let cleanPath;
  windowObject.history = {replaceState(_state, _title, path) { cleanPath = path; }};
  if (domains) windowObject.__ADFOOT_AUTH_DOMAINS__ = domains;
  vm.runInNewContext(source, {window: windowObject,
    document: {getElementById: node}, URL, URLSearchParams, AbortController, fetch,
    setTimeout: (callback, milliseconds) => {assert.equal(milliseconds, 15000); timeout = callback; return 1;},
    clearTimeout: () => {cleared = true;},
  });
  return {node, expire: () => timeout(), cleared: () => cleared, cleanPath};
}

test('reset fields cannot submit natively and action pages suppress referrers', async () => {
  for (const path of ['reset', 'verify']) {
    const html = await readFile(new URL('../../site_pub/' + path + '/index.html', import.meta.url), 'utf8');
    assert.match(html, /name="referrer" content="no-referrer"/);
    if (path === 'reset') {
      const form = html.match(/<form[^>]*id="reset-form"[\s\S]*?<\/form>/)[0];
      assert.match(form, /method="post"/);
      assert.doesNotMatch(form, /\sname=/);
      assert.equal(form.match(/disabled/g).length, 3);
    }
  }
});

test('reset strips nested codes and blocks submission before verification and after rejection', async () => {
  const calls = [];
  let finish;
  const fixture = page((_url, options) => {
    calls.push(JSON.parse(options.body));
    return new Promise(resolve => { finish = resolve; });
  }, {pathname: '/reset', href: 'https://adfoot.org/reset#link=' +
    encodeURIComponent('https://adfoot.org/reset?apiKey=test&oobCode=temporary')});
  assert.equal(fixture.cleanPath, '/reset');
  fixture.node('new-password').value = fixture.node('confirm-password').value = 'secret-test';
  const submit = () => fixture.node('reset-form').handlers.submit({preventDefault() {}});
  submit();
  finish({ok: false, json: async () => ({error: {message: 'INVALID_OOB_CODE'}})});
  await flush();
  submit();
  assert.deepEqual(calls, [{oobCode: 'temporary'}]);
  assert.equal(fixture.node('reset-form').hidden, true);
});

test('auth action exposes timeout instead of hanging on verification', async () => {
  const fixture = page((_url, options) => new Promise((_resolve, reject) => {
    options.signal.addEventListener('abort', () => reject(Object.assign(new Error('timeout'), {name: 'AbortError'})));
  }));
  fixture.expire();
  await flush();
  assert.match(fixture.node('action-status').textContent, /trop de temps/);
  assert.match(fixture.node('action-description').textContent, /rouvrez le lien/);
  assert.equal(fixture.node('success-panel').hidden, true);
  assert.equal(fixture.cleared(), true);
});

test('a password can be corrected but expiry clears and locks the form', async () => {
  const errors = ['WEAK_PASSWORD', 'EXPIRED_OOB_CODE'];
  let writes = 0;
  const fixture = page(async (_url, options) => {
    if (!JSON.parse(options.body).newPassword) return {ok: true, json: async () => ({})};
    const message = errors[writes++];
    return {ok: false, json: async () => ({error: {message}})};
  }, {pathname: '/reset'});
  await flush();
  const form = fixture.node('reset-form');
  const submit = () => form.handlers.submit({preventDefault() {}});
  fixture.node('new-password').value = fixture.node('confirm-password').value = 'secret-test';
  submit();
  await flush();
  assert.equal(form.hidden, false);
  assert.equal(fixture.node('new-password').disabled, false);
  submit();
  await flush();
  assert.equal(form.hidden, true);
  assert.equal(fixture.node('new-password').value, '');
  assert.equal(fixture.node('confirm-password').value, '');
  assert.equal(fixture.node('submit-password').disabled, true);
  submit();
  assert.equal(writes, 2);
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

for (const domains of [null, {}]) {
  test('unknown domain or missing configuration blocks the action: ' + JSON.stringify(domains), async () => {
    let requested = false;
    const fixture = page(async () => { requested = true; }, {}, domains);
    await flush();
    assert.equal(requested, false);
    assert.equal(fixture.node('success-panel').hidden, true);
  });
}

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

test('a mobile verification link uses the matching project web key in the browser', async () => {
  let usedKey;
  const fixture = page(async url => {
    usedKey = new URL(url).searchParams.get('key');
    return {ok: true, json: async () => ({})};
  }, {pathname: '/account/verify', href: 'https://adfoot.org/account/verify?oobCode=test&apiKey=ios-key'},
  {'adfoot.org': {apiKey: 'web-key', mobileApiKeys: ['ios-key', 'android-key']}});
  await flush();
  assert.equal(usedKey, 'web-key');
  assert.equal(fixture.node('success-panel').hidden, false);
});
