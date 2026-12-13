(ns test.ec.showcases.showcase-01-zero-js-ledger
  (:require [ec.data.history     :as img]
            [ui.render    :as app]
            [ui.render.engine.diff   :as diff]
            [ec.dev.check.test]))

;; ============================================================================
;; SHOWCASE 1 — Zero-JS Local-First Collaborative Ledger
;;
;; Drives Phases 1–3 end-to-end with 0 `client.js` and 0 JSON on the WS wire:
;;   1. Instant SSR first paint (`ec.html/render-hiccup`) + serves real
;;      `enchant-browser.wasm` + pure-Enchant isomorphic bundle `/__ec/app.ec`
;;   2. Real `enchant-browser.wasm` client (executed live in Node WebAssembly)
;;      running IDENTICAL `ec.data.history` + `ec.data.views` + `ec.data.lens` + `ui.render.engine.diff` +
;;      `ui.render.web.dom` — testing:
;;        - 0 ms offline invalid lens rejection (`tax=99999`)
;;        - 0 ms offline optimistic putback (`tax=750`) + local DBSP rollup
;;        - Concurrent server commit from Tab B while Tab A is offline
;;        - Binary ETF WebSocket reconnect -> bit-exact convergence!
;;        - Local WASM `as-of` bitemporal time-travel (0 server requests!)
;;   3. 200 concurrent real RFC 6455 binary WebSocket clients on stackless
;;      M:N fibers (`os-threads-per-socket == 0`) receiving live ETF broadcast!
;;   4. Durable `ec.data.store` persistence across full server restart!
;; ============================================================================

(def ledger-dbsp-plan
  [{:op :filter    :pred (fn [r] (> (:amt r) 0))}
   {:op :group-sum :group-fn :region :val-fn :amt}])

(def ledger-lenses
  {"tax-bps" {:entity  :cfg/tax
              :attr    :bps
              :default 500
              :int?    true
              :valid?  (fn [v] (and (number? v) (>= v 0) (<= v 5000)))}})

(defn ledger-view [ctx]
  (let [w      (:world ctx)
        totals (:totals ctx)
        tax    (or (get-in w [:cfg/tax :bps]) 500)
        eu     (or (get totals :eu) 0)
        us     (or (get totals :us) 0)]
    [:main {:id "ledger-app"}
     [:h1 "Enchant Zero-JS Ledger"]
     [:div {:id "status-bar"}
      (str "tx=" (:tx ctx) " live=" (:latest-tx ctx)
           " online=" (:connected? ctx) " pending=" (:pending ctx))]
     [:label "Tax (bps): "
      [:input {:id "tax-input" :data-ec-lens "tax-bps" :value (str tax)}]]
     [:input {:id "as-of-slider" :type "range" :data-ev-input "as-of"
              :min "1" :max (str (max 1 (:latest-tx ctx)))
              :value (str (:tx ctx))}]
     [:ul {:id "totals"}
      [:li {:key "eu" :data-key "eu"} (str "EU: " eu)]
      [:li {:key "us" :data-key "us"} (str "US: " us)]]]))

;; Shared pure-Enchant client module shipped verbatim to `enchant-browser.wasm`!
(def ledger-client-src
  "(ns app.ledger-client
     (:require [ui.render.web.browser :as br]))
   (defn ledger-view [ctx]
     (let [w      (:world ctx)
           totals (:totals ctx)
           tax    (or (get-in w [:cfg/tax :bps]) 500)
           eu     (or (get totals :eu) 0)
           us     (or (get totals :us) 0)]
       [:main {:id \"ledger-app\"}
        [:h1 \"Enchant Zero-JS Ledger\"]
        [:div {:id \"status-bar\"}
         (str \"tx=\" (:tx ctx) \" live=\" (:latest-tx ctx)
              \" online=\" (:connected? ctx) \" pending=\" (:pending ctx))]
        [:label \"Tax (bps): \"
         [:input {:id \"tax-input\" :data-ec-lens \"tax-bps\" :value (str tax)}]]
        [:input {:id \"as-of-slider\" :type \"range\" :data-ev-input \"as-of\"
                 :min \"1\" :max (str (max 1 (:latest-tx ctx)))
                 :value (str (:tx ctx))}]
        [:ul {:id \"totals\"}
         [:li {:key \"eu\" :data-key \"eu\"} (str \"EU: \" eu)]
         [:li {:key \"us\" :data-key \"us\"} (str \"US: \" us)]]]))
   (br/boot!
     {:storage-key \"showcase-01-ledger\"
      :dbsp-plan [{:op :filter    :pred (fn [r] (> (:amt r) 0))}
                  {:op :group-sum :group-fn :region :val-fn :amt}]
      :lenses {\"tax-bps\" {:entity :cfg/tax :attr :bps :default 500 :int? true
                            :valid? (fn [v] (and (number? v) (>= v 0) (<= v 5000)))}}
      :view ledger-view
      :on-event (fn [_kind term _val _st]
                  (if (= term \"add-eu-250\")
                    {:datoms [[:add :ord/eu-offline :row {:id :ord/eu-offline :region :eu :amt 250}]]}
                    {}))})")

;; 0. Verify pure keyed Hiccup tree diff (`ui.render.engine.diff`) emits minimal ops!
(let [t1 [:ul [:li {:key "eu"} "EU: 100"] [:li {:key "us"} "US: 0"]]
      t2 [:ul [:li {:key "eu"} "EU: 400"] [:li {:key "us"} "US: 400"]]
      ops (diff/diff t1 t2)]
  (ec.dev.check.test/assert-eq! "ui.render.engine.diff emits exactly 2 minimal text ops" (count ops) 2)
  (ec.dev.check.test/assert-eq! "first op updates EU text" (first ops) [:text [0] "EU: 400"]))

;; 1. Mount unified Zero-JS `ui.render` backed by durable `ec.data.store`!
(let [t0        (ec.lang.time/monotonic :nanosecond)
      store-dir (str "/tmp/ec_showcase01_ledger_" t0)
      srv       (app/mount!
                  {:title       "Enchant Zero-JS Ledger"
                   :store-dir   store-dir
                   :seed-datoms [[:add :cfg/tax :bps 500]
                                 [:add :ord/1 :row {:id :ord/1 :region :eu :amt 100}]]
                   :dbsp-plan   ledger-dbsp-plan
                   :lenses      ledger-lenses
                   :view        ledger-view
                   :client-src  ledger-client-src})]
  (do
    ;; 1a. Verify instant SSR HTML + WASM asset + pure-Enchant app bundle!
    (let [ssr  (ec.http/request {:method "GET" :url (str (:url srv) "/")})
          wasm (ec.http/request {:method "GET" :url (str (:url srv) "/__ec/enchant-browser.wasm")})
          abi  (ec.http/request {:method "GET" :url (str (:url srv) "/__ec/wasm_abi.js")})
          code (ec.http/request {:method "GET" :url (str (:url srv) "/__ec/app.ec")})]
      (ec.dev.check.test/assert-eq! "SSR GET / HTTP 200" (:status ssr) 200)
      (ec.dev.check.test/assert-eq! "SSR contains initial EU rollup" (ec.str/contains? (:body ssr) "EU: 100") true)
      (ec.dev.check.test/assert-eq! "SSR references enchant-browser.wasm (zero client.js!)"
                     (ec.str/contains? (:body ssr) "/__ec/enchant-browser.wasm") true)
      (ec.dev.check.test/assert-eq! "GET /__ec/enchant-browser.wasm HTTP 200" (:status wasm) 200)
      (ec.dev.check.test/assert-eq! "GET /__ec/wasm_abi.js HTTP 200" (:status abi) 200)
      (ec.dev.check.test/assert-eq! "GET /__ec/app.ec HTTP 200" (:status code) 200))

    ;; 1b. Run a REAL `enchant-browser.wasm` client in Node WebAssembly against
    ;;     this live server (offline edit -> lens reject -> concurrent server tx
    ;;     -> binary ETF WS reconnect -> convergence -> local WASM as-of!)
    (let [port (:port srv)
          js-harness
          (str
            "const fs=require('fs'), http=require('http'), net=require('net'), crypto=require('crypto');"
            "const fetchBuf=(p)=>new Promise((res,rej)=>http.get('http://127.0.0.1:" port "'+p,r=>{const cs=[];r.on('data',c=>cs.push(c));r.on('end',()=>res(Buffer.concat(cs)));}).on('error',rej));"
            "function wsFrame(op,buf){const len=buf.length;const h=[0x80|op];if(len<126)h.push(0x80|len);else{h.push(0x80|126,(len>>8)&255,len&255);}const m=[1,2,3,4];h.push(...m);const o=Buffer.alloc(len);for(let i=0;i<len;i++)o[i]=buf[i]^m[i&3];return Buffer.concat([Buffer.from(h),o]);}"
            "function connectWs(){return new Promise((res,rej)=>{const s=net.connect(" port ",'127.0.0.1',()=>{s.write('GET /__ec/ws HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\nUpgrade: websocket\\r\\nConnection: Upgrade\\r\\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\\r\\nSec-WebSocket-Version: 13\\r\\n\\r\\n');});let buf=Buffer.alloc(0),up=false,onBin=null;"
            "s.on('data',d=>{buf=Buffer.concat([buf,d]);if(!up){const i=buf.indexOf('\\r\\n\\r\\n');if(i>=0){up=true;buf=buf.slice(i+4);res({send:(b)=>s.write(wsFrame(2,b)),close:()=>{onBin=null;s.destroy();},setOnBin:(f)=>{onBin=f;flush();}});}}if(up)flush();});"
            "function flush(){while(buf.length>=2){let l=buf[1]&127,o=2;if(l===126){if(buf.length<4)break;l=buf.readUInt16BE(2);o=4;}if(buf.length<o+l)break;const pl=buf.slice(o,o+l);buf=buf.slice(o+l);if(onBin)onBin(pl);}}"
            "s.on('error',rej);});}"
            "(async()=>{setTimeout(()=>{console.log('TIMEOUT');process.exit(2);},4000);const [wb,ab]=await Promise.all([fetchBuf('/__ec/enchant-browser.wasm'),fetchBuf('/__ec/app.ec')]);"
            "const dec=new TextDecoder(),enc=new TextEncoder();let mem,ex,ws=null;const domOps=[],st=new Map();"
            "const gs=(p,l)=>dec.decode(new Uint8Array(mem.buffer,p,l));"
            "const wb2=(u,f)=>{const p=ex.ec_alloc(u.length);new Uint8Array(mem.buffer,p,u.length).set(u);try{return f(p,u.length);}finally{ex.ec_free(p,u.length);}};"
            "const {instance}=await WebAssembly.instantiate(wb,{env:{"
            "ec_dom_op(op,idx,pp,pl,ap,al,bp,bl){domOps.push([op,gs(pp,pl),gs(ap,al)]);},"
            "ec_ws_send_bin(p,l){const u=Buffer.from(new Uint8Array(mem.buffer,p,l));if(ws)ws.send(u);},"
            "ec_storage_put(kp,kl,vp,vl){st.set(gs(kp,kl),new Uint8Array(mem.buffer,vp,vl).slice());},"
            "ec_storage_get(kp,kl,op,cap){const v=st.get(gs(kp,kl));if(!v)return -1;if(v.length>cap)return v.length;new Uint8Array(mem.buffer,op,v.length).set(v);return v.length;},"
            "ec_now_ms(){return performance.now();},ec_log(p,l){console.log('WASM_LOG:',gs(p,l));}}});"
            "ex=instance.exports;mem=ex.memory;"
            "if(wb2(ab,(p,l)=>ex.ec_boot_source(p,l))!==0)throw new Error(gs(ex.ec_res_ptr(),ex.ec_res_len()));"
            "const evalEc=(s)=>{if(wb2(enc.encode(s),(p,l)=>ex.ec_eval(p,l))!==0)throw new Error(gs(ex.ec_res_ptr(),ex.ec_res_len()));return gs(ex.ec_res_ptr(),ex.ec_res_len());};"
            "const fire=(k,t,v)=>wb2(enc.encode(k),(kp,kl)=>wb2(enc.encode(t),(tp,tl)=>wb2(enc.encode(v),(vp,vl)=>ex.ec_on_dom_event(kp,kl,tp,tl,vp,vl))));"
            "let syncedP, syncedRes; const waitSync=()=>new Promise(r=>{syncedRes=r;});"
            "ws=await connectWs(); ws.setOnBin((b)=>{wb2(b,(p,l)=>ex.ec_on_ws_bin(p,l)); if(syncedRes){const f=syncedRes;syncedRes=null;f();}});"
            "syncedP=waitSync(); ex.ec_on_ws_state(1); await syncedP;"
            "const afterInit=evalEc('(ui.render.web.browser/inspect-state)');"
            ;; Go OFFLINE!
            "ws.close(); ws=null; ex.ec_on_ws_state(0);"
            "fire('putback','tax-bps','99999');"
            "const badSt=evalEc('(:status (ui.render.web.browser/inspect-state))');"
            "fire('putback','tax-bps','750');"
            "fire('click','add-eu-250','');"
            "const offSt=evalEc('[(get (:totals (ui.render.web.browser/inspect-state)) :eu) (get-in (:world (ui.render.web.browser/inspect-state)) [:cfg/tax :bps]) (:pending (ui.render.web.browser/inspect-state))]');"
            ;; Trigger concurrent server commit from Tab B via binary WS!
            "const wsB=await connectWs(); wsB.setOnBin(()=>{});"
            "const tabBPay=evalEc('(ec.io.crypto/b64-encode (ec.data.bytes/term-encode {:op :client-sync :since-tx 1 :datoms [[:add :ord/us-b :row {:id :ord/us-b :region :us :amt 400}] [:add :ord/eu-b :row {:id :ord/eu-b :region :eu :amt 50}]]}))');"
            "wsB.send(Buffer.from(tabBPay,'base64')); await new Promise(r=>setTimeout(r,60)); wsB.close();"
            ;; Tab A RECONNECTS -> streams binary ETF offline outbox -> converges!
            "ws=await connectWs(); ws.setOnBin((b)=>{wb2(b,(p,l)=>ex.ec_on_ws_bin(p,l)); if(syncedRes && evalEc('(:pending (ui.render.web.browser/inspect-state))')==='0'){const f=syncedRes;syncedRes=null;f();}});"
            "syncedP=waitSync(); ex.ec_on_ws_state(1); await syncedP;"
            "const convSt=evalEc('[(get (:totals (ui.render.web.browser/inspect-state)) :eu) (get (:totals (ui.render.web.browser/inspect-state)) :us) (get-in (:world (ui.render.web.browser/inspect-state)) [:cfg/tax :bps]) (:pending (ui.render.web.browser/inspect-state))]');"
            ;; Local WASM as-of time-travel (0 server requests!)
            "fire('input','as-of','1');"
            "const pastSt=evalEc('[(get (:totals (ui.render.web.browser/inspect-state)) :eu) (get-in (:world (ui.render.web.browser/inspect-state)) [:cfg/tax :bps])]');"
            "ws.close();"
            "console.log(JSON.stringify({badSt,offSt,convSt,pastSt,domOpsCount:domOps.length,walSaved:st.size,full:evalEc('(ui.render.web.browser/inspect-state)')}));process.exit(0);"
            "})().catch(e=>{console.log(String(e && e.stack || e));process.exit(1);});")
          cmd-res (ec.sys/cmd "node" ["-e" js-harness])
          out-s   (first cmd-res)
          exit-c  (second cmd-res)
          _       (when (not= exit-c 0) (println "NODE OUTPUT:" out-s "EXIT:" exit-c))
          parsed  (if (= exit-c 0) (ec.data.codec.json/decode out-s) {})]
      (ec.dev.check.test/assert-eq! "Real WASM browser harness exited 0" exit-c 0)
      (ec.dev.check.test/assert-eq! "WASM rejected invalid tax=99999 locally offline"
                     (ec.str/contains? (get parsed "badSt") "invariant-violation") true)
      (ec.dev.check.test/assert-eq! "WASM offline local EU=350, tax=750, pending=2"
                     (get parsed "offSt") "[350 750 2]")
      (ec.dev.check.test/assert-eq! "WASM + Server converged to EU=400, US=400, tax=750, pending=0!"
                     (get parsed "convSt") "[400 400 750 0]")
      (ec.dev.check.test/assert-eq! "WASM local as-of tx=1 time-traveled to EU=100, tax=500 (0 server hits!)"
                     (get parsed "pastSt") "[100 500]")
      (ec.dev.check.test/assert-eq! "WASM persisted offline WAL to ec.storage" (> (get parsed "walSaved") 0) true)
      (ec.dev.check.test/assert-eq! "WASM emitted minimal DOM ops directly via ec_dom_op" (> (get parsed "domOpsCount") 3) true))

    ;; Verify Server converged identically to WASM Tab A!
    (let [snap (app/snapshot srv)]
      (ec.dev.check.test/assert-eq! "Server EU total == 400" (get (:totals snap) :eu) 400)
      (ec.dev.check.test/assert-eq! "Server US total == 400" (get (:totals snap) :us) 400)
      (ec.dev.check.test/assert-eq! "Server tax-bps == 750" (get-in (:world snap) [:cfg/tax :bps]) 750))

    ;; 1c. Stackless WS Scale Check: 200 concurrent real RFC 6455 binary WS clients
    ;;     (0 OS threads per socket!) receiving one live server ETF broadcast!
    (let [n-clients 200
          cids      (mapv (fn [_] (ec.ws/connect "127.0.0.1" (:port srv) "/__ec/ws"))
                          (range n-clients))
          _         (doseq [cid cids] (ec.ws/client-recv cid 2000))
          _         (ec.runtime.process/sleep 20)
          ws-st     (ec.ws/stats)
          _         (app/transact! srv [[:add :ord/burst :row {:id :ord/burst :region :eu :amt 100}]])
          got       (reduce (fn [acc cid]
                              (let [r (ec.ws/client-recv cid 2000)]
                                (if (and (vector? r) (= (first r) :binary))
                                  (+ acc 1)
                                  acc)))
                            0
                            cids)]
      (doseq [cid cids] (ec.ws/client-close! cid))
      (ec.dev.check.test/assert-eq! "Stackless WS reactor uses 0 OS threads per socket" (:os-threads-per-socket ws-st) 0)
      (ec.dev.check.test/assert-eq! "Stackless WS reactor active >= 200 sockets" (>= (:active-sockets ws-st) n-clients) true)
      (ec.dev.check.test/assert-eq! "All 200 binary WS clients received live ETF broadcast!" got n-clients))

    (app/stop! srv)

    ;; 1d. Durable `ec.data.store` persistence across server restart!
    (let [re     (img/open-store-image store-dir)
          dt-ms  (/ (- (ec.lang.time/monotonic :nanosecond) t0) 1000000.0)]
      (try
        (ec.dev.check.test/assert-eq! "Persisted tax-bps == 750 after restart" (get-in (img/current-world re) [:cfg/tax :bps]) 750)
        (ec.dev.check.test/assert-eq! "Persisted historical as-of tx 1 tax-bps == 500" (get-in (img/as-of re 1) [:cfg/tax :bps]) 500)
        (println (str "[SHOWCASE 1 — ZERO-JS LOCAL-FIRST LEDGER] PASS in " dt-ms
                      " ms | real enchant-browser.wasm (0 client.js!) + offline putback + binary ETF WS convergence + local WASM as-of + 200 stackless WS fibers (0 OS threads/socket!) + durable ec.data.store!"))
        (finally
          (img/close-image! re))))))
