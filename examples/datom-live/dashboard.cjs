const {chromium, until} = require('../../tests/browser/chromium.cjs');
chromium(async ({send, evaluate, errs}) => {
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Emulation.setDeviceMetricsOverride', {width:950, height:930, deviceScaleFactor:1, mobile:false});
  await send('Page.navigate', {url:process.argv[2]});
  await until(() => evaluate('!!window.__EC_WASM__ && document.documentElement.dataset.live === "1"'), 'mount');
  for (const [id, expected] of [[null,'13,3'],['move','5,11'],['toggle','5,3'],['move','5,3'],['toggle','13,3']]) {
    if (id) {
      const old = await evaluate('document.querySelector("header").textContent');
      await evaluate('document.getElementById('+JSON.stringify(id)+').click()');
      await until(async () => await evaluate('document.querySelector("header").textContent') !== old, 'basis');
    }
    await until(async () => await evaluate('["North","South"].map(s=>document.getElementById(s).textContent).join(",")') === expected, expected);
    if (!id && process.env.DATOM_PREVIEW) {
      const image = await send('Page.captureScreenshot', {format:'png', captureBeyondViewport:true});
      require('node:fs').writeFileSync(process.env.DATOM_PREVIEW, Buffer.from(image.data, 'base64'));
    }
    console.log('Team totals', expected);
  }
  if (errs.length) throw Error(errs.join(', '));
}).catch(e => { console.error(e); process.exitCode = 1; });
