const {chromium, until} = require('./chromium.cjs');
const {readFileSync} = require('node:fs');

chromium(async ({send, evaluate, errs}) => {
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Page.navigate', {url: process.argv[2]});
  await until(() => evaluate('!!window.__EC_WASM__ && document.documentElement.dataset.live === "1"'), 'WASM mount');
  const source = readFileSync('packages/datom/src/change/dbsp/join.ec', 'utf8');
  const probe = readFileSync('tests/browser/datom-join.ec', 'utf8');
  const program = '(do ' + source.replace(/^\(ns datom\.change\.dbsp\.join\)/, '') + '\n' + probe + ')';
  const answer = await evaluate('window.__EC_WASM__.evalEc(' + JSON.stringify(program) + ')');
  if (answer !== 'true' || errs.length) throw new Error(JSON.stringify({answer, errs}));
  console.log('Chromium WASM join, fan-out, grouped counts and retractions passed');
}).catch(e => { console.log(String(e)); process.exitCode = 1; });
