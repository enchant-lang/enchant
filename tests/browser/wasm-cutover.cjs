const { chromium, until } = require('./chromium.cjs');

async function exercise({send, evaluate, errs}, scenario, url) {
  const element = id => 'document.getElementById(' + JSON.stringify(id) + ')';
  const click = id => evaluate(element(id) + '.click()');
  const text = id => evaluate(element(id) + '?.textContent');
  const waitText = (id, expected) => until(async () => (await text(id)) === expected && expected, id);
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Page.navigate', {url});
  await until(() => evaluate('!!window.__EC_WASM__ && document.documentElement.dataset.live === "1"'), 'WASM mount');
  const portableValues = '(let [b (ec.buf/new 4)] (ec.buf/push! b "ok") ' +
    '(and (= "ok" (ec.buf/freeze b)) (= 1970 (:year (second (ec.core.time/from-unix 0)))) ' +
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
  const patchOps1 = await evaluate('window.__EC_WASM__.evalEc("(:last-ops (ui.render.web.browser/inspect-state))")');
  await click('btn-approve');
  const afterOrd = await waitText('ord-o1', 'Alpha:APPROVED');
  await click('go-item');
  const txt = await waitText('item-id', 'item=99');
  return { initTab, initOrd, afterTab, patchOps1, afterOrd, afterItem: {txt, path: await evaluate('location.pathname')}, errs };
}

const [scenario, url] = process.argv.slice(2);
chromium(cdp => exercise(cdp, scenario, url))
  .then(result => console.log(JSON.stringify(result)))
  .catch(error => { console.log(String(error)); process.exitCode = 1; });
