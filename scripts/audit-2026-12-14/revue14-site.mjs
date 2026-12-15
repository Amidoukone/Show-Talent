import assert from 'node:assert/strict';
import {createServer} from 'node:http';
import {spawn} from 'node:child_process';
import {readFileSync,existsSync,mkdtempSync,rmSync} from 'node:fs';
import path from 'node:path';
const root = process.cwd();
const site = path.join(root,'site_pub');
const artifacts = path.join(root,'artifacts');
const profile = mkdtempSync(path.join(artifacts,'audit14-profile-'));
const delay = ms=>new Promise(resolve=>setTimeout(resolve,ms));
const mime = {'.html':'text/html','.css':'text/css','.js':'text/javascript','.jpg':'image/jpeg','.png':'image/png','.ico':'image/x-icon'};
const server = createServer((req,res)=>{
  try {
    const pathname = decodeURIComponent(new URL(req.url,'http://127.0.0.1').pathname);
    if (pathname === '/firebase-auth-domains.generated.js') {
      res.writeHead(200, {'Content-Type': 'text/javascript'});
      return res.end('window.__ADFOOT_AUTH_DOMAINS__={"127.0.0.1":{"apiKey":"local-test"}};');
    }
    const file = path.resolve(site,'.'+(pathname==='/'?'/index.html':pathname));
    if (!file.startsWith(site+path.sep)) {res.writeHead(403).end();return;}
    res.writeHead(200,{'Content-Type':mime[path.extname(file)]??'application/octet-stream'});
    if (!file.endsWith('index.html')) return res.end(readFileSync(file));
    const html = readFileSync(file,'utf8');
    if (pathname === '/reset/index.html' || pathname === '/verify/index.html') return res.end(html);
    // Observe the generated mailto without opening an external application.
    res.end(req.url === '/?scripts=on' ?
      html.replace(/window\.location\.href\s*=\s*'mailto:/, "window.__draft = 'mailto:") :
      html.replace(/<script\b[\s\S]*?<\/script>/gi,''));
  } catch {res.writeHead(404).end();}
});
await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
const browser = spawn('C:/Program Files/Google/Chrome/Application/chrome.exe',[
  '--headless=new','--disable-gpu','--no-first-run','--no-default-browser-check',
  '--disable-background-networking','--remote-debugging-port=0','--user-data-dir='+profile,'about:blank',
],{windowsHide:true,stdio:'ignore'});
let socket;
try {
  const portFile = path.join(profile,'DevToolsActivePort');
  for (let attempt=0;!existsSync(portFile)&&attempt<100;attempt++) await delay(100);
  const port = readFileSync(portFile,'utf8').split(/\r?\n/)[0];
  const pages = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
  socket = new WebSocket(pages.find(page=>page.type==='page').webSocketDebuggerUrl);
  await new Promise((resolve,reject)=>{socket.addEventListener('open',resolve,{once:true});socket.addEventListener('error',reject,{once:true});});
  const pending = new Map();
  const errors = [];
  let sequence = 0;
  socket.addEventListener('message',event=>{
    const message = JSON.parse(event.data);
    if (message.id) {const task=pending.get(message.id);pending.delete(message.id);message.error?task.reject(new Error(message.error.message)):task.resolve(message.result);}
    if (message.method==='Runtime.exceptionThrown') errors.push(message.params.exceptionDetails.text);
  });
  const send = (method,params={})=>new Promise((resolve,reject)=>{const id=++sequence;pending.set(id,{resolve,reject});socket.send(JSON.stringify({id,method,params}));});
  const evaluate = async expression=>{
    const result = await send('Runtime.evaluate',{expression,returnByValue:true,awaitPromise:true});
    if (result.exceptionDetails) throw new Error(result.exceptionDetails.text);
    return result.result.value;
  };
  await send('Runtime.enable');
  await send('Page.enable');
  await send('Network.enable');
  await send('Network.setBlockedURLs',{urls:['https://*']});
  await send('Page.addScriptToEvaluateOnNewDocument',{source:"try{localStorage.setItem('adfoot.lang','fr')}catch{}"});
  await send('Page.navigate',{url:`http://127.0.0.1:${server.address().port}/`});
  for (let i=0;i<60;i++) {if(await evaluate("document.readyState==='complete' && !!document.getElementById('lang-toggle')")) break;await delay(100);}
  assert.equal(await evaluate("document.querySelector('#access-form button').disabled"), true);
  assert.equal(await evaluate("new FormData(document.getElementById('access-form')).keys().next().done"),true);
  const method=await evaluate("document.getElementById('access-form').method");
  await evaluate("document.getElementById('f-name').value='Demo';document.getElementById('f-email').value='demo@example.invalid';document.getElementById('f-message').value='test';document.querySelector('#access-form button').click()");
  await delay(500);
  const keys=await evaluate("Array.from(new URLSearchParams(location.search).keys())");
  console.log({method, keys});
  assert.equal(keys.length,0,'Les donnees ne doivent pas apparaitre dans la navigation');
  await send('Page.navigate',{url:`http://127.0.0.1:${server.address().port}/?scripts=on`});
  for (let i=0;i<60;i++) {
    if (await evaluate("location.search==='?scripts=on' && document.readyState==='complete' && document.querySelector('#access-form button')?.disabled===false")) break;
    await delay(100);
  }
  for (const lang of ['fr','en']) {
    if (lang === 'en') await evaluate("document.getElementById('lang-toggle').click()");
    assert.equal(await evaluate('document.documentElement.lang'),lang);
    await evaluate("window.__draft=null;document.getElementById('f-name').value='Demo';document.getElementById('f-email').value='demo@example.invalid';document.getElementById('f-message').value='Test & A+B';document.querySelector('#access-form button').click()");
    const draft = new URL(await evaluate('window.__draft'));
    assert.equal(draft.protocol,'mailto:');
    assert.equal(draft.pathname,'support@adfoot.org');
    assert.match(draft.searchParams.get('body'),/Test & A\+B/);
    assert.match(draft.searchParams.get('subject'),lang==='fr'?/Demande/:/Access request/);
  }
  console.log('Formulaire sans scripts et brouillons FR/EN conformes');
  // HTTPS stays blocked. Only the synthetic local response can complete a request.
  await send('Page.addScriptToEvaluateOnNewDocument', {source: `
    window.calls = [];
    window.fetch = async (url, options) => {
      const body = JSON.parse(options.body);
      window.calls.push(body.newPassword ? 'write' : 'check');
      if (body.oobCode !== 'test-code' || options.method !== 'POST') throw new Error('bad request');
      if (body.newPassword) return {ok:false, json:async()=>({error:{message:'EXPIRED_OOB_CODE'}})};
      return {ok:true, json:async()=>({email:'player@example.invalid'})};
    };
  `});
  for (const flow of ['reset','verify']) {
    const route = '/' + flow + '/index.html';
    await send('Page.navigate', {url: `http://127.0.0.1:${server.address().port}${route}?oobCode=test-code&apiKey=local-test`});
    for (let i=0; i<60; i++) {
      if (await evaluate(`location.pathname === '${route}' && document.readyState === 'complete'`)) break;
      await delay(100);
    }
    assert.equal(await evaluate('location.pathname + location.search + location.hash'), route);
    assert.deepEqual(await evaluate('window.calls'), ['check']);
    if (flow === 'verify') {
      assert.equal(await evaluate("document.querySelector('#success-panel').hidden"), false);
      continue;
    }
    assert.equal(await evaluate("document.querySelector('#reset-form').hidden"), false);
    assert.deepEqual(await evaluate("Array.from(new FormData(document.querySelector('#reset-form')).keys())"), []);
    await evaluate("document.querySelectorAll('input').forEach(input => input.value = 'test-only');document.querySelector('#submit-password').click()");
    assert.deepEqual(await evaluate('window.calls'), ['check', 'write']);
    assert.equal(await evaluate("document.querySelector('#reset-form').hidden"), true);
    assert.equal(await evaluate("Array.from(document.querySelectorAll('input')).every(input => !input.value && input.disabled)"), true);
    assert.match(await evaluate("document.querySelector('#action-status').textContent"), /expiré/);
  }
  assert.deepEqual(errors,[]);
  console.log('Liens de vérification et de création de mot de passe contrôlés en local');
} finally {
  socket?.close();
  browser.kill();
  await new Promise(resolve=>server.close(resolve));
  await delay(500);
  const resolved = path.resolve(profile);
  if (!resolved.startsWith(artifacts+path.sep+'audit14-profile-')) throw new Error('Unexpected temporary browser path');
  rmSync(resolved,{recursive:true,force:true,maxRetries:5,retryDelay:200});
}
