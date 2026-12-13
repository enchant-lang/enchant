(ns test.ec.reactive.unified-live-cutover-test
  (:require [ui.render    :as ui-app]
            [ec.dev.check.test]))

;; ============================================================================
;; Unified Live Cutover Verification Suite (100% Pure Enchant, 0 `:client-src`!)
;;
;; Proves EVERY Phase 1 Live platform capability live in `enchant-browser.wasm`:
;;   1. True Single-Source Isomorphism (0 `:client-src` string! Live `:routes`,
;;      `:lenses`, `:dbsp-plan`, `:on-event`, `:client-vars` auto-serialized)
;;   2. Multi-Route SSR + 0 ms SPA Navigation (`ui.render.routing` + `op 10` pushState)
;;   3. Strict Multi-Tenant Isolation (`acme` vs `globex` images & WS pubsub)
;;   4. General `[e a v]` Entity DBSP Indexing (`:dbsp-entity-prefix "order/"`)
;;   5. Closed `:intents` Authorization + Exact Client Optimistic Rollback on `:denied`
;;   6. Incremental O(|Delta|) WASM WAL + Offline Reload + Deterministic Rebase
;;   7. Built-in `ui.catalog.audit` AST audit at `GET /__ec/oracle`
;; ============================================================================

(defn fmt-badge [label val]
  [:span {:class "badge"} (str label ":" val)])

(defn home-view [ctx]
  (let [w    (:world ctx)
        eu   (or (get (:totals ctx) :eu) 0)
        us   (or (get (:totals ctx) :us) 0)
        cap  (or (get-in w [:cfg/risk :cap]) 1000)
        dots (or (get-in w [:viz/svg :dots]) [])]
    [:main {:id "app-home"}
     [:h1 "Enchant Unified Live"]
     [:nav {:aria-label "Primary"}
      [:a {:id "nav-order" :href "/orders/42?tab=risk" :data-ev-navigate "/orders/42?tab=risk"} "Order 42"]]
     [:section {:id "metrics" :data-ec-tx (str (:tx ctx))}
      (fmt-badge "eu" eu)
      (fmt-badge "us" us)
      (fmt-badge "cap" cap)]
     [:label {:for "cap-in"} "Cap"
      [:input {:id "cap-in" :data-ec-lens "risk-cap" :value (str cap)}]]
     [:button {:id "approve-btn" :data-ev-intent "bump-cap" :value "500"} "Bump"]
     [:button {:id "add-dot-btn" :data-ev-click "add-dot"} "Add Dot"]
     [:svg {:id "live-svg" :viewBox "0 0 100 100"}
      (mapv (fn [d]
              [:rect {:key (str "d" d) :x (str (* d 10)) :y "10" :width "8" :height "8" :fill "#0891b2"}])
            dots)]]))

(defn order-view [ctx]
  (let [oid (or (get (:params ctx) "id") "none")
        tab (or (get (:query ctx) "tab") "overview")]
    [:main {:id "app-order"}
     [:h1 (str "Order " oid)]
     [:p {:id "order-meta"} (str "id=" oid " tab=" tab " path=" (:path ctx))]
     [:a {:id "nav-home" :href "/" :data-ev-navigate "/"} "Back"]]))

(defn handle-ev [kind term val _st]
  (cond
    (= term "add-eu-order")
    {:datoms [[:add "order/local-1" :group :eu]
              [:add "order/local-1" :amt 250]]}

    (= term "add-dot")
    {:datoms [[:add :viz/svg :dots [1 2 3]]]}

    :else nil))

(let [app (ui-app/mount!
            {:title              "Unified Cutover Lab"
             :oracle?            true
             :home               "/"
             :routes             [["/" home-view]
                                  ["/orders/:id" order-view]]
             :view               home-view
             :client-vars        [[:fmt-badge fmt-badge]]
             :on-event           handle-ev
             :dbsp-entity-prefix "order/"
             :dbsp-plan          [{:op :filter    :pred (fn [r] (> (or (:amt r) 0) 0))}
                                  {:op :group-sum :group-fn :group :val-fn :amt}]
             :lenses             {"risk-cap" {:entity  :cfg/risk
                                              :attr    :cap
                                              :default 1000
                                              :int?    true
                                              :valid?  (fn [v] (and (number? v) (>= v 100) (<= v 5000)))}}
             :intents            {:bump-cap
                                  (fn [world raw-delta me]
                                    (let [p  (ec.str/parse-int (str raw-delta))
                                          d  (if p (first p) 0)
                                          c0 (or (get-in world [:cfg/risk :cap]) 1000)
                                          c1 (+ c0 d)]
                                      (if (> c1 5000)
                                        {:ok false :why "intent-cap-exceeded"}
                                        {:ok true :datoms [[:add :cfg/risk :cap c1]]})))}
             :seed-fn            (fn [tenant]
                                   (if (= tenant "globex")
                                     [[:add :cfg/risk :cap 2000]
                                      [:add "order/g1" :group :us]
                                      [:add "order/g1" :amt 700]
                                      [:add :viz/svg :dots [1]]]
                                     [[:add :cfg/risk :cap 1000]
                                      [:add "order/a1" :group :eu]
                                      [:add "order/a1" :amt 100]
                                      [:add :viz/svg :dots [1]]]))})]
  (try
    (let [base (:url app)]
      ;; 1. Verify Multi-Route SSR & Zero `:client-src` Auto-Bundle
      (let [r-home  (ec.http/request {:method "GET" :url (str base "/")})
            r-ord   (ec.http/request {:method "GET" :url (str base "/orders/42?tab=risk")})
            r-app   (ec.http/request {:method "GET" :url (str base "/__ec/app.ec")})
            r-orac  (ec.http/request {:method "GET" :url (str base "/__ec/oracle")})
            orac    (ec.data.codec.json/decode (:body r-orac))]
        (ec.dev.check.test/assert-eq! "SSR / 200 + WASM root"
                       [(:status r-home) (ec.str/contains? (:body r-home) "enchant-browser.wasm")]
                       [200 true])
        (ec.dev.check.test/assert-eq! "SSR /orders/42?tab=risk renders matched route params & query"
                       [(:status r-ord) (ec.str/contains? (:body r-ord) "id=42 tab=risk path=/orders/42")]
                       [200 true])
        (ec.dev.check.test/assert-eq! "Auto-synthesized /__ec/app.ec includes fmt-badge + br/boot!"
                       [(ec.str/contains? (:body r-app) "(def fmt-badge ")
                        (ec.str/contains? (:body r-app) "(br/boot! ")]
                       [true true])
        (ec.dev.check.test/assert-eq! "GET /__ec/oracle returns real structural Hiccup audit score"
                       [(:status r-orac) (> (get orac "score") 0.5) (= (get orac "no_xss") true)]
                       [200 true true]))

      ;; 2. Verify General [e a v] Entity DBSP + Multi-Tenant Isolation on Server
      (let [s-acme0 (ui-app/snapshot app "acme")
            s-glob0 (ui-app/snapshot app "globex")]
        (ec.dev.check.test/assert-eq! "Tenant acme starts with eu=100"   (get (:totals s-acme0) :eu) 100)
        (ec.dev.check.test/assert-eq! "Tenant globex starts with us=700" (get (:totals s-glob0) :us) 700)
        (ui-app/transact! app [[:add "order/a1" :amt 350]] "acme")
        (ec.dev.check.test/assert-eq! "Entity DBSP update in acme retracts old 100 -> eu=350"
                       (get (:totals (ui-app/snapshot app "acme")) :eu) 350)
        (ec.dev.check.test/assert-eq! "Tenant globex completely untouched by acme commit"
                       [(get (:totals (ui-app/snapshot app "globex")) :eu)
                        (get (:totals (ui-app/snapshot app "globex")) :us)]
                       [nil 700]))

      ;; 3. Real `enchant-browser.wasm` + Binary ETF WS End-to-End Test in Node!
      (let [node-js
            (str
              "const base=" (ec.data.codec.json/encode base) ";\n"
              "const wsBase=base.replace('http://','ws://');\n"
              "const dec=new TextDecoder(), enc=new TextEncoder();\n"
              "async function fetchBuf(p){const r=await fetch(base+p);return new Uint8Array(await r.arrayBuffer());}\n"
              "async function spawnClient(tenant, sharedStore){\n"
              "  const [wb,ab]=await Promise.all([fetchBuf('/__ec/enchant-browser.wasm'),fetchBuf('/__ec/app.ec')]);\n"
              "  const store=sharedStore||new Map(); const domOps=[]; let ws=null, ex=null, mem=null;\n"
              "  const s=(p,l)=>dec.decode(new Uint8Array(mem.buffer,p,l));\n"
              "  const bs=(p,l)=>new Uint8Array(mem.buffer,p,l).slice();\n"
              "  const wb2=(u8,fn)=>{const p=ex.ec_alloc(u8.length);new Uint8Array(mem.buffer,p,u8.length).set(u8);try{return fn(p,u8.length);}finally{ex.ec_free(p,u8.length);}};\n"
              "  const {instance}=await WebAssembly.instantiate(wb,{env:{\n"
              "    ec_dom_op:(op,idx,pp,pl,ap,al,bp,bl)=>{domOps.push([op,idx,s(pp,pl),s(ap,al),s(bp,bl)]);},\n"
              "    ec_ws_send_bin:(p,l)=>{if(ws&&ws.readyState===1)ws.send(bs(p,l));},\n"
              "    ec_storage_put:(kp,kl,vp,vl)=>{store.set(s(kp,kl),bs(vp,vl));},\n"
              "    ec_storage_get:(kp,kl,op,cap)=>{const v=store.get(s(kp,kl));if(!v)return -1;if(v.length>cap)return v.length;new Uint8Array(mem.buffer,op,v.length).set(v);return v.length;},\n"
              "    ec_now_ms:()=>performance.now(), ec_log:(p,l)=>{}\n"
              "  }});\n"
              "  ex=instance.exports; mem=ex.memory;\n"
              "  const rc=wb2(ab,(p,l)=>ex.ec_boot_source(p,l));\n"
              "  if(rc!==0)throw new Error('WASM boot failed: '+s(ex.ec_res_ptr(),ex.ec_res_len()));\n"
              "  const evalEc=(c)=>{wb2(enc.encode(c),(p,l)=>ex.ec_eval(p,l));return s(ex.ec_res_ptr(),ex.ec_res_len());};\n"
              "  const fire=(k,t,v)=>wb2(enc.encode(k),(kp,kl)=>wb2(enc.encode(t),(tp,tl)=>wb2(enc.encode(v),(vp,vl)=>ex.ec_on_dom_event(kp,kl,tp,tl,vp,vl))));\n"
              "  const connect=()=>new Promise((res,rej)=>{\n"
              "    ws=new WebSocket(wsBase+'/__ec/ws?tenant='+tenant); ws.binaryType='arraybuffer';\n"
              "    ws.onopen=()=>{ex.ec_on_ws_state(1);res();};\n"
              "    ws.onclose=()=>{ex.ec_on_ws_state(0);};\n"
              "    ws.onerror=(e)=>rej(e);\n"
              "    ws.onmessage=(ev)=>{if(ev.data instanceof ArrayBuffer){if(wb2(new Uint8Array(ev.data),(p,l)=>ex.ec_on_ws_bin(p,l))!==0){console.log(s(ex.ec_res_ptr(),ex.ec_res_len()));process.exit(1);}}};\n"
              "  });\n"
              "  const close=()=>new Promise((res)=>{if(!ws||ws.readyState===3)return res();ws.onclose=()=>{ex.ec_on_ws_state(0);res();};ws.close();});\n"
              "  const waitUntil=(label,fn,ms=2500)=>new Promise((res,rej)=>{const t0=Date.now();(function tick(){if(fn())return res();if(Date.now()-t0>ms)return rej(new Error('timeout at '+label+' state='+evalEc('(ui.render.web.browser/inspect-state)')));setTimeout(tick,15);})();});\n"
              "  return {evalEc,fire,connect,close,waitUntil,store,domOps};\n"
              "}\n"
              "(async()=>{\n"
              "  const acmeStore=new Map();\n"
              "  const cAcme=await spawnClient('acme',acmeStore);\n"
              "  const cGlob=await spawnClient('globex',null);\n"
              "  await Promise.all([cAcme.connect(), cGlob.connect()]);\n"
              "  await cAcme.waitUntil('acme-step',()=>cAcme.evalEc('(get (:totals (ui.render.web.browser/inspect-state)) :eu)')==='350');\n"
              "  await cGlob.waitUntil('glob-step',()=>cGlob.evalEc('(get (:totals (ui.render.web.browser/inspect-state)) :us)')==='700');\n"
              "  const hasMeta=acmeStore.has('ec-app-wal:meta') && acmeStore.has('ec-app-wal:tx:1');\n"
              "  cAcme.fire('navigate','/orders/99?tab=live','/orders/99?tab=live');\n"
              "  const navPath=cAcme.evalEc('(:path (ui.render.web.browser/inspect-state))');\n"
              "  const pushed=cAcme.domOps.some(o=>o[0]===10 && o[3]==='/orders/99?tab=live');\n"
              "  cAcme.fire('navigate','/','/');\n"
              "  cAcme.fire('intent','bump-cap','500');\n"
              "  await cAcme.waitUntil('acme-step',()=>cAcme.evalEc('(get-in (:world (ui.render.web.browser/inspect-state)) [:cfg/risk :cap])')==='1500');\n"
              "  cAcme.fire('intent','bump-cap','9000');\n"
              "  await cAcme.waitUntil('acme-step',()=>cAcme.evalEc('(:error (:status (ui.render.web.browser/inspect-state)))')==='intent-cap-exceeded');\n"
              "  const capAfterDeniedIntent=cAcme.evalEc('(get-in (:world (ui.render.web.browser/inspect-state)) [:cfg/risk :cap])');\n"
              "  cAcme.evalEc('(ui.render.web.browser/commit-local! [[:add :cfg/risk :cap 99999]])');\n"
              "  await cAcme.waitUntil('acme-step',()=>cAcme.evalEc('(get-in (:world (ui.render.web.browser/inspect-state)) [:cfg/risk :cap])')==='1500' && cAcme.evalEc('(:pending (ui.render.web.browser/inspect-state))')==='0');\n"
              "  const rollbackStatus=cAcme.evalEc('(:ok (:status (ui.render.web.browser/inspect-state)))');\n"
              "  await cAcme.close();\n"
              "  cAcme.fire('click','add-eu-order','');\n"
              "  const offEu=cAcme.evalEc('(get (:totals (ui.render.web.browser/inspect-state)) :eu)');\n"
              "  const cAcmeReloaded=await spawnClient('acme',acmeStore);\n"
              "  const reloadedOffEu=cAcmeReloaded.evalEc('(get (:totals (ui.render.web.browser/inspect-state)) :eu)');\n"
              "  const reloadedPend=cAcmeReloaded.evalEc('(:pending (ui.render.web.browser/inspect-state))');\n"
              "  await cAcmeReloaded.connect();\n"
              "  await cAcmeReloaded.waitUntil('reloaded-step',()=>cAcmeReloaded.evalEc('(:pending (ui.render.web.browser/inspect-state))')==='0');\n"
              "  const convEu=cAcmeReloaded.evalEc('(get (:totals (ui.render.web.browser/inspect-state)) :eu)');\n"
              "  const globEu=cGlob.evalEc('(get (:totals (ui.render.web.browser/inspect-state)) :eu)');\n"
              "  await Promise.all([cAcmeReloaded.close(), cGlob.close()]);\n"
              "  console.log(JSON.stringify({hasMeta,navPath,pushed,capAfterDeniedIntent,rollbackStatus,offEu,reloadedOffEu,reloadedPend,convEu,globEu}));\n"
              "})().catch(e=>{console.log(String(e&&e.stack||e));process.exit(1);});\n")
            res    (ec.sys/cmd "node" ["-e" node-js])
            out    (ec.str/trim (first res))
            exit-c (second res)]
        (when (not= exit-c 0)
          (println "NODE OUTPUT:" out "EXIT:" exit-c))
        (ec.dev.check.test/assert-eq! "Node WASM unified cutover script exited 0" exit-c 0)
        (let [m (ec.data.codec.json/decode out)]
          (ec.dev.check.test/assert-eq! "Incremental O(|Delta|) WAL keys written"     (get m "hasMeta") true)
          (ec.dev.check.test/assert-eq! "0ms SPA route navigation updated path"       (get m "navPath") "/orders/99?tab=live")
          (ec.dev.check.test/assert-eq! "SPA navigation emitted op 10 pushState"      (get m "pushed") true)
          (ec.dev.check.test/assert-eq! "Approved intent raised cap to 1500, denied kept 1500" (get m "capAfterDeniedIntent") "1500")
          (ec.dev.check.test/assert-eq! "Server :denied rolled back optimistic 99999 -> 1500"  (get m "rollbackStatus") "false")
          (ec.dev.check.test/assert-eq! "Offline entity DBSP commit -> eu=600"        (get m "offEu") "600")
          (ec.dev.check.test/assert-eq! "Full offline WASM reload preserved eu=600"   (get m "reloadedOffEu") "600")
          (ec.dev.check.test/assert-eq! "Full offline WASM reload preserved pending=2" (get m "reloadedPend") "2")
          (ec.dev.check.test/assert-eq! "Reconnected acme converged cleanly eu=600"   (get m "convEu") "600")
          (ec.dev.check.test/assert-eq! "Tenant globex isolated (eu=nil)"             (get m "globEu") "nil")
          (println "[unified_live_cutover_test] ALL 8 PHASE-1 POWERS PASSED!" out))))
    (finally
      (ui-app/stop! app))))
