// Exercise both entry points through the actual browser transport.
const {chromium}=require('playwright'),assert=require('node:assert/strict'),fs=require('node:fs');
(async()=>{
 const browser=await chromium.launch({executablePath:process.env.CHROMIUM||process.env.HOME+'/.nix-profile/bin/chromium',args:['--no-sandbox']});
 const [garden,plain,output]=process.argv.slice(2);
 if(output)fs.mkdirSync(output,{recursive:true,mode:0o700});
 try{
 const page=await browser.newPage({viewport:{width:1400,height:925}}), errors=[];
 page.on('pageerror',e=>errors.push(e.message));
 page.on('console',m=>{if(m.type()==='error'||m.text().includes('on-dom-event! error'))errors.push(m.text())});
 page.setDefaultTimeout(5500);
 const ready=()=>page.waitForFunction(()=>window.__EC_WASM__?.evalEc('(:synced-tx @ui.render.web.browser/STATE)')==='1');
 const open=async url=>{await page.goto(url,{timeout:30000});await ready()};
 const button=(t,v)=>page.locator('[data-ev-click="'+t+'"]'+(v==null?'':'[value="'+v+'"]')).first();
 const click=(...args)=>button(...args).click();
 const press=k=>page.keyboard.press(k);
 const type=s=>page.keyboard.insertText(s);
 const focused=()=>page.evaluate(()=>document.activeElement.id);
 const ink=sel=>page.locator(sel+' .ink').first();
 const code=()=>ink('.surface').textContent();
 const shot=async name=>{
   await page.mouse.move(2,2);await page.evaluate(()=>document.fonts.ready);
   await page.waitForTimeout(180);
   if(output)await page.screenshot({path:output+'/'+name+'.png'});
   assert.ok(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),name);
 };
 const palette=async(mode,query)=>{
   await click('panel',mode);assert.equal(await focused(),'tool-input');
   await page.keyboard.type(query);await press('Enter');
 };
 await open(garden);
 const original=fs.readFileSync('examples/studio/garden.ec.org','utf8');
 const src=async()=>{await click('page','Source');return page.locator('.raw pre').textContent()};
 const doc=()=>click('page','Document');
 for(const id of ['garden','ledger','reactor','loom','pebble']){
   await click('panel','theme');await click('theme',id);
   for(const mode of ['light','dark']){
     await click('mode',mode);await click('close');
     assert.equal(await page.locator('.desk').getAttribute('data-mode'),mode);
     await shot(id+'-'+mode);
     await click('panel','theme');
   }
   await click('close');
 }
 await page.reload();await ready();
 assert.equal(await page.locator('.desk').getAttribute('data-theme'),'pebble');
 assert.equal(await page.locator('.desk').getAttribute('data-mode'),'dark');
 await click('panel','theme');await click('theme','garden');await click('close');
 console.log('PASS ten Loom appearances and reload');
 await press('Control+k');await page.keyboard.type('xxxxxxxx');await press('Enter');
 assert.equal(await focused(),'tool-input');await press('Escape');
 await press('Control+k');await press('ArrowDown');await press('ArrowDown');
 assert.equal(await page.evaluate(()=>document.activeElement.value),'heading');
 await press('ArrowUp');await press('Enter');assert.match(await focused(),/^ink-block-/);
 await press('Control+Enter');await click('undo');assert.equal(await src(),original);await doc();
 await ink('.prose').focus();await press('Control+End');await press('Enter');
 await press('Backspace');assert.equal(await page.locator('.prose').count(),6);
 await press('Control+End');await press('Enter');
 assert.match(await focused(),/^ink-block-/);
 await press('/');assert.equal(await focused(),'tool-input');await shot('slash');
 await page.keyboard.type('to-do');await press('Enter');assert.match(await focused(),/^ink-block-/);
 await type('Pack tea');await press('Enter');await type('Pack fruit');await press('Control+Enter');
 assert.match(await src(),/sunset\.\n- \[ \] Pack tea\n- \[ \] Pack fruit\n- \[X\] Confirm/);
 for(let n=0;n<4;n++)await click('undo');
 assert.equal(await src(),original);
 await doc();
 await ink('.prose').fill('Hi 🌱world');await press('End');
 for(let n=0;n<5;n++)await press('ArrowLeft');
 await press('Enter');await type('new ');await press('Control+Enter');
 assert.match(await src(),/Hi 🌱\nnew world/);
 await click('undo');await click('undo');
 await doc();await click('plus',1);await click('insert','decision');
 await type('Inline decision');await press('Control+Enter');
 assert.match(await src(),/sunset\.\n#\+begin_decision .*\nInline decision\n#\+end_decision\n-/);
 await click('undo');await click('undo');await doc();
 await palette('add','enchant');await type('(inc 4)');await press('Control+Enter');
 assert.match(await src(),/#\+begin_src enchant :id block-\d+\n\(inc 4\)\n#\+end_src\n$/);
 await click('undo');await click('undo');await doc();
 await ink('.prose').focus();await press('Control+End');await press('Shift+Enter');await type('soft');await press('Control+Enter');
 assert.match(await src(),/sunset\.\nsoft\n-/);await click('undo');
 console.log('PASS Enter, slash, task continuation, Unicode split, decision, new cell, soft break and undo');
 await click('page','Explore');
 const testCommand=async()=>{
   const before=await code();
   await palette('tools','wrap-bracket');
   await page.locator('.preview').waitFor();await shot('preview');
   assert.equal(await code(),before);
   await click('apply-tool');
   assert.notEqual(await code(),before);
   await click('undo');assert.equal(await code(),before);
   await click('redo');assert.notEqual(await code(),before);
   await click('undo');
 };
 await testCommand();
 await palette('find','km');assert.equal(await page.locator('mark').textContent(),'km');
 console.log('PASS Garden form preview, apply, undo, redo, find');
 await click('file','code');
 assert.equal(await code(),fs.readFileSync('examples/enchant_edit/pricing.ec','utf8'));
 await ink('.surface').fill('(inc 42)');await press('Control+Enter');
 await click('file','book');assert.equal(await src(),original);
 await click('file','code');assert.equal(await code(),'(inc 42)');
 await click('undo');await shot('pricing-in-garden');
 console.log('PASS independent file copies');
 await open(plain);await shot('standalone');
 assert.equal(await code(),fs.readFileSync('examples/enchant_edit/pricing.ec','utf8'));
 await page.locator('.defs button').filter({hasText:'receipt'}).click();
 assert.match(await page.locator('mark').textContent(),/^\(defn receipt/);
 await testCommand();
 await ink('.surface').fill('(defn demo [n] (inc n))');await press('Control+Enter');
 await click('tool','analyze');await page.locator('.defs button').filter({hasText:'demo'}).waitFor();
 assert.equal(await code(),'(defn demo [n] (inc n))');
 await click('undo');
 for(const width of [320,390,768,1024,1400]){
   await page.setViewportSize({width,height:850});await shot('plain-'+width);
 }
 assert.deepEqual(errors,[]);
 console.log('PASS standalone outline, form preview, typed buffer, reader, responsive layouts');
 } finally {await browser.close()}
})().catch(e=>{console.error(e);process.exitCode=1});
