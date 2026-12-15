const {chromium, until} = require('../../tests/browser/chromium.cjs');
const {readFileSync} = require('node:fs');
const assert = require('node:assert/strict');
const worker = readFileSync('packages/datom/src/browser/projection-worker.js', 'utf8');
const [initial, update, available, hidden] = JSON.parse(process.argv[3]);
chromium(async ({send, evaluate}) => {
  await send('Page.enable');
  await send('Page.navigate', {url: process.argv[2]});
  await until(() => evaluate('!!window.__EC_WASM__'), 'browser ready');
  async function start() {
    await evaluate(`window.replica = new Worker(URL.createObjectURL(new Blob([${JSON.stringify(worker)}], {type:'text/javascript'}))); true`);
  }
  async function call(op, args = {}) {
    const msg = JSON.stringify({stream:'demo-1', op, ...args});
    const r = await send('Runtime.evaluate', {awaitPromise:true, returnByValue:true, expression:
      `new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(Error('worker timeout')), 3000);
        replica.onmessage = e => { clearTimeout(timer); resolve(e.data); };
        replica.postMessage(${msg});
      })`});
    if (r.exceptionDetails) throw Error(r.exceptionDetails.exception?.description);
    return r.result.value;
  }
  const untilTime = Date.now() + 60000;
  const frame = (position, edits) => call('frame', {position, edits, until:untilTime});
  await start();
  assert.deepEqual((await frame(1, initial)).rows, [[10,'open']]);
  await send('Network.enable');
  await send('Network.emulateNetworkConditions', {offline:true, latency:0, downloadThroughput:0, uploadThroughput:0});
  await call('edit', {id:10, position:1, value:'paused'});
  await evaluate('replica.terminate()');
  await start();
  assert.deepEqual((await call('read')).rows, [[10,'paused']]);
  console.log('Offline edit survived a worker restart.');
  await send('Network.emulateNetworkConditions', {offline:false, latency:0, downloadThroughput:-1, uploadThroughput:-1});
  assert.equal((await frame(3, update)).error, 'position-mismatch');
  assert.equal((await frame(2, [[10,'x'],[10,'y']])).error, 'invalid-row');
  assert.deepEqual((await frame(2, update)).conflicts, [10]);
  assert.deepEqual((await frame(2, update)).rows, [[10,'closed']]);
  console.log('The server correction won. The conflict is visible.');
  const stream = 'appointments';
  const show = data => call(data.op, {stream, ...data});
  assert.deepEqual((await show(available)).rows, [[101, 'ready'], [102, 'ready']]);
  assert.equal((await call('edit', {stream, position:1, id:101, value:'fake'})).error, 'read-only');
  assert.equal((await call('counts', {stream, kind:'snapshot', position:2, until:untilTime, edits:[[1,1]]})).error, 'wrong-channel');
  assert.equal((await show({...available, position:2, edits:[[101,null],[101,'ready']]})).error, 'invalid-row');
  assert.equal((await show({...available, position:2, edits:[[101,'not-approved']]})).error, 'invalid-row');
  assert.equal(hidden.position, 3); // The browser missed the second frame.
  assert.equal((await show(hidden)).error, 'unavailable');
  await evaluate('replica.terminate()');
  await start();
  assert.equal((await call('read', {stream})).error, 'unavailable');
  assert.equal((await show(available)).error, 'position-mismatch');
  assert.equal((await show({...available, position:2})).error, 'position-mismatch');
  assert.equal((await show({...available, position:3})).error, 'unavailable');
  assert.equal((await call('read', {stream})).error, 'unavailable');
  console.log('A withdrawal crossed a gap and survived restart. Late availability was refused.');
  const restored = {...available, position:5, edits:[[101,'ready']]};
  assert.deepEqual((await show(restored)).rows, [[101,'ready']]);
  assert.deepEqual((await show(restored)).rows, [[101,'ready']]);
  assert.deepEqual((await show({...available, position:7, edits:[[102,'ready']]})).rows, [[102,'ready']]);
  assert.equal((await call('revoke', {stream})).error, 'unavailable');
  assert.equal((await show({...available, position:8})).error, 'unavailable');
  await call('revoke');
  assert.equal((await frame(1, initial)).error, 'unavailable');
  console.log('Revocation removed the projection and blocked replay.');
}).catch(e => { console.error(e); process.exitCode = 1; });
