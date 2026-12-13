// Browser-node parity and offline interaction check. Only run against a practice view.
const {chromium}=require('playwright'), assert=require('node:assert/strict'), fs=require('node:fs');
(async()=>{
 const out=process.argv[3];
 if(out) fs.mkdirSync(out,{recursive:true,mode:0o700});
 const browser=await chromium.launch({executablePath:process.env.CHROMIUM||process.env.HOME+'/.nix-profile/bin/chromium',args:['--no-sandbox']});
 try{
 const context=await browser.newContext({viewport:{width:1360,height:900}});
 const p=await context.newPage(), errors=[];
 p.setDefaultTimeout(8000);
 p.on('pageerror',e=>errors.push(e.message));
 p.on('console',e=>{if(e.type()==='error'||e.text().includes('on-dom-event! error'))errors.push(e.text())});
 const click=async(term,value)=>p.locator('[data-ev-click="'+term+'"]'+(value===undefined?'':'[value="'+value+'"]')).first().click();
 const capture=async name=>{
   if(out) await p.screenshot({path:out+'/'+name+'.png',fullPage:true});
   assert.ok(await p.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),name);
 };
 await p.goto(process.argv[2],{timeout:45000});
 await p.waitForFunction(()=>window.__EC_WASM__?.evalEc('(:synced-tx @ui.render.web.browser/STATE)')==='1');
 const startup=await p.evaluate(async()=>{
   await document.fonts.ready;
   const resources=performance.getEntriesByType('resource');
   return {readyMs:Math.round(performance.now()),wasmBytes:resources.filter(x=>x.name.includes('.wasm')).reduce((n,x)=>n+x.encodedBodySize,0)};
 });
 console.log('Navigation through sync and fonts',startup);
 const original=fs.readFileSync('examples/studio/garden.ec.org','utf8');
 const source=()=>p.locator('.raw pre').textContent();
 const edit=async(selector,text,key='Control+Enter')=>{
   const el=p.locator(selector).first();
   assert.equal(await el.getAttribute('contenteditable'),'plaintext-only');
   await el.fill(text);
   await el.press(key);
 };
 assert.equal(await p.locator('textarea').count(),0);
 assert.equal(await p.locator('.story .ink').count(),29);
 // Rebuild after a structural insertion. Only the requesting tab sees it.
 const other=await p.context().newPage();
 await other.goto(process.argv[2]);
 await other.locator('.cover').waitFor();
 await click('page','Source');
 const added=original+'\n* New stop\nThis is a test.\n';
 await edit('.raw .ink',added);
 assert.equal(await source(),added);
 const [download]=await Promise.all([p.waitForEvent("download"),p.locator("[data-download-text]").click()]);
 assert.equal(fs.readFileSync(await download.path(),"utf8"),added);
 assert.equal(download.suggestedFilename(),"garden.ec.org");
 await click('reread');
 await p.getByText('New stop',{exact:true}).waitFor();
 assert.equal(await other.locator('.section-title').count(),6);
 await other.close();
 await click('undo');assert.equal(await source(),original);
 await click('redo');assert.equal(await p.locator('.section-title').count(),7);
 await click('undo');
 await p.evaluate(()=>window.__EC_WASM__.setOffline(true));
 await p.context().setOffline(true);
 await edit('.raw .ink',original.replace('The garden line','A new line'));
 assert.equal(await source(),original.replace('The garden line','A new line'));
 await click('page','Document');
 assert.equal(await p.locator('.cover h1').textContent(),'A new line');
 await click('undo');
 await capture('document');
 await p.locator('.disclosure').first().click();
 assert.equal(await p.locator('.task').count(),0);
 await p.locator('.disclosure').first().click();
 await p.locator('.decision .state').click();
 await p.locator('.task').last().click();
 await p.locator('.matrix .state').last().click();
 await edit('.prose .ink','Garden 🌿');
 await edit('.cover .ink','New trip','Escape');
 assert.equal(await p.locator('.cover h1').textContent(),'The garden line');
 await edit('.section-title .ink','Saturday','Control+Enter');
 await edit('.task-line .ink','Menu');
 await edit('.decision h3 .ink','Seating plan');
 await edit('.decision p .ink','Keep the seats.\nBring tea.');
 await edit('.matrix h3 .ink','Readiness');
 await edit('.matrix td .ink','Stop');
 await edit('.recorded .ink','pending');
 await edit('.inline-code .ink','(inc 4)');
 await edit('.inline-code .ink','(inc 5)');
 await click('page','Source');
 const changed=await source();
 assert.match(changed,/Garden 🌿/);
 assert.match(changed,/\[X\] Send/);
 assert.equal(changed,original.replace(/^A little train.*$/m,'Garden 🌿')
   .replace('[ ] Send','[X] Send').replace('status proposed','status accepted')
   .replace('Terrace | y | ~','Terrace | y | n')
   .replace('A Saturday in Rabat','Saturday').replace('Confirm the garden menu','Menu')
   .replace('Terrace seating','Seating plan').replace('Keep two seats by the orange trees for walk-ins.','Keep the seats.\nBring tea.')
   .replace('Service readiness','Readiness').replace('Station |','Stop |').replace(': true',': pending')
   .replace('(defn fare [km] (inc (* 2 km)))','(inc 5)'));
 for(let i=0;i<13;i++)await click('undo');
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
 const live=p.locator('.surface .ink');
 await live.focus();
 await live.press('Control+Home');await live.press('ArrowRight');
 await p.keyboard.type('hjkluT');
 assert.ok((await live.textContent()).startsWith('(hjkluTdefn'));
 await live.press('Escape');
 await edit('.surface .ink','旅😀');
 assert.equal(await live.textContent(),'旅😀');
 await click("undo");
 await edit('.surface .ink','(defn fare [km] (-> 2 (* km) inc))');
 await click('learn-edited');
 await capture('matches');
 assert.equal(await p.locator('.matches button').count(),1);
 await p.locator('.matches button').last().click();
 await click('apply');
 await capture('review');
 await click('undo');await click('undo');
 await p.getByText(/No edits yet/).waitFor();
 await click('redo');
 await click('redo');
 await click('page','Agent');
 assert.match(await p.locator('main').innerText(),/return-trip\/thread/);
 await click('page','Read');
 await click('fold','Edited');
 assert.equal(await p.locator('.paper article').count(),2);
 await edit('.paper article pre .ink','(inc 8)');
 await click('page','Document');
 assert.equal(await p.locator('.inline-code .ink').first().textContent(),'(inc 8)');
 await click('undo');
 await click('choose',0);
 await click('page','Read');await click('fold','Impact');
 assert.equal(await p.locator('.paper article').count(),3);
 await click('page','Explore');
 for(const width of [320,390,720,768,1024,1280]){
   await p.setViewportSize({width,height:844});await capture('viewport-'+width);
   await click('page','Document');await capture('org-'+width);
   if(width===390){
     await edit('.prose .ink','');await edit('.prose .ink','Mobile 🌱');
     assert.equal(await p.locator('.prose .ink').first().textContent(),'Mobile 🌱');
     await click('undo');await click('undo');
   }
   await click('page','Explore');
 }
 await click("undo");await click("undo");await click("choose",0);
 assert.equal(await p.locator(".moves button").count(),4);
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
 console.log('PASS inline fields, source refresh, isolated tabs, offline playback, navigation, variants, typing, discovery, apply, undo/redo, agent handoff, semantic folds and six widths');
 }finally{await browser.close()}
})().catch(e=>{console.error(e);process.exitCode=1});
