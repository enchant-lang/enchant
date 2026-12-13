const assert = require('node:assert/strict');
const {spawn, execFileSync} = require('node:child_process');
const {once} = require('node:events');
const {createServer} = require('node:net');
const http = require('node:http');
const {chromium, until} = require('./chromium.cjs');

async function main() {
  const probe = createServer();
  probe.listen(0, '127.0.0.1');
  await once(probe, 'listening');
  const port = probe.address().port;
  await new Promise(resolve => probe.close(resolve));
  const url = 'http://127.0.0.1:' + port;
  const app = spawn('./bin/ec', ['task', 'continuity', '--', '--port', String(port)],
    {detached: true, stdio: ['ignore', 'ignore', 'inherit']});
  const stopped = once(app, 'exit');
  try {
    await until(async () => {
      if (app.exitCode !== null) throw new Error('Continuity exited ' + app.exitCode);
      return new Promise(resolve => {
        http.get(url, {agent:false}, res => {
          res.on('end', () => resolve(res.statusCode === 200));
          res.on('error', () => resolve(false));
          res.resume();
        }).on('error', () => resolve(false));
      });
    }, 'native desk');
    await chromium(async ({send, evaluate, errs}) => {
      await send('Page.enable');
      await send('Runtime.enable');
      await send('Emulation.setDeviceMetricsOverride', {width:1280, height:850, deviceScaleFactor:1, mobile:false});
      await send('Page.navigate', {url});
      const waitText = text => until(() => evaluate('document.body.innerText.includes(' + JSON.stringify(text) + ')'), text);
      const click = async id => {
        const ref = 'document.getElementById(' + JSON.stringify(id) + ')';
        assert.ok(await evaluate(ref + '?.checkVisibility()'), 'hidden or missing control ' + id);
        await evaluate(ref + '.click()');
      };
      await waitText('Fork a live checkout.');
      await until(() => evaluate('window.Live?.ws?.readyState === 1'), 'workspace connection');
      await click('ec-run-branch');
      await waitText('A passing test missed a bug.');
      await send('Emulation.setDeviceMetricsOverride', {width:320, height:720, deviceScaleFactor:1, mobile:true});
      assert.ok(await evaluate('document.documentElement.scrollWidth <= 320'), 'replay studio overflows a narrow phone');
      await send('Emulation.setDeviceMetricsOverride', {width:1280, height:850, deviceScaleFactor:1, mobile:false});
      await click('ec-capture-test');
      await waitText('Release blocked.');
      await waitText('The $30.00 receipt test caught the bug');
      await click('ec-repair-rule');
      await waitText('Correction activated.');
      await click('ec-step-4');
      await waitText('$54.01');
      assert.equal(await evaluate('document.querySelector("tr[data-changed=true]").innerText.includes("Day 12")'), true);
      await click('ec-surcharge');
      await until(() => evaluate('!document.getElementById("ec-outcome")'), 'discard previous run');
      await click('ec-run-branch');
      await waitText('Release blocked.');
      await waitText('$18.00');
      assert.equal(await evaluate('document.querySelectorAll("tr[data-changed=true]").length'), 0);
      await click('ec-review');
      await waitText('A one-cent overcharge');
      await click('ec-preview');
      await waitText('Compare the charges');
      assert.deepEqual(await evaluate('Array.from(document.querySelectorAll("[data-part=review-number]"), n => n.textContent)'), ['$15.01', '$15.00']);
      await click('ec-discard');
      await waitText('A one-cent overcharge');
      await click('ec-fork');
      const editor = 'document.querySelector("#pricing-source [contenteditable]")';
      await until(() => evaluate('!!' + editor), 'in-place source');
      await evaluate('window.draft = ' + editor + '; draft.focus(); document.execCommand("selectAll");' +
        'document.execCommand("insertText",false,"(defn price [cents] cents)")');
      await evaluate('window.originalSocket = window.Live.ws; originalSocket.close()');
      await until(() => evaluate('window.Live.ws !== originalSocket && window.Live.ws.readyState === 1'), 'view reconnect');
      assert.ok(await evaluate('draft === document.activeElement && draft.textContent.includes("cents] cents")'),
        'reconnect discarded the focused private draft');
      await send('Input.dispatchKeyEvent', {type:'keyDown', key:'Enter', code:'Enter', windowsVirtualKeyCode:13, modifiers:2});
      await send('Input.dispatchKeyEvent', {type:'keyUp', key:'Enter', code:'Enter', windowsVirtualKeyCode:13, modifiers:2});
      await waitText('Draft saved');
      await click('ec-try');
      await waitText('Compare the charges');
      await click('ec-correct');
      await waitText('Correction recorded');
      await click('ec-publish');
      await waitText('Revision published');
      await send('Emulation.setDeviceMetricsOverride', {width:390, height:844, deviceScaleFactor:1, mobile:true});
      await send('Emulation.setEmulatedMedia', {features:[{name:'prefers-reduced-motion',value:'reduce'}]});
      assert.ok(await evaluate('document.documentElement.scrollWidth <= 390'), 'phone viewport overflows');
      execFileSync('./bin/ec', ['eval', `(do
        (require '[ec.system.cluster.sync :as sync] '[ec.system.service :as s] '[ec.data.history :as i])
        (def peer (:image (sync/fetch-history (i/new-image) "${url}/history")))
        (assert (= {:charge 1501} (:reply (s/replay peer :desk "disputed"))))
        (def head (i/latest-tx peer))
        (assert (not= (get-in (i/world-at peer head 12) [:pricing :rule])
                      (get-in (i/world-at peer head 20) [:pricing :rule])))
        (assert (= head (:tx-id (sync/fetch-history peer "${url}/history")))))`]);
      await click('ec-rule-history');
      await waitText('Charge the order amount.');
      await click('ec-day-20');
      await waitText('Add one cent to the order amount.');
      await click('ec-day-12');
      await waitText('Charge the order amount.');
      await evaluate('document.querySelector("input[type=range]").value = 0; document.querySelector("input[type=range]").dispatchEvent(new Event("input", {bubbles:true}))');
      await waitText('No pricing rule had been recorded');
      await click('ec-tools');
      await waitText('Place a test order');
      await click('ec-order');
      await waitText('Test order charged $15.00');
      await click('ec-review');
      await waitText('Compare the charges');
      await click('ec-discard');
      await waitText('A one-cent overcharge');
      // Observe the first server frame on a returning document. The SSR alone
      // already contains the studio and would let a reverting page pass.
      await send('Page.addScriptToEvaluateOnNewDocument', {source: `
        window.WebSocket = class extends WebSocket {
          set onmessage(receive) {
            super.onmessage = event => {
              receive.call(this, event);
              window.firstLivePage ??= document.querySelector('[data-part=experiment-page]') ? 'studio' : 'desk';
            };
          }
        };`});
      await send('Page.reload');
      await until(() => evaluate('window.firstLivePage'), 'first private frame after reload');
      assert.equal(await evaluate('window.firstLivePage'), 'studio', 'live sync reopened the old desk');
      await click('ec-review');
      await waitText('A one-cent overcharge');
      await until(() => evaluate('window.Live?.ws?.readyState === 1'), 'workspace connection');
      assert.equal(await evaluate('document.getElementById("ec-receipt-first").checkVisibility()'), false);
      await click('ec-journal');
      await until(() => evaluate('document.getElementById("ec-receipt-first").checkVisibility()'), 'receipt picker');
      await click('ec-receipt-first');
      await waitText('The charge matches');
      await waitText('$9.00');
      await chromium(async second => {
        await second.send('Page.enable');
        await second.send('Page.navigate', {url});
        await until(() => second.evaluate('window.Live?.ws?.readyState === 1'), 'second view');
        await until(() => second.evaluate('!!document.getElementById("ec-run-branch")'), 'independent studio');
        await second.evaluate('document.getElementById("ec-review").click()');
        await until(() => second.evaluate('document.body.innerText.includes("A one-cent overcharge")'), 'independent read head');
        await second.evaluate('document.getElementById("ec-tools").click()');
        await until(() => second.evaluate('!!document.getElementById("ec-order")'), 'service tools');
        await second.evaluate('document.getElementById("ec-order").click()');
        await until(() => second.evaluate('document.body.innerText.includes("Test order charged $15.00")'), 'second view order');
        assert.ok(await evaluate('document.body.innerText.includes("The charge matches")'));
        assert.deepEqual(second.errs, []);
      });
      assert.deepEqual(errs, []);
    });
  } finally {
    // Stop the task runner and the native web service it started.
    if (app.exitCode === null && app.signalCode === null) process.kill(-app.pid, 'SIGTERM');
    await stopped;
  }
}

main().catch(error => { console.error(error); process.exitCode = 1; });
