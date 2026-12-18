(ns browser.page
  (:require [browser.port :as port] [ec.data.json :as json]))

(defn cdp! [page method params]
  (port/request (:port page) {"op" "cdp" "sessionId" (:session page)
                             "method" method "params" params}))

(defn open!
  "Opt-in isolated native page. :launch is the browser.port launch map;
   :executable names its helper, :width/:height set the content viewport.
   The caller owns the returned page and must close it in finally."
  [opts]
  (let [p (if (:executable opts) (port/open (:executable opts)) (port/open))]
    (try
      (port/request p (assoc (:launch opts) "op" "launch"))
      (let [target (port/request p {"op" "cdp" "method" "Target.createTarget" "params" {"url" "about:blank"}})
            attached (port/request p {"op" "cdp" "method" "Target.attachToTarget"
                                     "params" {"targetId" (get target "targetId") "flatten" true}})
            page {:port p :session (get attached "sessionId")
                  :target (get target "targetId")
                  :width (or (:width opts) 1440) :height (or (:height opts) 900)
                  :mobile? (boolean (:mobile? opts))
                  :device-scale-factor (or (:device-scale-factor opts) 1)
                  :started (ec.core.time/monotonic-time :millisecond) :gestures (atom [])
                  :pointer (atom {"x" 0 "y" 0})}]
        (cdp! page "Page.enable" {})
        (cdp! page "Emulation.setDeviceMetricsOverride"
              {"width" (:width page) "height" (:height page)
               "deviceScaleFactor" (:device-scale-factor page)
               "mobile" (:mobile? page)})
        (when (or (:has-touch? opts) (:mobile? opts))
          (cdp! page "Emulation.setTouchEmulationEnabled" {"enabled" true "maxTouchPoints" 5}))
        (when-let [scheme (:color-scheme opts)]
          (cdp! page "Emulation.setEmulatedMedia"
                {"features" [{"name" "prefers-color-scheme" "value" (name scheme)}]}))
        (assoc page :evaluate! (fn [script] (evaluate! page script))))
      (catch error (port/close p) (throw error)))))

(defn close!
  "Close the created target before stopping the browser so Chromium flushes
   its persistent profile (.bl-saved) cleanly instead of stalling on Browser.close."
  [page]
  (when-let [tid (:target page)]
    (try
      (port/request (:port page) {"op" "cdp" "method" "Target.closeTarget" "params" {"targetId" tid}} 3000)
      (catch _ nil)))
  (port/close (:port page)))

(defn record!
  "Stream native compositor frames to an MP4 independently of screenshots and
   scenario steps. The helper owns encoding; waits retain real elapsed time.
   Foregrounds and paints a newly sized viewport before asking for frames;
   its screenshot is discarded, never substituted for a recorder frame."
  [page path opts]
  (let [paint? (get opts :paint-before-record? true)]
  (when (and (contains? opts :paint-before-record?)
             (not (contains? #{true false} (:paint-before-record? opts))))
    (throw (ex-info "paint-before-record? must be boolean" {})))
  (when paint?
    (cdp! page "Page.bringToFront" {})
    (evaluate! page "new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(()=>resolve(true))))")
    (cdp! page "Page.captureScreenshot"
      {"format" "jpeg" "quality" 1 "fromSurface" true "captureBeyondViewport" false}))
  (let [supplied? (contains? opts :record-preset) preset (:record-preset opts)
        result (port/request (:port page)
                 (cond-> {"op" "record-start" "targetId" (:target page)
                          "width" (:width page) "height" (:height page)
                          "path" (Path/expand path) "fps" (or (:fps opts) 30)
                          "ffmpeg" (or (:ffmpeg opts) (System/find_executable "ffmpeg"))}
                   supplied? (assoc "preset" preset)))]
    (when (and supplied? (not= preset (get result "encoderPreset")))
      (try (port/request (:port page) {"op" "record-stop"}) (catch _ nil))
      (throw (ex-info "Native recorder did not confirm the requested encoder preset" {})))
    (assoc result "paintBeforeRecord" paint?))))
(defn recording [page] (port/request (:port page) {"op" "record-info"}))
(defn stop-recording! [page] (port/request (:port page) {"op" "record-stop"}))

(defn show-cursor!
  "Capture a visible pointer bound to actual browser input, including native
   dragover coordinates. CDP screencasts omit the OS cursor. This opt-in overlay
   never drives the app, intercepts input, or substitutes an editorial path."
  [page]
  (let [script "(()=>{if(window.__blInputCursor)return;window.__blInputCursor=true;let e;const mount=()=>{if(!document.documentElement)return;e=document.createElement('div');e.dataset.browserInputCursor='true';e.setAttribute('aria-hidden','true');e.style.cssText='position:fixed;left:0;top:0;width:24px;height:30px;z-index:2147483647;pointer-events:none;display:none;filter:drop-shadow(0 1px 2px #0008)';e.innerHTML='<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 30\"><path d=\"M2 2 L2 24 L8 18 L13 28 L17 26 L12 16 L21 16 Z\" fill=\"white\" stroke=\"#151515\" stroke-width=\"2\"/></svg>';document.documentElement.appendChild(e)};const move=v=>{if(!v.isTrusted)return;if(!e||!e.isConnected)mount();if(e){e.style.display='block';e.style.transform='translate('+v.clientX+'px,'+v.clientY+'px)';e.style.opacity=v.buttons?'0.72':'1'}};for(const n of ['pointermove','pointerdown','pointerup','dragover'])document.addEventListener(n,move,true);if(document.documentElement)mount();else document.addEventListener('DOMContentLoaded',mount,{once:true});})()"]
    (cdp! page "Page.addScriptToEvaluateOnNewDocument" {"source" script})
    (evaluate! page script)))

(defn set-viewport!
  "Resize the emulated viewport dynamically (for responsive mobile/desktop checks)."
  [page width height & [opts]]
  (let [mobile? (if (contains? (or opts {}) :mobile?) (boolean (:mobile? opts)) (boolean (:mobile? page)))
        dpr (or (:device-scale-factor opts) (:device-scale-factor page) 1)]
    (cdp! page "Emulation.setDeviceMetricsOverride"
          {"width" width "height" height "deviceScaleFactor" dpr "mobile" mobile?})
    (when (contains? (or opts {}) :has-touch?)
      (cdp! page "Emulation.setTouchEmulationEnabled" {"enabled" (boolean (:has-touch? opts)) "maxTouchPoints" 5}))
    :ok))

(defn emulate-media!
  "Set emulated CSS media features such as {:color-scheme :dark :reduced-motion :reduce}."
  [page opts]
  (let [features (cond-> []
                   (:color-scheme opts) (conj {"name" "prefers-color-scheme" "value" (name (:color-scheme opts))})
                   (:reduced-motion opts) (conj {"name" "prefers-reduced-motion" "value" (name (:reduced-motion opts))}))]
    (cdp! page "Emulation.setEmulatedMedia" {"features" features})
    :ok))

(defn evaluate! [page script]
  (let [response (cdp! page "Runtime.evaluate" {"expression" script "returnByValue" true "awaitPromise" true})]
    (when-let [exception (get response "exceptionDetails")]
      (throw (ex-info (str "Browser evaluation raised: "
                          (or (get-in exception ["exception" "description"]) (get exception "text")))
                      {:exception exception})))
    (get-in response ["result" "value"])))

(defn navigate! [page url]
  (let [result (cdp! page "Page.navigate" {"url" url})]
    (when (get result "errorText") (throw (ex-info "Browser navigation failed" {})))
    result))

(defn current-url
  "Read the committed target URL through the browser process. Renderer-scoped
   commands can block while a form navigation waits for its HTTP response."
  [page]
  (let [result (port/request (:port page)
                 {"op" "cdp" "method" "Target.getTargetInfo"
                  "params" {"targetId" (:target page)}})
        url (get-in result ["targetInfo" "url"])]
    (when-not (string? url) (throw (ex-info "Browser target URL unavailable" {})))
    url))

(defn wait-url!
  "Wait for a committed URL using a pure URL predicate. This is a navigation
   barrier, not DOM readiness or proof of a same-URL reload. Protocol and
   predicate errors propagate; an uncertain operation is never retried."
  ([page predicate] (wait-url! page predicate 30000))
  ([page predicate timeout-ms]
   (let [deadline (+ (ec.core.time/monotonic-time :millisecond) timeout-ms)]
     (loop []
       (if (= true (predicate (current-url page))) true
         (if (>= (ec.core.time/monotonic-time :millisecond) deadline)
           (throw (ex-info "Browser URL condition timed out" {}))
           (do (Process/sleep 50) (recur))))))))

(defn wait!
  "Wait for a JavaScript predicate, bounded by timeout-ms. A timeout is an
   execution failure, never a witness. Calls stay with the page's port owner."
  ([page script] (wait! page script 30000))
  ([page script timeout-ms]
   (let [deadline (+ (ec.core.time/monotonic-time :millisecond) timeout-ms)]
     (loop []
       (if (= true (evaluate! page script)) true
         (if (>= (ec.core.time/monotonic-time :millisecond) deadline)
           (throw (ex-info "Browser condition timed out" {}))
           (do (Process/sleep 50) (recur))))))))

(defn navigate-document!
  "Opt-in real renderer navigation with an observed document barrier. Schedule
   location.assign once; never retry an uncertain operation. Require the exact
   arrival URL (the request URL by default), a new document (including same-URL reloads), and a
   parsed DOM. This does not promise complete resources or application readiness;
   callers must assert their own ready components. Redirects fail unless the
   four-argument form supplies an exact expected arrival URL; no URL predicate
   or retry silently accepts a different destination.
   All barriers share one timeout budget; no Page.navigate reply is fabricated."
  ([page url] (navigate-document! page url 30000))
  ([page url timeout-ms] (navigate-document! page url timeout-ms url))
  ([page url timeout-ms expected-url]
   (when-not (and (string? url) (or (starts-with? url "http://") (starts-with? url "https://"))
                  (string? expected-url) (or (starts-with? expected-url "http://") (starts-with? expected-url "https://"))
                  (integer? timeout-ms) (pos? timeout-ms))
     (throw (ex-info "Document navigation requires HTTP(S) request/arrival URLs and positive timeout" {})))
   (let [deadline (+ (ec.core.time/monotonic-time :millisecond) timeout-ms)
         marker (str "__blDepartingDocument" (ec.system/unique-id (list :positive)))
         remaining (fn [] (let [ms (- deadline (ec.core.time/monotonic-time :millisecond))]
                           (when-not (pos? ms) (throw (ex-info "Browser document navigation timed out" {}))) ms))]
    (evaluate! page (str "(()=>{window[" (json/encode marker) "]=true;setTimeout(()=>location.assign("
                         (json/encode url) "),0);return true})()"))
    (wait-url! page #(= expected-url %) (remaining))
    (wait! page (str "location.href===" (json/encode expected-url) "&&window[" (json/encode marker)
                     "]!==true&&document.readyState!=='loading'") (remaining))
    (let [_before (remaining) document (evaluate! page "({url:location.href,ready:document.readyState})")
          _after (remaining)]
     (when-not (and (= expected-url (get document "url")) (contains? #{"interactive" "complete"} (get document "ready")))
       (throw (ex-info "Browser document changed after navigation observation" {})))
     {"method" "renderer-location-assign" "requested-url" url "url" expected-url
      "redirected" (not= url expected-url) "document" document "retried" false}))))

(defn click!
  "Click a visible CSS target through real CDP input. Return normalized source
   coordinates for a film cursor keyframe; retain the gesture in :gestures."
  [page selector]
  (let [point (evaluate! page (str "(async()=>{const selector=" (json/encode selector) ";"
       "const target=()=>{const e=document.querySelector(selector);if(!e||e.disabled)throw Error('Target unavailable');return e};"
       "const paint=()=>new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(r)));"
       "const point=()=>{const e=target();for(const r of e.getClientRects()){const l=Math.max(0,r.left),t=Math.max(0,r.top),right=Math.min(innerWidth,r.right),bottom=Math.min(innerHeight,r.bottom);if(right<=l||bottom<=t)continue;const p={x:(l+right)/2,y:(t+bottom)/2};if(e.contains(document.elementFromPoint(p.x,p.y)))return p}return null};"
       "target().scrollIntoView({block:'nearest'});await paint();let p=point();"
       "if(!p){target().scrollIntoView({block:'center',inline:'center'});await paint();p=point()}"
       "if(!p)throw Error('Target obscured or outside its visible fragment');return p})()"))
        x (* 1.0 (get point "x")) y (* 1.0 (get point "y"))]
    (move-pointer! page @(:pointer page) {"x" x "y" y} (or (:click-move-ms page) 120) 0)
    (Process/sleep (or (:click-settle-ms page) 30))
    ;; Layout may change during pointer approach. Recheck before pressing so
    ;; a neighbour cannot receive the business action.
    (when-not (= true (evaluate! page (str "(()=>{const e=document.querySelector(" (json/encode selector)
                       ");return !!e&&!e.disabled&&e.contains(document.elementFromPoint(" x "," y "))})()")))
      (throw (ex-info "Click target moved or became covered before press" {:selector selector})))
    (doseq [kind ["mousePressed" "mouseReleased"]]
      (cdp! page "Input.dispatchMouseEvent" {"type" kind "x" x "y" y
            "button" "left" "clickCount" 1}))
    (let [gesture {:at (/ (* 1.0 (- (ec.core.time/monotonic-time :millisecond) (:started page))) 1000.0)
                   :x (/ x (* 1.0 (:width page))) :y (/ y (* 1.0 (:height page))) :click true :selector selector}]
      (swap! (:gestures page) conj gesture)
      gesture)))

(defn fill! [page selector text]
  "Edit an ordinary writable form control. Text uses native CDP insertion;
   segmented date/time controls use their DOM value setter and form events,
   because CDP text insertion leaves those fields empty. No app fact is set."
  (let [kind (evaluate! page (str "(()=>{const e=document.querySelector(" (json/encode selector)
               ");if(!e||!['INPUT','TEXTAREA'].includes(e.tagName)||e.matches(':disabled')||e.readOnly)throw Error('Input unavailable');"
               "const t=e.type;if(e.tagName==='INPUT'&&!['text','password','email','search','tel','url','number','date','datetime-local','time','month','week'].includes(t))throw Error('Unsupported input type');e.focus();"
               "if(['date','datetime-local','time','month','week'].includes(t)){const before=e.value,value=" (json/encode text) ";"
               "const set=Object.getOwnPropertyDescriptor(HTMLInputElement.prototype,'value').set;set.call(e,value);"
               "if(value&&!e.value){set.call(e,before);throw Error('Invalid civil-time value')}"
               "e.dispatchEvent(new Event('input',{bubbles:true}));e.dispatchEvent(new Event('change',{bubbles:true}));return 'civil'}"
               "e.select();return 'text'})()"))]
    (when (= "text" kind) (cdp! page "Input.insertText" {"text" text}))
    :ok))

(defn upload!
  "Choose local files through the browser's native file-input protocol. The
   ordinary form owns upload/submission; no DOM File or product fact is faked.
   Requires at least one existing file. Paths belong to the port host."
  [page selector paths]
  (let [files (mapv Path/expand paths)]
    (when-not (and (seq files) (every? File/regular? files))
      (throw (ex-info "Upload file unavailable" {})))
    (when-not (= true (evaluate! page (str "(()=>{const e=document.querySelector(" (json/encode selector)
                         ");return !!e&&e.tagName==='INPUT'&&e.type==='file'&&!e.disabled})()")))
      (throw (ex-info "File input unavailable" {})))
    (let [document (cdp! page "DOM.getDocument" {})
          target (cdp! page "DOM.querySelector" {"nodeId" (get-in document ["root" "nodeId"]) "selector" selector})
          node (get target "nodeId")]
      (when-not (and (number? node) (pos? node))
        (throw (ex-info "File input disappeared" {})))
      (cdp! page "DOM.setFileInputFiles" {"nodeId" node "files" files}))))

(defn point [page selector]
  (evaluate! page (str "(()=>{const e=document.querySelector(" (json/encode selector)
    ");if(!e||e.disabled)throw Error('Target unavailable');e.scrollIntoView({block:'nearest'});const r=e.getBoundingClientRect();if(!r.width||!r.height)throw Error('Target invisible');return {x:r.x+r.width/2,y:r.y+r.height/2}})()")))

(defn move-pointer!
  "Move trusted input from the retained position over real elapsed time. The
   smoothstep path has continuous endpoints; every dispatched point is retained."
  [page from to duration-ms buttons]
  (let [steps (max 2 (quot (max 25 duration-ms) 25))
        fx (* 1.0 (get from "x" 0)) fy (* 1.0 (get from "y" 0))
        tx (* 1.0 (get to "x" 0))   ty (* 1.0 (get to "y" 0))]
    (doseq [i (range 1 (inc steps))]
      (let [t (/ (* 1.0 i) (* 1.0 steps))
            ratio (* t t (- 3.0 (* 2.0 t)))
            point {"x" (+ fx (* ratio (- tx fx)))
                   "y" (+ fy (* ratio (- ty fy)))}]
        (cdp! page "Input.dispatchMouseEvent"
          (merge point {"type" "mouseMoved" "button" (if (= 1 buttons) "left" "none") "buttons" buttons}))
        (reset! (:pointer page) point)
        (Process/sleep (quot duration-ms steps))))))

(defn hover! [page selector]
  (move-pointer! page @(:pointer page) (point page selector) 600 0))

(defn key! [page key]
  (doseq [kind ["keyDown" "keyUp"]]
    ;; Enter needs its character event for default button activation and text
    ;; insertion. A raw key pair navigates a select but cannot replace Enter.
    (cdp! page "Input.dispatchKeyEvent"
      (cond-> {"type" kind "key" key
               "code" (if (= key " ") "Space" key)
               "windowsVirtualKeyCode" (get {"Enter" 13 "Escape" 27 "Tab" 9 " " 32
                                             "Home" 36 "End" 35 "ArrowLeft" 37 "ArrowUp" 38
                                             "ArrowRight" 39 "ArrowDown" 40 "Backspace" 8 "Delete" 46} key 0)}
        (and (= kind "keyDown") (= key "Enter"))
        (assoc "text" "\r" "unmodifiedText" "\r")))))

(defn select!
  "Choose one enabled option through trusted native keyboard input. Inspection
   reads option identity only; it never assigns a value or synthesizes change."
  [page selector value]
  (let [inspection (evaluate! page (str "(()=>{const e=document.querySelector(" (json/encode selector)
                    ");if(!e||e.tagName!=='SELECT'||e.multiple||e.disabled)throw Error('Select unavailable');"
                    "const a=[...e.options].filter(o=>!o.disabled&&!o.parentElement.disabled);"
                    "const matches=a.map((o,i)=>({o,i})).filter(x=>x.o.value===" (json/encode value) ");"
                    "if(matches.length!==1)throw Error('Option unavailable or ambiguous');return matches[0].i})()"))]
    (click! page selector)
    (key! page "Home")
    (doseq [_ (range inspection)] (key! page "ArrowDown"))
    (key! page "Enter")
    (when-not (= value (evaluate! page (str "document.querySelector(" (json/encode selector) ").value")))
      (throw (ex-info "Native selection did not reach the requested option" {})))
    :ok))

(defn drag!
  "Drag between visible CSS targets with trusted pointer input. Its motion and
   hover feedback are captured by the independent native frame stream."
  ([page source target] (drag! page source target 1500))
  ([page source target duration-ms]
   (let [a (point page source) b (point page target)]
     (move-pointer! page @(:pointer page) a 600 0)
     (Process/sleep 180)
     (cdp! page "Input.dispatchMouseEvent" {"type" "mousePressed" "x" (get a "x") "y" (get a "y") "button" "left" "buttons" 1 "clickCount" 1})
     (try
       (Process/sleep 120)
       (move-pointer! page a b duration-ms 1)
       (finally
         (cdp! page "Input.dispatchMouseEvent" {"type" "mouseReleased" "x" (get b "x") "y" (get b "y") "button" "left" "buttons" 0 "clickCount" 1})))
     (let [gesture {:kind :drag :source source :target target :duration-ms duration-ms
                    :at (/ (- (ec.core.time/monotonic-time :millisecond) (:started page)) 1000.0)}]
       (swap! (:gestures page) conj gesture) gesture))))

(defn screenshot!
  "Capture the actual content viewport to a PNG file, after two paint frames."
  [page path]
  (evaluate! page "new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(()=>r(true))))")
  (let [response (cdp! page "Page.captureScreenshot" {"format" "png" "captureBeyondViewport" false})]
    (File/mkdir_p! (Path/dirname path))
    (File/write! path (Base/decode64! (get response "data")))
    path))
