// End-to-end checks against an isolated Loom demo instance.
const {chromium} = require('playwright');
const assert = require('node:assert/strict');
const url = process.env.SETTINGS_URL || 'http://127.0.0.1:43712';
(async () => {
  const browser = await chromium.launch({executablePath:process.env.CHROMIUM});
  try {
    for (const width of [1160,375,320]) {
      const page = await browser.newPage({viewport:{width,height:900}});
      page.setDefaultTimeout(8000);
      const errors = [];
      page.on('pageerror', e=>errors.push(e.message));
      page.on('console', m=>{if (m.type()==='error') errors.push(m.text())});
      await page.goto(url);
      await page.waitForFunction(()=>window.Live?.ws?.readyState===1);
      const press = name=>page.getByRole('button',{name,exact:true}).click();
      const status = async label=>{
        await page.getByRole('status').filter({hasText:label}).waitFor();
        assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1),'Horizontal overflow');
      };
      await page.getByText('Connections',{exact:true}).waitFor();
      assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1),'List overflow');
      await press('Add key');
      await press('Use sample key');
      await page.getByText('Demo key saved').waitFor();
      await press('Manage');
      await press('Remove key');
      await press('Review');
      await status('Needs review');
      if(process.env.SHOTS) await page.screenshot({path:process.env.SHOTS+'/loom-'+width+'.png',fullPage:true});
      await press('Allow once');
      await status('One use left');
      await press('Family calendar');
      await status('Needs review');
      await press('‹ Connections');
      await press('App access (1)');
      await press('Manage');
      await press('Try it now');
      await status('Used once');
      await page.getByText('Free from 2 to 3 pm').waitFor();
      await press('Review again');
      await press('Always allow');
      await status('Allowed');
      await press('Ora Hub');
      await page.getByRole('button',{name:'Review',exact:true}).first().click();
      await status('Needs review');
      await press('Request access');
      await status('Awaiting approval');
      await press('Withdraw request');
      await press('Request access');
      await press('Simulate admin approval');
      await press('Revoke access');
      await status('Revoked');
      await press('Personal');
      await press('Manage');
      await status('Allowed');
      await press('‹ Connections');
      await press('Connect');
      await press('Connect GitHub');
      await status('Needs review');
      await press('Decline');
      await status('Declined');
      await press('‹ Connections');
      await press('Suggest');
      await press('Request service');
      await status('Requested');
      await press('‹ Connections');
      await press('History');
      await page.getByText(/Request service · Requested/).waitFor();
      await press('Reset');
      await page.getByText('App access (0)').waitFor();
      assert.deepEqual(errors,[]);
      console.log('Passed at '+width+'px');
      await page.close();
    }
  } finally { await browser.close() }
})().catch(e=>{ console.error(e);process.exitCode=1 });
