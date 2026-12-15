// Run the same Enchant kernel in Chromium. The toy frame is synthetic.
const {chromium, until} = require('../../tests/browser/chromium.cjs');
const {readFileSync} = require('node:fs');
const [url, frame] = process.argv.slice(2);
const [token, rows] = JSON.parse(frame);
const numeric = value => Number.isSafeInteger(value) ||
  (Array.isArray(value) && value.every(numeric));
if (typeof token !== 'string' || !/^[a-f0-9]{64}$/.test(token) || !numeric(rows)) throw Error('invalid frame');

chromium(async ({send, evaluate, errs}) => {
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Page.navigate', {url});
  await until(() => evaluate('!!window.__EC_WASM__ && document.documentElement.dataset.live === "1"'), 'WASM mount');
  const source = readFileSync('packages/datom/src/change/dbsp/join.ec', 'utf8')
    .replace(/^\(ns datom\.change\.dbsp\.join\)/, '');
  const program = '(do ' + source + '\n(move-counts ' + JSON.stringify([token, rows]) + '))';
  const reply = await evaluate('window.__EC_WASM__.evalEc(' + JSON.stringify(program) + ')');
  if (errs.length) throw Error(errs.join(', '));
  // evalEc prints space-delimited vectors and an unquoted digest.
  // Accept only this restricted numeric format. Never evaluate a reply.
  const match = /^\[([0-9a-f]{64}) (\[[0-9 \[\]-]*\])\]$/.exec(reply);
  if (!match || match[1] !== token) throw Error('invalid WASM reply');
  const result = JSON.parse(match[2].replace(/ +/g, ','));
  if (!numeric(result)) throw Error('invalid WASM number');
  console.log(JSON.stringify([match[1], result]));
}).catch(error => { console.error(error); process.exitCode = 1; });
