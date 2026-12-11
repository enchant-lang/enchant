const { spawn } = require('node:child_process');
const { once } = require('node:events');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');

async function until(read, description) {
  const deadline = Date.now() + 20000;
  while (Date.now() < deadline) {
    const value = await read();
    if (value) return value;
    await delay(50);
  }
  throw new Error('Timed out waiting for ' + description);
}

async function exercise(ws, scenario, url) {
  const pending = new Map();
  const errs = [];
  let nextId = 0;
  ws.onmessage = event => {
    const msg = JSON.parse(event.data);
    if (msg.method === 'Runtime.exceptionThrown') errs.push(msg.params.exceptionDetails.text);
    if (pending.has(msg.id)) {
      const { resolve, reject } = pending.get(msg.id);
      pending.delete(msg.id);
      if (msg.error) reject(new Error(msg.error.message));
      else resolve(msg.result);
    }
  };
  const send = (method, params = {}) => new Promise((resolve, reject) => {
    const id = ++nextId;
    pending.set(id, { resolve, reject });
    ws.send(JSON.stringify({ id, method, params }));
  });
  const evaluate = async expression =>
    (await send('Runtime.evaluate', { expression, returnByValue: true })).result.value;
  const element = id => 'document.getElementById(' + JSON.stringify(id) + ')';
  const click = id => evaluate(element(id) + '.click()');
  const text = id => evaluate(element(id) + '?.textContent');
  const waitText = (id, expected) => until(async () => (await text(id)) === expected && expected, id);
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Page.navigate', {url});
  await until(() => evaluate('!!window.__EC_WASM__ && document.documentElement.dataset.live === "1"'), 'WASM mount');
  const portableValues = '(let [b (ec.buf/new 4)] (ec.buf/push! b "ok") ' +
    '(and (= "ok" (ec.buf/freeze b)) (= 1970 (:year (second (ec.time/from-unix 0)))) ' +
    '(= -1.0 (ec.math/ieee-remainder 7.0 2.0))))';
  const values = await evaluate('window.__EC_WASM__.evalEc(' + JSON.stringify(portableValues) + ')');
  if (values !== 'true') throw new Error('WASM portable values returned ' + values);
  if (scenario === 'loom') {
    await click('loom-inc');
    return { cnt: await waitText('loom-cnt', 'n=7'), errs };
  }
  const initTab = await text('active-tab');
  const initOrd = await text('ord-o1');
  await click('btn-risk');
  const afterTab = await waitText('active-tab', 'tab=risk');
  const patchOps1 = await evaluate('window.__EC_WASM__.evalEc("(:last-ops (ec.ui.browser/inspect-state))")');
  await click('btn-approve');
  const afterOrd = await waitText('ord-o1', 'Alpha:APPROVED');
  await click('go-item');
  const txt = await waitText('item-id', 'item=99');
  return { initTab, initOrd, afterTab, patchOps1, afterOrd, afterItem: {txt, path: await evaluate('location.pathname')}, errs };
}

async function main(scenario, url) {
  const profile = await fs.mkdtemp(path.join(os.tmpdir(), 'ec-cutover-'));
  const chrome = spawn(process.env.CHROME_BIN || 'chromium', ['--headless=new', '--no-sandbox', '--disable-gpu',
    '--user-data-dir=' + profile, '--remote-debugging-port=0', 'about:blank'], {stdio: 'ignore'});
  const exited = once(chrome, 'exit');
  let socket;
  try {
    const target = await until(async () => {
      if (chrome.exitCode !== null) throw new Error('Chromium exited with ' + chrome.exitCode);
      try {
        const port = (await fs.readFile(path.join(profile, 'DevToolsActivePort'), 'utf8')).split('\n')[0];
        const tabs = await (await fetch('http://127.0.0.1:' + port + '/json/list')).json();
        return tabs.find(tab => tab.type === 'page');
      } catch { return false; }
    }, 'Chromium debugger');
    socket = new WebSocket(target.webSocketDebuggerUrl);
    await once(socket, 'open');
    console.log(JSON.stringify(await exercise(socket, scenario, url)));
  } finally {
    socket?.close();
    chrome.kill();
    await exited;
    await fs.rm(profile, { recursive: true, force: true, maxRetries: 4, retryDelay: 100 });
  }
}
main(...process.argv.slice(2)).catch(error => { console.log(String(error)); process.exitCode = 1; });
