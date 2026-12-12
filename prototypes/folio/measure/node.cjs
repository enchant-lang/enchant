// Browser-node parity and offline interaction check. Only run against a practice view.
const {chromium}=require('playwright'), assert=require('node:assert/strict'), fs=require('node:fs');
(async()=>{
 const out=process.argv[3];
 if(out) fs.mkdirSync(out,{recursive:true,mode:0o700});
 const browser=await chromium.launch({executablePath:process.env.CHROMIUM||process.env.HOME+'/.nix-profile/bin/chromium',args:['--no-sandbox']});
 try{
 const p=await browser.newPage({viewport:{width:1360,height:900}}), errors=[];
 p.setDefaultTimeout(8000);
 p.on('pageerror',e=>errors.push(e.message));
 p.on('console',e=>{if(e.type()==='error'||e.text().includes('on-dom-event! error'))errors.push(e.text())});
 const click=async(term,value)=>p.locator('[data-ev-click="'+term+'"]'+(value===undefined?'':'[value="'+value+'"]')).first().click();
 const capture=async name=>{
   if(out) await p.screenshot({path:out+'/'+name+'.png',fullPage:true});
   assert.ok(await p.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),name);
 };
 await p.goto(process.argv[2],{timeout:45000});
 await p.waitForFunction(()=>window.__EC_WASM__?.evalEc('(:synced-tx @ec.ui.browser/STATE)')==='1');
 const startup=await p.evaluate(async()=>{
   await document.fonts.ready;
   const resources=performance.getEntriesByType('resource');
   return {readyMs:Math.round(performance.now()),wasmBytes:resources.filter(x=>x.name.includes('.wasm')).reduce((n,x)=>n+x.encodedBodySize,0)};
 });
 console.log('Navigation through sync and fonts',startup);
 await p.evaluate(()=>window.__EC_WASM__.setOffline(true));
 await p.context().setOffline(true);
 const original=fs.readFileSync('examples/studio/garden.ec.org','utf8');
 await capture('document');
 await p.locator('.disclosure').first().click();
 assert.equal(await p.locator('.task').count(),0);
 await p.locator('.disclosure').first().click();
 await p.locator('.decision .state').click();
 await p.locator('.task').last().click();
 await p.locator('.matrix .state').last().click();
 await p.locator('.prose').first().click();
 await p.locator('.rewrite input').fill('Garden 🌿');
 await click('commit-text');
 await click('page','Source');
 const source=()=>p.locator('.raw pre').textContent();
 const changed=await source();
 assert.match(changed,/Garden 🌿/);
 assert.match(changed,/\[X\] Send/);
 assert.equal(changed,original.replace(/^A little train.*$/m,'Garden 🌿')
   .replace('[ ] Send','[X] Send').replace('status proposed','status accepted')
   .replace('Terrace | y | ~','Terrace | y | n'));
 for(let i=0;i<4;i++)await click('undo');
 assert.equal(await source(),original);
 await click('page','Explore');
 await capture('explore');
 await p.locator('#what-if').press('ArrowRight');
 await p.getByText(/Saw 18/).waitFor(); await capture('counterexample');
 await click('restore'); await p.getByText(/Saw 14/).waitFor();
 await click('step',4);
 assert.match(await p.locator('.trace').innerText(),/14/);
 await click('move',1);
 assert.equal(await p.locator('mark').textContent(),'inc');
 await click('variant',1);
 assert.match(await p.locator('.after').innerText(),/->>/);
 await click('variant',0);
 await click('edit');
 await p.locator('textarea').fill('旅😀');
 assert.equal(await p.locator('textarea').inputValue(),'旅😀');
 await click("scratch"); await p.getByText(/Typed draft/).first().waitFor();
 await click("undo"); await click("page","Explore"); await click("edit");
 await p.locator('textarea').fill('(defn fare [km] (-> 2 (* km) inc))');
 await click('learn');
 await capture('matches');
 assert.ok(await p.locator('.matches button').count()>=2);
 await p.locator('.matches button').last().click();
 await click('apply');
 await capture('review');
 await click('undo');
 await p.getByText(/No edits yet/).waitFor();
 await click('redo');
 await click('page','Agent');
 assert.match(await p.locator('main').innerText(),/return-trip\/thread/);
 await click('page','Read');
 await click('fold','Edited');
 assert.equal(await p.locator('.paper article').count(),1);
 await click('choose',0);
 await click('page','Read');await click('fold','Impact');
 assert.equal(await p.locator('.paper article').count(),3);
 await click('page','Explore');
 for(const width of [320,390,720,768,1024,1280]){
   await p.setViewportSize({width,height:844});await capture('viewport-'+width);
   await click('page','Document');await capture('org-'+width);
   await click('page','Explore');
 }
 const times=await p.evaluate(()=>{
   const samples=[];
   for(let i=0;i<20;i++){
     const start=performance.now();window.__EC_WASM__.fire('click','move',i%2?'2':'1');
     samples.push(performance.now()-start);
   }
   return samples.sort((a,b)=>a-b);
 });
 console.log('20 offline moves, median synchronous ms',times[10]);
 const frames=await p.evaluate(async()=>{
   const tick=()=>new Promise(resolve=>requestAnimationFrame(resolve)), samples=[];
   for(let i=0;i<20;i++){
     await tick();
     const start=performance.now();
     document.querySelector('[data-ev-click="move"][value="'+(i%2?2:1)+'"]').click();
     await tick();
     samples.push(performance.now()-start);
   }
   return samples.sort((a,b)=>a-b);
 });
 console.log('Click to next animation callback ms', {median:frames[10],p95:frames[18]});
 assert.deepEqual(errors,[]);
 console.log('PASS offline playback, navigation, variants, typing, discovery, apply, undo/redo, agent handoff, semantic folds and six widths');
 }finally{await browser.close()}
})().catch(e=>{console.error(e);process.exitCode=1});
