// Use on a private view only. Exercise bursts, the lesson, history and two concurrent widths.
const {chromium}=require('playwright'),assert=require('node:assert/strict');
(async()=>{
 const browser=await chromium.launch({executablePath:process.env.CHROMIUM||process.env.HOME+'/.nix-profile/bin/chromium',args:['--no-sandbox']});
 const errors=[];
 try{
  async function open(width){
    const p=await browser.newPage({viewport:{width,height:844}});
    p.setDefaultTimeout(20000);
    p.on('pageerror',e=>errors.push(e.message));
    p.on('console',m=>{if(m.type()==='error')errors.push(m.text())});
    await p.goto(process.argv[2],{timeout:60000});
    await p.waitForFunction(()=>document.documentElement.dataset.connection==='ready' && document.documentElement.dataset.walk==='wasm');
    return p;
  }
  const p=await open(1280),phone=await open(390);
  for(const page of [p,phone])await page.evaluate(()=>{const orig=window.EnchantDOMPatch;window.EnchantDOMPatch=(...args)=>{const ok=orig(...args);if(!ok)console.error('bad patch '+JSON.stringify(args.slice(1)).slice(0,200));return ok}});
  const click=async (p,s)=>p.getByText(s,{exact:true}).first().click();
  const code=p=>p.locator('pre.ec-code [data-row="0"]');
  const burst=(p,keys)=>p.evaluate(keys=>{for(const key of keys)document.dispatchEvent(new KeyboardEvent('keydown',{key,bubbles:true,cancelable:true}))},keys);
  await phone.locator('#ec-mobile-keys').waitFor();
  assert.equal(await p.locator('#ec-mobile-keys').count(),0);
  await burst(p,['j','l','l','l','T']);
  await code(p).filter({hasText:'(-> 2 (* km) inc)'}).waitFor();
  assert.match(await code(phone).innerText(),/inc \(\* 2 km\)/);
  await click(p,'Undo');
  await code(p).filter({hasText:'(inc (* 2 km))'}).waitFor();
  await click(p,'Redo');
  await code(p).filter({hasText:'(-> 2 (* km) inc)'}).waitFor();
  await click(p,'Save');
  await click(p,'Apply to notebook');
  await click(p,'Notebook');
  await click(p,'Impact');
  await p.getByText('Possible readers by symbol mention').waitFor();
  assert.equal(await p.getByText('Edit ferry').count(),0);
  await click(p,'Back to editor');
  await code(p).filter({hasText:'(-> 2 (* km) inc)'}).waitFor();
  await p.reload();
  await code(p).filter({hasText:'(-> 2 (* km) inc)'}).waitFor();
  console.log('pass burst, undo, redo, review, impact, reload, tab isolation');
  await p.close();
  await click(phone,'Break a check');
  await phone.getByText(/Expected/).first().waitFor();
  await click(phone,'Cancel');
  await click(phone,'Type');
  const ime=phone.locator('.folio-ime');
  await ime.waitFor({state:'attached'});await ime.fill('demo ');
  await code(phone).filter({hasText:'demo'}).waitFor();
  await click(phone,'Done');
  await phone.locator('#ec-btn-type').waitFor();
  await phone.locator('#ec-btn-undo').click();
  await phone.waitForFunction(()=>!document.querySelector('pre.ec-code').innerText.includes('demo'));
  for(const width of [320,390,768,900,1024,1280]){
    await phone.setViewportSize({width,height:844});await phone.waitForTimeout(400);
    const overflow=await phone.evaluate(()=>[...document.querySelectorAll('body *')].filter(e=>e.getBoundingClientRect().right>innerWidth+1).slice(0,4).map(e=>e.id||e.parentElement.id||e.tagName));
    console.log(width,overflow);
    assert.ok(await phone.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1));
  }
  assert.deepEqual(errors,[]);
  console.log('pass phone typing, undo, failure, viewport checks');
 }finally{console.log(errors);await browser.close()}
})().catch(e=>{console.error(e);process.exitCode=1})
