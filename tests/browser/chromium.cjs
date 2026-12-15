const { spawn, spawnSync } = require('node:child_process');
const { once } = require('node:events');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');

function findChromeBin() {
  if (process.env.CHROME_BIN) return process.env.CHROME_BIN;
  for (const cand of ['chromium', 'chromium-browser', 'google-chrome', 'google-chrome-stable']) {
    const r = spawnSync('which', [cand], { encoding: 'utf8' });
    if (r.status === 0 && r.stdout.trim()) return r.stdout.trim();
  }
  return 'chromium';
}

async function until(read, description) {
  const deadline = Date.now() + 20000;
  while (Date.now() < deadline) {
    const value = await read();
    if (value) return value;
    await delay(50);
  }
  throw new Error('Timed out waiting for ' + description);
}

function devtools(ws) {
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
  return {send, evaluate, errs};
}

async function chromium(exercise) {
  const profile = await fs.mkdtemp(path.join(os.tmpdir(), 'ec-cutover-'));
  const chrome = spawn(findChromeBin(), ['--headless=new', '--no-sandbox', '--disable-gpu',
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
    return await exercise(devtools(socket));
  } finally {
    socket?.close();
    chrome.kill();
    await exited;
    await fs.rm(profile, { recursive: true, force: true, maxRetries: 4, retryDelay: 100 });
  }
}

module.exports = { chromium, until };
