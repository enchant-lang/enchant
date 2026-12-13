// One outstanding message per view. Preserve edit order, collapse transient
// pointer samples, and replay each key in a burst through the native reducer.
window.Folio = (() => {
  const queue = [], patches=[];
  let socket, connected=false, pending=null, cursor=null, vm, signature;
  const encoder=new TextEncoder(), decoder=new TextDecoder();
  const directions={h:0,left:0,j:1,down:1,k:2,up:2,l:3,right:3};
  const status=state=>document.documentElement.dataset.connection=state;
  status('connecting');
  function pump(){
    if (!connected || pending || !queue.length || socket.readyState!==1) return;
    pending=queue.shift();
    socket.send(JSON.stringify(pending.batch ? {kind:'keys',value:JSON.stringify(pending.batch)} : pending));
  }
  function send(ws, synced, kind, term, value){
    socket=ws;
    const prev=queue.at(-1);
    if(kind==='key' && term==='[:ed/key]'){
      const k=JSON.parse(value);
      if(prev?.batch?.length < 64) prev.batch.push(k);
      else queue.push({batch:[k]});
      predict(k);
    } else {
      if (kind==='cell' && term==='[:ed/hover]' && (pending || queue.length)) return;
      if (prev && prev.term===term && prev.kind===kind && (kind==='viewport'||kind==='input')) queue.pop();
      queue.push({kind,term,value:String(value??'')});
    }
    if (synced) pump();
  }
  function evaluate(src){
    const bytes=encoder.encode(src),p=vm.ec_alloc(bytes.length);
    try {
      new Uint8Array(vm.memory.buffer,p,bytes.length).set(bytes);
      if(vm.ec_eval(p,bytes.length)!==0) throw Error('Walk projection failed');
      return decoder.decode(new Uint8Array(vm.memory.buffer,vm.ec_res_ptr(),vm.ec_res_len()));
    } finally {vm.ec_free(p,bytes.length)}
  }
  async function boot(){
    const [res,walk]=await Promise.all([fetch('/__folio/enchant-browser.wasm'),fetch('/__folio/walk.ec').then(r=>r.text())]);
    const module=await WebAssembly.compileStreaming(res);
    const env={ec_now_ms:()=>performance.now(),ec_storage_get:()=>-1,ec_storage_put:()=>0,
               ec_ws_send_bin:()=>0,ec_dom_op:()=>0,ec_log:()=>0};
    vm=(await WebAssembly.instantiate(module,{env})).exports;
    evaluate(walk);
    document.documentElement.dataset.walk='wasm';
    if (!pending) reconcile();
  }
  function disable(){
    vm=undefined;cursor=null; document.documentElement.dataset.walk='server';
  }
  // The VM receives numeric spans and edges only. Source text is never evaluated.
  function reconcile(){
    CSS.highlights?.delete('form');
    cursor=null;
    const el=document.getElementById('ec-editor-root'), raw=el?.dataset.tree;
    if(!vm || !raw || !CSS.highlights) return;
    try {
      if(signature!==raw){
        if(!/^[\d,\[\] ]+$/.test(raw)) return;
        evaluate('(do (def tree '+raw+') 0)');
        signature=raw;
      }
      cursor={id:Number(el.dataset.form),lines:JSON.parse(el.dataset.lines),top:Number(el.dataset.top)};
      for(const msg of queue){
        if(!msg.batch){ cursor=null;break }
        for(const k of msg.batch)predict(k);
      }
    } catch {disable()}
  }
  function predict(k){
    const dir=directions[k.key==='char'?k.ch:k.key];
    if(!cursor || !Number.isInteger(dir) || k.ctrl || k.alt){cursor=null;CSS.highlights?.delete('form');return}
    try {
      const result=evaluate('(ec.dev.source.selection/step tree '+cursor.id+' '+dir+')');
      if(!/^\[\d+ \d+ \d+\]$/.test(result)) throw Error('Invalid selection');
      const [id,a,b]=result.slice(1,-1).split(' ').map(Number),ranges=[];
      cursor.id=id;
      for(const row of document.querySelectorAll('pre.ec-code [data-row]')){
        let pos=cursor.lines[cursor.top+Number(row.dataset.row)];
        if(pos==null || pos>=b)break;
        for(const span of row.children){
          if(span.hasAttribute('data-gutter-row'))continue;
          const text=span.firstChild;if(!text)continue;
          const chars=Array.from(text.data), end=pos+chars.length;
          if(pos<b && end>a){
            const range=new Range();
            range.setStart(text,chars.slice(0,Math.max(0,a-pos)).join('').length);
            range.setEnd(text,chars.slice(0,b-pos).join('').length);
            ranges.push(range);
          }
          pos=end;
        }
      }
      CSS.highlights.set('form',new Highlight(...ranges));
    }catch{disable()}
  }
  document.addEventListener('keydown',e=>{
    const command=e.target.closest?.('[role=button][data-ev-click]');
    if(!command)return;
    if(e.key==='Tab'){e.stopImmediatePropagation();return}
    if(e.key==='Enter' || e.key===' '){
      e.preventDefault(); e.stopImmediatePropagation();command.click();
    }
  },true);
  boot().catch(disable);
  return {
    send,
    decode(msg){
      if(msg.remember!=null) patches[msg.remember]=msg.ops;
      if(msg.reuse!=null){
        msg.ops=patches[msg.reuse];
        if(!msg.ops)throw Error('Resync missing patch');
      }
      return msg;
    },
    cellWidth(pre){
      const gutter=pre.querySelector('[data-gutter-row]');
      return gutter?.getBoundingClientRect().width/gutter?.textContent.length || parseFloat(getComputedStyle(pre).fontSize)*.6;
    },
    offline(){connected=false;status('offline');pending=null;cursor=null},
    frame(){
      pending=null;reconcile();
      document.querySelectorAll('#ec-editor-root [data-ev-click]:not([role])').forEach(el=>{
        el.setAttribute('role','button');el.tabIndex=0;
        if(el.title)el.setAttribute('aria-label',el.title);
      });
    },
    ready(){connected=true;socket=window.Live.ws;status('ready');pump()}
  }
})();

// A real input brings up the soft keyboard. The structural editor remains
// the sole text owner and receives committed IME text as a single paste.
document.addEventListener('click',e=>{
  if(!e.target.closest('#ec-mobile-keys #ec-btn-type'))return;
  const input=document.createElement('textarea');
  input.className='folio-ime';input.setAttribute('aria-label','Type in selected form');
  document.body.appendChild(input);
  input.addEventListener('input',ev=>{
    if(ev.isComposing)return;
    if(input.value)window.Folio.send(window.Live.ws,true,'input','[:ed/paste]',input.value);
    input.value='';
  });
  input.addEventListener('beforeinput',ev=>{
    if(ev.inputType==='deleteContentBackward'){
      ev.preventDefault();window.Folio.send(window.Live.ws,true,'key','[:ed/key]','{"key":"backspace"}');
    }
  });
  input.addEventListener('blur',()=>input.remove());
  input.focus({preventScroll:true});
});
