// Exercise real host frames in a temporary Chromium origin. Serve only
// the static worker, display helper and test page. No ledger goes to HTTP.
const {chromium, until} = require('../../tests/browser/chromium.cjs');
const {readFileSync} = require('node:fs');
const {createServer} = require('node:http');
const assert = require('node:assert/strict');
const live = process.argv[2] === '--live';
const worker = readFileSync('packages/datom/src/browser/projection-worker.js');
const view = readFileSync('packages/datom/src/browser/projection-view.mjs');
const server = createServer((req, res) => {
  if (req.url === '/worker.js' || req.url === '/view.mjs') {
    res.setHeader('Content-Type', 'text/javascript');
    res.end(req.url === '/worker.js' ? worker : view);
  } else res.end(`<!doctype html><title>Public counts</title>
    <output id="normal"></output><output id="brief"></output><output id="delayed"></output>
    <script type="module">
      import {projectionView} from '/view.mjs';
      window.views = [projectionView(document.getElementById('normal')),
                      projectionView(document.getElementById('brief')),
                      projectionView(document.getElementById('delayed'))];
      window.transitions = [[], []];
      for (const [i, id] of ['normal', 'brief'].entries()) {
        const node = document.getElementById(id);
        new MutationObserver(() => transitions[i].push({
          at:performance.now(), visible:!!node.textContent
        })).observe(node, {childList:true});
      }
    </script>`);
});

async function exercise({send, evaluate}) {
  await send('Page.enable');
  await send('Page.navigate', {url: 'http://127.0.0.1:' + server.address().port});
  await until(() => evaluate('window.views?.length === 3'), 'page ready');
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
  if (live) {
    const expiry = process.env.DATOM_GATEWAY_EXPIRY === '1';
    const display = (index, position, result) =>
      evaluate(`views[${index}].apply(${position}, ${JSON.stringify(result)}); true`);
    const shown = () => evaluate('Array.from(document.querySelectorAll("#normal,#brief"), n => n.textContent)');
    const socket = require('node:net').connect(process.argv[3]);
    socket.setTimeout(30000, () => socket.destroy(Error('reader timeout')));
    const input = require('node:readline').createInterface({input:socket});
    const expected = [[[2,1],[1,1]], [[2,1],[1,2]], [[2,0],[1,3]]];
    const revoked = ['revoke', 'recover-grant'].includes(process.env.DATOM_GATEWAY_FAIL);
    const unconfirmed = process.env.DATOM_GATEWAY_FAIL === '1' &&
                        process.env.DATOM_GATEWAY_UNCONFIRMED === '1';
    let position = 0, snapshots = 0, cleared = false, first, previous, short;
    try {
      for await (const line of input) {
        const [frame, done] = JSON.parse(line);
        assert.equal(frame.position, ++position);
        if (expiry && position === 2) {
          // Inspect the DOM before sending any further message to either worker stream.
          assert.deepEqual(await shown(), [JSON.stringify(expected[0]), '']);
          assert.equal((await call(read, 'brief')).error, 'unavailable');
          await display(1, 1, short);
          assert.equal((await shown())[1], '');
          console.log('Short view expired during handoff while the original remained readable.');
        }
        if (frame.kind === 'snapshot' && snapshots) {
          const prior = await call(read);
          if (cleared && snapshots === 1) {
            assert.equal(prior.error, 'unavailable');
          } else {
            assert.equal(prior.until, previous.until);
            assert.equal(prior.position, previous.position);
            assert.deepEqual(prior.rows, expected[snapshots - 1]);
          }
        }
        const limited = position === 1 ? {...frame, until:Math.min(frame.until, Date.now() + 1000)} : frame;
        // Reserve all positions before any worker request. Hold a real
        // reply for the third display until the withdrawal arrives.
        await evaluate(`window.finish = [
          views[0].begin(${JSON.stringify(frame)}),
          ${expiry ? 'views[1].begin(' + JSON.stringify(limited) + ')' : 'null'},
          views[2].begin(${JSON.stringify(frame)})
        ]; true`);
        if (frame.kind === 'clear') {
          assert.deepEqual(await shown(), ['', '']);
          if (done) assert.equal(await evaluate('typeof window.late'), 'function');
          assert.equal(await evaluate('window.late?.(); document.getElementById("delayed").textContent'), '');
          if (done) console.log('Withdrawal cleared before storage and fenced a delayed reply.');
        }
        const result = await call(frame);
        await evaluate(`finish[0](${JSON.stringify(result)}); true`);
        if (position === 1 && !revoked) {
          await evaluate(`finish[2](${JSON.stringify(result)}); true`);
        } else if (frame.kind === 'snapshot') {
          await evaluate(`window.late = finish[2].bind(null, ${JSON.stringify(result)}); true`);
        }
        if (expiry) {
          const reply = await call(limited, 'brief');
          if (position === 1) short = reply;
          await evaluate(`finish[1](${JSON.stringify(reply)}); true`);
        }
        const text = frame.kind === 'snapshot' ? JSON.stringify(frame.edits) : '';
        assert.deepEqual(await shown(), [text, expiry ? text : '']);
        if (frame.kind === 'snapshot') {
          if (!first) first = frame;
          previous = frame;
          assert.equal(result.position, position);
          assert.deepEqual(result.rows, expected[snapshots++]);
          if (snapshots === 2) {
            // Delayed East output must leave the new West answer intact.
            assert.equal((await call(first)).error, 'position-mismatch');
            assert.deepEqual((await call(read)).rows, result.rows);
          }
        } else {
          assert.equal(frame.kind, 'clear');
          if (revoked) {
            assert.equal(snapshots, 1);
            assert.equal((await call(first)).error, 'position-mismatch');
            assert.equal((await call(read)).error, 'unavailable');
          } else if (!done) assert.ok(unconfirmed && snapshots === 1 && !cleared);
          assert.equal(result.error, 'unavailable');
          if (snapshots === 1) cleared = true;
        }
        if (done) {
          assert.equal(frame.kind, 'clear');
          assert.equal(snapshots, revoked ? 1 : 3);
          assert.equal(cleared, revoked || unconfirmed);
          const [normal, brief] = await evaluate('transitions');
          if (expiry && !revoked && !unconfirmed) {
            assert.deepEqual(normal.map(x => x.visible), [true, true, true, false]);
            assert.deepEqual(brief.map(x => x.visible), [true, false, true, true, false]);
            console.log('Chromium DOM milliseconds', JSON.stringify({
              replacement: Math.round(normal[1].at - normal[0].at),
              briefVisible: Math.round(brief[1].at - brief[0].at),
              briefBlank: Math.round(brief[2].at - brief[1].at)
            }));
          }
          await evaluate('replica.terminate()');
          await start();
          assert.equal((await call(read)).error, 'unavailable');
          assert.equal((await call(first)).error, 'position-mismatch');
          console.log('Chromium followed the handoff and retained withdrawal after worker restart.');
          socket.end(position + '\n');
          return;
        }
        socket.write(position + '\n');
      }
      throw Error('reader ended before withdrawal');
    } finally {
      input.close();
      socket.destroySoon();
    }
  }
  const [initial, change, snapshot, withdrawal] = JSON.parse(process.argv[2]);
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
