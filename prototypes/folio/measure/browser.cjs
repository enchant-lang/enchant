// Extends Notariat's inspect-browser checks with input-to-frame and wire costs.
// Run on a disposable copy. This drives real editor keys and changes the buffer.
const { chromium } = require('playwright');
const fs = require('node:fs');
const [base,out] = process.argv.slice(2);
fs.mkdirSync(out,{recursive:true,mode:0o700});
(async()=>{
 const b=await chromium.launch({executablePath:process.env.CHROMIUM || process.env.HOME+'/.nix-profile/bin/chromium',args:['--no-sandbox']});
 const report={screens:[],errors:[],failedRequests:[]};
 try{
 for (const width of [1440,390]){
  const p=await b.newPage({viewport:{width,height:width===1440?900:844}});
  p.setDefaultTimeout(18000);
  p.on('pageerror',e=>report.errors.push(e.message));
  p.on('console',m=>{if(m.type()==='error')report.errors.push(m.text())});
  p.on('response',r=>{if(r.status()>=400)report.failedRequests.push([r.url(),r.status()])});
  await p.addInitScript(()=>{
    window.runs=[];window.sent=[];window.long=[];
    new PerformanceObserver(entries=>long.push(...entries.getEntries().map(e=>e.duration))).observe({type:'longtask'});
    const WS=WebSocket;
    window.WebSocket=class extends WS{
      constructor(...args){super(...args);this.addEventListener('message',e=>{
        const t=performance.now(), msg=JSON.parse(e.data);
        const row={t,bytes:new Blob([e.data]).size,ops:msg.ops?.length,css:msg.css?.length||0,html:msg.html?.length||0};
        runs.push(row);requestAnimationFrame(()=>requestAnimationFrame(()=>row.paint=performance.now()));
      })}
      send(v){sent.push({t:performance.now(),kind:JSON.parse(v).kind});super.send(v)}
    }
  });
  await p.goto(base,{timeout:60000});
  await p.waitForFunction(()=>runs.length>=2 && document.querySelector('pre.ec-code'));
  await p.waitForTimeout(500);
  async function snap(name){
   await p.waitForTimeout(500);
   const data=await p.evaluate(()=>{
    const rect=el=>el?.getBoundingClientRect().toJSON();
    const controls=[...document.querySelectorAll('[data-ev-click]')].filter(e=>e.offsetWidth);
    return {words:document.body.innerText.trim().split(/\s+/).length,nodes:document.querySelectorAll('*').length,
      overflow:document.documentElement.scrollWidth-innerWidth,code:rect(document.querySelector('pre.ec-code')),
      clipped:controls.filter(e=>rect(e).right>innerWidth+1||rect(e).left<0).map(e=>e.innerText),
      tiny:controls.filter(e=>e.offsetHeight<24).length,controls:controls.length,wasm:document.documentElement.dataset.walk==='wasm',
      keys:sent.filter(x=>x.kind==='key'||x.kind==='keys').length,frames:runs.length,viewports:sent.filter(x=>x.kind==='viewport').length};
   });
   report.screens.push({width,name,...data});console.log(width,name,data.code?.width,data.code?.height,data.clipped.length,data.frames,data.viewports);
   await p.screenshot({path:out+'/'+width+'-'+name+'.png'});
  }
  await snap('open');
  if(width===1440){
   report.samples=await p.evaluate(async()=>{
    const samples=[];
    for(const key of ['j','l','l','l','h','l','h','l','h','l','h','l','h','l','k']){
     const start=runs.length,t=performance.now();
     document.dispatchEvent(new KeyboardEvent('keydown',{key,bubbles:true,cancelable:true}));
     const local=CSS.highlights?.has('form') ? performance.now()-t : null;
     while(!runs[start]?.paint && performance.now()-t<5000) await new Promise(r=>setTimeout(r,4));
     const frame=runs[start];if(!frame?.paint)throw Error('Missing reply for '+key);samples.push({key,local,...frame,reply:frame?.t-t,latency:frame?.paint-t});await new Promise(r=>setTimeout(r,90));
    }return samples;
   });
   const vals=report.samples.map(x=>x.latency).sort((a,b)=>a-b);
   console.log('median',vals[7],'p95',vals[14], 'bytes', report.samples.reduce((a,x)=>a+x.bytes,0));
   await snap('walk');
  }
  await p.getByText('Walk me through',{exact:true}).first().click();
  await p.getByText('Branch here',{exact:true}).waitFor();await snap('lesson');
  await p.getByText('Cancel',{exact:true}).first().click();
  await p.getByText('Walk me through',{exact:true}).waitFor();
  await p.getByText('Notebook',{exact:true}).first().click();
  await p.getByText('Back to editor',{exact:true}).waitFor();await snap('book');
  await p.getByText('Back to editor',{exact:true}).first().click();
  await p.waitForTimeout(350);
  if(width===390)await snap('back');
  report[width]=await p.evaluate(()=>({long, sent:sent.length,wire:runs.reduce((a,x)=>a+x.bytes,0)}));
  await p.close();
  if(report.screens.some(s=>s.overflow>1||s.clipped.length)||report.errors.length||report.failedRequests.length) throw Error("Layout or browser failure, see report.json");
 }
 }finally{fs.writeFileSync(out+'/report.json',JSON.stringify(report,null,2));await b.close()}
})().catch(e=>{console.error(e);process.exitCode=1})
