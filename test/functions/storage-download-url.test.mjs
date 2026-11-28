import test, {mock} from 'node:test';
import assert from 'node:assert/strict';
import {createRequire} from 'node:module';

const require = createRequire(import.meta.url);
const {storage} = require('../../functions/lib/firebase.js');
const {ensureDownloadToken} = require('../../functions/lib/storage_download_url.js');

async function withStorage(initial, run, failure) {
  let state = {generation:'10',metageneration:'1',metadata:{keep:'value'},...initial};
  let writes = 0;
  const stub = mock.method(storage,'bucket',()=>({file:(_path,options)=>({
    getMetadata:async()=>{
      if (failure==='read') throw Object.assign(new Error('Storage unavailable'),{code:503});
      return [structuredClone(state)];
    },
    setMetadata:async value=>{
      writes++;
      const guard = options?.preconditionOpts;
      if (failure==='conflict' || (guard &&
        (String(guard.ifGenerationMatch)!==state.generation ||
          String(guard.ifMetagenerationMatch)!==state.metageneration))) {
        throw Object.assign(new Error('Precondition failed'),{code:412});
      }
      state = {...state,metageneration:String(Number(state.metageneration)+1),metadata:{...state.metadata,...value.metadata}};
      return [state];
    },
  })}));
  try { await run(()=>state,()=>writes); } finally { stub.mock.restore(); }
}

test('simultaneous download-token requests return the same valid token',async()=>{
  await withStorage({},async(state,writes)=>{
    const tokens = await Promise.all([ensureDownloadToken('demo','file'),ensureDownloadToken('demo','file')]);
    assert.equal(tokens[0],tokens[1]);
    assert.equal(tokens[0],state().metadata.firebaseStorageDownloadTokens);
    assert.equal(state().metadata.keep,'value');
    assert.ok(writes()>=1);
  });
});

test('a metadata-read outage never rewrites metadata or rotates a token',async()=>{
  await withStorage({},async(_state,writes)=>{
    await assert.rejects(ensureDownloadToken('demo','file'),error=>error.code===503);
    assert.equal(writes(),0);
  },'read');
});

test('legacy comma-separated download tokens use a valid individual token',async()=>{
  await withStorage({metadata:{firebaseStorageDownloadTokens:' first , second '}},async(_state,writes)=>{
    assert.equal(await ensureDownloadToken('demo','file'),'first');
    assert.equal(writes(),0);
  });
});

test('an existing single token is preserved without any write',async()=>{
  await withStorage({metadata:{firebaseStorageDownloadTokens:'existing'}},async(_state,writes)=>{
    assert.equal(await ensureDownloadToken('demo','file'),'existing');
    assert.equal(writes(),0);
  });
});

test('metadata contention has a bounded retry budget',async()=>{
  await withStorage({},async(_state,writes)=>{
    await assert.rejects(ensureDownloadToken('demo','file'));
    assert.equal(writes(),5);
  },'conflict');
});
