// Exercise real host frames in a temporary Chromium origin. Serve only
// the static worker and an empty page. No private ledger goes to HTTP.
const {chromium, until} = require('../../test/browser/chromium.cjs');
const {readFileSync} = require('node:fs');
const {createServer} = require('node:http');
const assert = require('node:assert/strict');
const [initial, change, snapshot, withdrawal] = JSON.parse(process.argv[2]);
const worker = readFileSync('packages/datom/src/browser/projection-worker.js');
const server = createServer((req, res) => {
  if (req.url === '/worker.js') {
    res.setHeader('Content-Type', 'text/javascript');
    res.end(worker);
  } else res.end('<!doctype html><title>Public counts</title>');
});

async function exercise({send, evaluate}) {
  await send('Page.enable');
  await send('Page.navigate', {url: 'http://127.0.0.1:' + server.address().port});
  await until(() => evaluate('document.title === "Public counts"'), 'page ready');
  const start = () => evaluate('window.replica = new Worker("/worker.js"); true');
  async function call(data, stream = 'counts-1') {
    const msg = JSON.stringify({stream, ...data});
    const r = await send('Runtime.evaluate', {awaitPromise: true, returnByValue: true, expression:
      `new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(Error('worker timeout')), 5000);
        replica.onmessage = e => { clearTimeout(timer); resolve(e.data); };
        replica.postMessage(${msg});
      })`});
    if (r.exceptionDetails) throw Error(r.exceptionDetails.exception?.description);
    return r.result.value;
  }
  const read = {op:'read'};
  await start();
  assert.deepEqual((await call(initial)).rows, [[2,0],[1,2]]);
  assert.equal((await call({op:'edit', id:1, value:'private', position:1})).error, 'read-only');
  assert.equal((await call({...change, edits:[[2,2],[1,-3]]})).error, 'invalid-row');
  assert.deepEqual((await call(change)).rows, [[2,2],[1,0]]);
  assert.deepEqual((await call(change)).rows, [[2,2],[1,0]]);
  await evaluate('replica.terminate()');
  await start();
  assert.deepEqual((await call(read)).rows, [[2,2],[1,0]]);
  assert.equal((await call(initial)).error, 'position-mismatch');
  assert.equal((await call(change, 'gap')).error, 'unavailable');
  assert.deepEqual((await call(snapshot, 'gap')).rows, [[2,2],[1,0]]);
  assert.equal((await call({...initial, until:1}, 'expired')).error, 'unavailable');
  assert.equal((await call(change, 'expired')).error, 'unavailable');
  // The original stream misses the snapshot at three. A clear must
  // still invalidate the cached result and block a delayed snapshot.
  assert.equal((await call(withdrawal)).error, 'unavailable');
  await evaluate('replica.terminate()');
  await start();
  assert.equal((await call(read)).error, 'unavailable');
  assert.equal((await call(snapshot)).error, 'position-mismatch');
  console.log('Chromium verified replay, gap recovery, expiry and withdrawal across restarts.');
}

server.listen(0, '127.0.0.1', () => {
  chromium(exercise).catch(e => { console.error(e); process.exitCode = 1; })
    .finally(() => server.close());
});
