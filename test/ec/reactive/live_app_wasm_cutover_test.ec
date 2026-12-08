(ns test.ec.reactive.live-app-wasm-cutover-test
  (:require [live.app      :as live-app]
            [ec.ui.app     :as ui-app]
            [ec.ui.client  :as ui-client]
            [ec.workbench  :as wb]))

;; ============================================================================
;; Phase 3 Ecosystem Cutover Verification (100% Pure Enchant, 0 `client.js`!):
;;   1. Classic `live.app/serve` (routes, principal, worlds, intents, :assign,
;;      :around, :devtools) cut over to Zero-JS `enchant-browser.wasm` + binary
;;      ETF WS + keyed `ec.ui.diff` minimal patches — verified in REAL Chromium CDP!
;;   2. Unmodified Loom-style `:shell` (`<div id="live-root">` + `/client.js` +
;;      `Live.connect(...)`) transparently boots `enchant-browser.wasm` in Chromium!
;;   3. Native / Android / CLI `ec.ui.client` sync peer exchanging binary ETF
;;      datom deltas & closed intents with `ec.ui.app`!
;; ============================================================================

;; ── 1. Classic `live.app/serve` -> Real Headless Chromium CDP Verification ──
(let [orders   (atom [{:id "o1" :label "Alpha" :approved false}
                      {:id "o2" :label "Beta"  :approved false}])
      around-n (atom 0)
      desk-view
      (fn [{:keys [locals me worlds]}]
        (let [tab  (or (:tab locals) "all")
              rows (or (:orders worlds) [])]
          [:main {:id "desk-root"}
           [:h1 (str "Desk (" me ")")]
           [:p {:id "active-tab"} (str "tab=" tab)]
           [:button {:id "btn-risk" :on-click [:assign :tab "risk"]} "Risk Tab"]
           [:button {:id "btn-approve" :on-click [:intent :orders/approve {:id "o1"}]} "Approve Alpha"]
           [:a {:id "go-item" :href "/item/99" :data-ev-navigate "/item/99"} "Item 99"]
           [:ul {:id "order-list"}
            (mapv (fn [r]
                    [:li {:key (:id r) :id (str "ord-" (:id r))}
                     (str (:label r) ":" (if (:approved r) "APPROVED" "OPEN"))])
                  rows)]]))
      item-view
      (fn [{:keys [params]}]
        [:main {:id "item-root"}
         [:h1 (str "Item " (get params "id"))]
         [:p {:id "item-id"} (str "item=" (get params "id"))]])
      srv
      (live-app/serve
        {:title     "Classic Live.App Cutover"
         :home      "/desk"
         :principal (fn [_conn] "trader-alice")
         :worlds    (fn [_me _params] {:orders @orders})
         :routes    [["/desk" desk-view]
                     ["/item/:id" item-view]]
         :intents   {:orders/approve
                     (fn [_ctx payload me]
                       (let [tid (or (:id payload) (get payload "id"))]
                         (swap! orders
                                (fn [xs]
                                  (mapv (fn [r]
                                          (if (= (:id r) tid) (assoc r :approved true) r))
                                        xs)))
                         {:ok true :by me}))}}
        {:port     0
         :ip       (tuple 127 0 0 1)
         :devtools {:authorize (fn [_] true)}
         :around   (fn [h conn] (swap! around-n inc) (h conn))})]
  (try
    (let [base   (:url srv)
          r-ssr  (ec.http/request {:method "GET" :url (str base "/")})
          r-js   (ec.http/request {:method "GET" :url (str base "/client.js")})
          r-dev  (ec.http/request {:method "GET" :url (str base "/__enchant")})
          dev-m  (ec.json/decode (:body r-dev))]
      (wb/assert-eq! "live.app SSR 200 with enchant-browser.wasm"
                     [(:status r-ssr) (ec.str/contains? (:body r-ssr) "enchant-browser.wasm")]
                     [200 true])
      (wb/assert-eq! "/client.js serves fixed WASM ABI trampoline (0 legacy client.js!)"
                     (ec.str/contains? (:body r-js) "ec_on_dom_event")
                     true)
      (wb/assert-eq! "/__enchant reports binary-etf WASM transport"
                     (get dev-m "transport") "binary-etf")
      (wb/assert-eq! ":around middleware ran on requests" (> @around-n 0) true)

      ;; Real Headless Chromium CDP test against classic `live.app/serve`!
      (let [cdp-js
            (str
              "const {spawn}=require('child_process');"
              "const chrome=spawn('chromium',['--headless=new','--no-sandbox','--disable-gpu','--remote-debugging-port=19226','about:blank'],{stdio:'ignore'});"
              "(async()=>{"
              "let wsUrl; for(let i=0;i<40;i++){try{const r=await fetch('http://127.0.0.1:19226/json/list');const a=await r.json();const t=a.find(x=>x.type==='page');if(t){wsUrl=t.webSocketDebuggerUrl;break;}}catch(_){} await new Promise(r=>setTimeout(r,100));}"
              "const ws=new WebSocket(wsUrl); await new Promise(r=>ws.onopen=r);"
              "let id=1; const send=(m,p={})=>new Promise((res,rej)=>{const my=id++; const h=(e)=>{const d=JSON.parse(e.data);if(d.id===my){ws.removeEventListener('message',h);if(d.error)rej(d.error);else res(d.result);}}; ws.addEventListener('message',h); ws.send(JSON.stringify({id:my,method:m,params:p}));});"
              "const errs=[]; ws.addEventListener('message',e=>{const d=JSON.parse(e.data);if(d.method==='Runtime.exceptionThrown')errs.push(d.params.exceptionDetails.text);});"
              "await send('Page.enable'); await send('Runtime.enable');"
              "await send('Page.navigate',{url:" (ec.json/encode base) "});"
              "const ev=async(expr)=>{const r=await send('Runtime.evaluate',{expression:expr,returnByValue:true});return r.result.value;};"
              "for(let i=0;i<60;i++){if(await ev('!!(window.__EC_WASM__ && document.documentElement.getAttribute(\"data-live\")===\"1\")')===true)break; await new Promise(r=>setTimeout(r,50));}"
              "const initTab=await ev('document.getElementById(\"active-tab\").textContent');"
              "const initOrd=await ev('document.getElementById(\"ord-o1\").textContent');"
              ""
              "await ev('document.getElementById(\"btn-risk\").click()');"
              "for(let i=0;i<40;i++){if(await ev('document.getElementById(\"active-tab\").textContent')==='tab=risk')break; await new Promise(r=>setTimeout(r,30));}"
              "const afterTab=await ev('document.getElementById(\"active-tab\").textContent');"
              "const patchOps1=await ev('window.__EC_WASM__.evalEc(\"(:last-ops (ec.ui.browser/inspect-state))\")');"
              ""
              "await ev('document.getElementById(\"btn-approve\").click()');"
              "for(let i=0;i<40;i++){if(await ev('document.getElementById(\"ord-o1\").textContent')==='Alpha:APPROVED')break; await new Promise(r=>setTimeout(r,30));}"
              "const afterOrd=await ev('document.getElementById(\"ord-o1\").textContent');"
              ""
              "await ev('document.getElementById(\"go-item\").click()');"
              "for(let i=0;i<40;i++){if(await ev('document.getElementById(\"item-id\")?.textContent')==='item=99')break; await new Promise(r=>setTimeout(r,30));}"
              "const afterItem=await ev('({txt:document.getElementById(\"item-id\")?.textContent, path:location.pathname})');"
              "chrome.kill(); console.log(JSON.stringify({initTab,initOrd,afterTab,patchOps1,afterOrd,afterItem,errs})); process.exit(0);"
              "})().catch(e=>{chrome.kill();console.log(String(e));process.exit(1);});")
            res (ec.sys/cmd "node" ["-e" cdp-js])
            out (ec.str/trim (first res))
            ec  (second res)]
        (when (not= ec 0) (println "CDP STDERR:" out))
        (wb/assert-eq! "Chromium CDP on classic live.app exited 0" ec 0)
        (let [m (ec.json/decode out)]
          (wb/assert-eq! "Initial SSR tab=all & Alpha:OPEN" [(get m "initTab") (get m "initOrd")] ["tab=all" "Alpha:OPEN"])
          (wb/assert-eq! "[:assign :tab risk] patched DOM via binary ETF" (get m "afterTab") "tab=risk")
          (wb/assert-eq! "Minimal keyed patch emitted 1 op (NOT full HTML!)" (get m "patchOps1") "1")
          (wb/assert-eq! "[:intent :orders/approve] updated Alpha:APPROVED" (get m "afterOrd") "Alpha:APPROVED")
          (wb/assert-eq! "Route navigate switched to /item/99" (get (get m "afterItem") "txt") "item=99")
          (wb/assert-eq! "Zero Chromium console errors" (count (get m "errs")) 0)
          (println "[live_app_wasm_cutover_test] CHROMIUM LIVE.APP PASS:" out))))
    (finally
      (live-app/stop! srv))))

;; ── 2. Unmodified Loom-Style `:shell` (`#live-root` + `/client.js` + `Live.connect`) ──
(let [loom-srv
      (live-app/serve
        {:title  "Loom Shell Cutover"
         :home   "/"
         :routes [["/" (fn [{:keys [locals]}]
                         [:section {:id "loom-box"}
                          [:p {:id "loom-cnt"} (str "n=" (or (:n locals) 0))]
                          [:button {:id "loom-inc" :on-click [:assign :n 7]} "+7"]])]]
         :shell  (fn [title body-html style-html]
                   (str "<!doctype html><html><head><title>" title "</title>" style-html "</head>"
                        "<body><div id=\"live-root\">" body-html "</div>"
                        "<script src=\"/client.js\"></script>"
                        "<script>Live.connect({url:'ws://'+location.host+'/ws',root:document.getElementById('live-root')})</script>"
                        "</body></html>"))}
        {:port 0 :ip (tuple 127 0 0 1)})]
  (try
    (let [cdp-js
          (str
            "const {spawn}=require('child_process');"
            "const chrome=spawn('chromium',['--headless=new','--no-sandbox','--disable-gpu','--remote-debugging-port=19227','about:blank'],{stdio:'ignore'});"
            "(async()=>{"
            "let wsUrl; for(let i=0;i<40;i++){try{const r=await fetch('http://127.0.0.1:19227/json/list');const a=await r.json();const t=a.find(x=>x.type==='page');if(t){wsUrl=t.webSocketDebuggerUrl;break;}}catch(_){} await new Promise(r=>setTimeout(r,100));}"
            "const ws=new WebSocket(wsUrl); await new Promise(r=>ws.onopen=r);"
            "let id=1; const send=(m,p={})=>new Promise((res,rej)=>{const my=id++; const h=(e)=>{const d=JSON.parse(e.data);if(d.id===my){ws.removeEventListener('message',h);if(d.error)rej(d.error);else res(d.result);}}; ws.addEventListener('message',h); ws.send(JSON.stringify({id:my,method:m,params:p}));});"
            "const errs=[]; ws.addEventListener('message',e=>{const d=JSON.parse(e.data);if(d.method==='Runtime.exceptionThrown')errs.push(d.params.exceptionDetails.text);});"
            "await send('Page.enable'); await send('Runtime.enable');"
            "await send('Page.navigate',{url:" (ec.json/encode (:url loom-srv)) "});"
            "const ev=async(expr)=>{const r=await send('Runtime.evaluate',{expression:expr,returnByValue:true});return r.result.value;};"
            "for(let i=0;i<60;i++){if(await ev('!!(window.__EC_WASM__ && document.documentElement.getAttribute(\"data-live\")===\"1\")')===true)break; await new Promise(r=>setTimeout(r,50));}"
            "await ev('document.getElementById(\"loom-inc\").click()');"
            "for(let i=0;i<40;i++){if(await ev('document.getElementById(\"loom-cnt\").textContent')==='n=7')break; await new Promise(r=>setTimeout(r,30));}"
            "const cnt=await ev('document.getElementById(\"loom-cnt\").textContent');"
            "chrome.kill(); console.log(JSON.stringify({cnt,errs})); process.exit(0);"
            "})().catch(e=>{chrome.kill();console.log(String(e));process.exit(1);});")
          res (ec.sys/cmd "node" ["-e" cdp-js])
          out (ec.str/trim (first res))
          ec  (second res)]
      (when (not= ec 0) (println "LOOM CDP ERR:" out))
      (wb/assert-eq! "Unmodified Loom shell booted WASM + patched in Chromium" ec 0)
      (let [m (ec.json/decode out)]
        (wb/assert-eq! "Loom shell button updated n=7 via binary ETF patch" (get m "cnt") "n=7")
        (wb/assert-eq! "Loom shell 0 JS errors" (count (get m "errs")) 0)
        (println "[live_app_wasm_cutover_test] LOOM SHELL WASM PASS:" out)))
    (finally
      (live-app/stop! loom-srv))))

;; ── 3. Native / Android / CLI `ec.ui.client` Sync Peer <-> `ec.ui.app` ──────
(let [app (ui-app/mount!
            {:title       "Native Peer Sync Hub"
             :seed-datoms [[:add :ord/0 :row {:id :ord/0 :group :eu :amt 100}]
                           [:add :cfg/lim :max 500]]
             :dbsp-plan   [{:op :group-sum :group-fn :group :val-fn :amt}]
             :intents     {:raise-max
                           (fn [w delta _me]
                             (let [c0 (or (get-in w [:cfg/lim :max]) 500)]
                               {:ok true :datoms [[:add :cfg/lim :max (+ c0 delta)]]}))}})]
  (try
    (let [peer (ui-client/connect! {:host      "127.0.0.1"
                                    :port      (:port app)
                                    :dbsp-plan [{:op :group-sum :group-fn :group :val-fn :amt}]})]
      (try
        (wb/assert-eq! "Native peer synced initial eu=100 over binary ETF"
                       (get (:totals (ui-client/snapshot peer)) :eu) 100)
        (ui-client/transact! peer [[:add :ord/1 :row {:id :ord/1 :group :eu :amt 400}]])
        (wb/assert-eq! "Server updated eu=500 from native peer commit"
                       (get (:totals (ui-app/snapshot app)) :eu) 500)
        (wb/assert-eq! "Native peer updated local DBSP eu=500"
                       (get (:totals (ui-client/snapshot peer)) :eu) 500)
        (ui-client/intent! peer :raise-max 250)
        (wb/assert-eq! "Native peer received closed intent commit max=750"
                       (get-in (:world (ui-client/snapshot peer)) [:cfg/lim :max]) 750)
        (wb/assert-eq! "Native peer local bitemporal as-of tx=1 had max=500"
                       (get-in (ui-client/as-of peer 1) [:cfg/lim :max]) 500)
        (println "[live_app_wasm_cutover_test] NATIVE/ANDROID SYNC PEER PASS:" (ui-client/snapshot peer))
        (finally
          (ui-client/close! peer))))
    (finally
      (ui-app/stop! app))))
