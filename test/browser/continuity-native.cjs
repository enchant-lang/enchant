const assert = require('node:assert/strict');
const {spawn, execFileSync} = require('node:child_process');
const {once} = require('node:events');
const {createServer} = require('node:net');
const {chromium, until} = require('./chromium.cjs');

async function main() {
  const probe = createServer();
  probe.listen(0, '127.0.0.1');
  await once(probe, 'listening');
  const port = probe.address().port;
  await new Promise(resolve => probe.close(resolve));
  const url = 'http://127.0.0.1:' + port;
  const app = spawn('./bin/ec', ['run', 'examples/continuity/run.ec', '--', '--target', 'web', '--port', String(port)],
    {stdio: ['ignore', 'ignore', 'inherit']});
  const stopped = once(app, 'exit');
  try {
    await until(async () => {
      if (app.exitCode !== null) throw new Error('Continuity exited ' + app.exitCode);
      try { return (await fetch(url)).ok; } catch { return false; }
    }, 'native desk');
    await chromium(async ({send, evaluate, errs}) => {
      await send('Page.enable');
      await send('Runtime.enable');
      await send('Page.navigate', {url});
      const waitText = text => until(() => evaluate('document.body.innerText.includes(' + JSON.stringify(text) + ')'), text);
      const click = id => evaluate('document.getElementById(' + JSON.stringify(id) + ').click()');
      await waitText('Charged 1501 cents');
      await until(() => evaluate('window.Live?.ws?.readyState === 1'), 'workspace connection');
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
      await waitText('Draft changed');
      await click('ec-try');
      await waitText('Candidate ran against the recorded input');
      await waitText('1500');
      await click('ec-correct');
      await waitText('Correction recorded');
      await click('ec-publish');
      await waitText('Revision published');
      await send('Emulation.setDeviceMetricsOverride', {width:390, height:844, deviceScaleFactor:1, mobile:true});
      await send('Emulation.setEmulatedMedia', {features:[{name:'prefers-reduced-motion',value:'reduce'}]});
      assert.ok(await evaluate('document.documentElement.scrollWidth <= 390'), 'phone viewport overflows');
      execFileSync('./bin/ec', ['eval', `(do
        (require '[ec.sync :as sync] '[ec.live-service :as s] '[ec.image :as i])
        (def peer (:image (sync/fetch-history (i/new-image) "${url}/history")))
        (assert (= {:charge 1501} (:reply (s/replay peer :desk "disputed"))))
        (def head (i/latest-tx peer))
        (assert (not= (get-in (i/world-at peer head 12) [:pricing :rule])
                      (get-in (i/world-at peer head 20) [:pricing :rule])))
        (assert (= head (:tx-id (sync/fetch-history peer "${url}/history")))))`]);
      await click('ec-order');
      await waitText('returned');
      await send('Page.reload');
      await waitText('Charged 1501 cents');
      await until(() => evaluate('window.Live?.ws?.readyState === 1'), 'workspace connection');
      assert.deepEqual(errs, []);
    });
  } finally {
    app.kill();
    await stopped;
  }
}

main().catch(error => { console.error(error); process.exitCode = 1; });
