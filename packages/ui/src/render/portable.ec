;; Enchant Portable UI — Unified Multi-Target Runner (`ui.render.portable`).
;;
;; Write ONE Hiccup + `:look` + Loom Parts/Motifs app and run or move it freely
;; across:
;;   - `:web`  -> Native HTTP + WebSocket live push + SSR + Loom CSS (`ui.render.engine.surface`)
;;   - `:tui`  -> Interactive truecolor TUI (`ui.render.terminal`) over shared Flexbox layout
;;   - `:gui`  -> GPU-accelerated Vulkan SPIR-V + pure-Enchant Wayland window (`ui.render.desktop.gpu`)
;;
;; Every target shares the exact same `ui.render.session` session, so ANY REPL eval
;; (in-process, TCP/Unix REPL socket, HTTP `POST /repl`, or in-app REPL bar)
;; updates ALL attached UIs immediately with zero hot-reload or restart!
(ns ^:native ui.render.portable
  (:require [clojure.string :as str]
            [ui.render.web :as web]
            [ui.render.desktop.gpu :as gpu-gui]
            [ui.render.android :as android]
            [ui.render :as app]
            [ui.render.engine.diff :as diff]
            [ui.render.engine.layout :as layout]
            [ui.render.session    :as live]
            [ui.render.appearance :as appearance]
            [ui.style.theme   :as theme]
            [ui.render.terminal     :as tui]))

;; ── Portable Hiccup -> Web HTML/CSS Compiler ────────────────────────────────

(defn- web-projection [session]
  (let [revision @(:rev session)
        system @(:theme session)
        mode (appearance/preference session)
        compiled (web/compile-tree (live/render-hiccup session :web) system)]
    {:tree (assoc-in (:tree compiled) [1 :data-shortcuts]
                     (ec.data.json/encode (web/shortcuts)))
     :css (str (theme/theme->web-css system mode) "\n" (web/base-css system) "\n" (:css compiled))
     :theme system :rev revision}))

(defn render-web-frame [session]
  (let [f (web-projection session)]
    (assoc (dissoc f :tree) :html (ec.html/render (:tree f)))))

(defn- patch-client [session st rev]
  ;; Private document sync uses -1 before the first frame. Socket resumes and
  ;; patch recovery keep the current page, including focused editor state.
  (when (and (= rev -1) (nil? (:frame st)))
    (when-let [open (:on-document-open session)] (swap! (:state session) open)))
  (let [old (:frame st) next (web-projection session)
        packet (cond
                 (= old next) nil
                 old (cond-> {:rev (:rev next)
                              :ops (diff/wire-ops (diff/diff (:tree old) (:tree next)) ec.html/render)}
                       (not= (:css old) (:css next)) (assoc :css (:css next)))
                 (= rev (:rev next)) {:rev rev}
                 :else {:rev (:rev next) :html (ec.html/render (:tree next)) :css (:css next)})
        st (assoc st :frame next)]
    (when-let [last-frame (:last-web-frame session)] (reset! last-frame next))
    (if packet [:push :text (ec.data.json/encode packet) st] [:ok st])))

(def ^:private web-client-js
  (str
    "(function(){\n"
    "  const root = document.getElementById('ec-live-root');\n"
    "  const styleEl = document.getElementById('ec-live-style');\n"
    "  const proto = location.protocol === 'https:' ? 'wss://' : 'ws://';\n"
    "  let viewer;\n"
    "  if(root.dataset.privateView){ viewer=sessionStorage.getItem('ec.viewer.'+location.pathname) || Array.from(crypto.getRandomValues(new Uint8Array(16)), x=>x.toString(16).padStart(2,'0')).join(''); sessionStorage.setItem('ec.viewer.'+location.pathname,viewer); }\n"
    "  let ws = null, synced = false;\n"
    "  function connect(){\n"
    "    ws = new WebSocket(proto + location.host + '/__ec/portable-ws');\n"
    "    window.Live.ws = ws;\n"
    "    ws.onopen = () => ws.send(JSON.stringify({kind:'sync',viewer,resume:synced,rev:Number(root.dataset.rev)}));\n"
    "    ws.onmessage = function(ev){\n"
    "      try {\n"
    "        const msg = JSON.parse(ev.data);\n"
    "        if (msg.css != null) styleEl.textContent = msg.css;\n"
    "        if (msg.html != null) root.innerHTML = msg.html;\n"
    "        const codes = {text:1,'set-attr':2,'remove-attr':3,replace:4,insert:5,remove:6,move:7};\n"
    "        for (const [op,path,x,y,z] of msg.ops || []) {\n"
    "          const insert = op === 'insert', move = op === 'move';\n"
    "          if (!window.EnchantDOMPatch(root,codes[op],insert ? x : move ? y : 0,path.join('.'),insert ? y : x,insert ? z : y)) throw Error('DOM path missing');\n"
    "        }\n"
    "        window.Live.syncRegions(root);\n"
    "        root.dataset.rev = msg.rev; synced = true; reportViewport();\n"
    "      } catch(e) { console.error(e); ws.send(JSON.stringify({kind:'sync',viewer,resume:true,rev:null})); }\n"
    "    };\n"
    "    ws.onclose = function(){ setTimeout(connect, 500); };\n"
    "  }\n"
    "  function send(kind, term, val){\n"
    "    if (ws && ws.readyState === 1) ws.send(JSON.stringify({kind: kind, term: term, value: val == null ? '' : String(val)}));\n"
    "  }\n"
    "  root.addEventListener('click', function(e){\n"
    "    const el = e.target.closest('[data-ev-click]');\n"
    "    if (el) { e.preventDefault(); send('click', el.getAttribute('data-ev-click'), ''); }\n"
    "  });\n"
    "  root.addEventListener('input', function(e){\n"
    "    const el = e.target.closest('[data-ev-input]');\n"
    "    if (el) send('input', el.getAttribute('data-ev-input'), el.value);\n"
    "  });\n"
    "  let lastViewport = '';\n"
    "  function reportViewport(){\n"
    "    const pre = root.querySelector('pre[data-code-key]'); if (!pre || !ws || ws.readyState !== 1) return;\n"
    "    const cs = getComputedStyle(pre), lh = parseFloat(cs.lineHeight) || parseFloat(cs.fontSize) * 1.45;\n"
    "    const rows = Math.max(5, Math.floor(pre.clientHeight / lh)), cols = Math.max(20, Math.floor(pre.clientWidth / (parseFloat(cs.fontSize) * 0.6)) - Number(pre.dataset.gutter || 0) - 1);\n"
    "    const v = rows + 'x' + cols + 'x' + window.innerWidth; if (v === lastViewport) return; lastViewport = v;\n"
    "    send('viewport', pre.dataset.codeKey, JSON.stringify({rows: rows, cols: cols, page: Math.floor(window.innerWidth / (parseFloat(cs.fontSize) * 0.6))}));\n"
    "  }\n"
    "  window.addEventListener('resize', function(){ lastViewport = ''; reportViewport(); });\n"
    "  const keyNames = {ArrowUp:'up',ArrowDown:'down',ArrowLeft:'left',ArrowRight:'right',Escape:'esc',Enter:'enter',Backspace:'backspace',Tab:'tab',PageUp:'pgup',PageDown:'pgdn',Home:'home',End:'end',Delete:'delete'};\n"
    "  document.addEventListener('keydown', function(e){\n"
    "    const owner = root.querySelector('[data-ev-key]');\n"
    "    if (!owner || e.isComposing || /^(INPUT|TEXTAREA)$/.test(document.activeElement && document.activeElement.tagName)) return;\n"
    "    const t0 = e.composedPath ? e.composedPath()[0] : e.target;\n"
    "    if (t0 && (t0.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(t0.tagName))) return;\n"
    "    const pin = window.__loomPin && window.__loomPin.getState ? window.__loomPin.getState() : null;\n"
    "    if (pin && (pin.picking || pin.panel)) return;\n"
    "    if (e.altKey && /^[phPH]$/.test(e.key)) return;\n"
    "    if ((e.ctrlKey || e.metaKey) && /^[vV]$/.test(e.key) && root.querySelector('pre[data-ev-paste]')) return;\n"
    "    if (['Shift','Control','Alt','Meta','CapsLock'].includes(e.key)) return;\n"
    "    const special = keyNames[e.key];\n"
    "    const ev = special ? {key: (e.shiftKey && special==='tab') ? 'shift-tab' : special} : {key:'char', ch: e.key};\n"
    "    if (e.ctrlKey || e.metaKey) ev.ctrl = true; if (e.altKey) ev.alt = true;\n"
    "    e.preventDefault(); e.stopImmediatePropagation();\n"
    "    send('key', owner.getAttribute('data-ev-key'), JSON.stringify(ev));\n"
    "  }, true);\n"
    "  root.addEventListener('click', function(e){\n"
    "    const pre = e.target.closest('[data-ev-cell]'); const rowEl = e.target.closest('[data-row]');\n"
    "    if (!pre || !rowEl) return;\n"
    "    const cw = parseFloat(getComputedStyle(pre).fontSize) * 0.6;\n"
    "    const col = Math.floor((e.clientX - rowEl.getBoundingClientRect().left) / cw) - Number(pre.dataset.gutter || 0);\n"
    "    send('cell', pre.getAttribute('data-ev-cell'), JSON.stringify({row: Number(rowEl.dataset.row), col: col}));\n"
    "  });\n"
    "  function cellAt(e){\n"
    "    const pre = e.target.closest('pre[data-code-key]'); const rowEl = e.target.closest('[data-row]');\n"
    "    if (!pre || !rowEl) return null;\n"
    "    const cw = parseFloat(getComputedStyle(pre).fontSize) * 0.6;\n"
    "    return {pre: pre, row: Number(rowEl.dataset.row), col: Math.floor((e.clientX - rowEl.getBoundingClientRect().left) / cw) - Number(pre.dataset.gutter || 0)};\n"
    "  }\n"
    "  root.addEventListener('contextmenu', function(e){\n"
    "    const c = cellAt(e); if (!c || !c.pre.dataset.evMenu) return;\n"
    "    e.preventDefault(); send('cell', c.pre.dataset.evMenu, JSON.stringify({row: c.row, col: c.col}));\n"
    "  });\n"
    "  root.addEventListener('dblclick', function(e){\n"
    "    const c = cellAt(e); if (!c || !c.pre.dataset.evDbl) return;\n"
    "    e.preventDefault(); send('cell', c.pre.dataset.evDbl, JSON.stringify({row: c.row, col: c.col}));\n"
    "  });\n"
    "  let lastHover = '', hoverFrame = 0;\n"
    "  root.addEventListener('mousemove', function(e){\n"
    "    if (hoverFrame) return; const ev = e;\n"
    "    hoverFrame = requestAnimationFrame(function(){ hoverFrame = 0;\n"
    "      const c = cellAt(ev); const pre = c ? c.pre : root.querySelector('pre[data-ev-hover]');\n"
    "      if (!pre || !pre.dataset.evHover) return;\n"
    "      const v = c ? c.row + ':' + c.col : 'out'; if (v === lastHover) return; lastHover = v;\n"
    "      send('cell', pre.dataset.evHover, JSON.stringify(c ? {row: c.row, col: c.col} : {row: -1, col: -1}));\n"
    "    });\n"
    "  });\n"
    "  root.addEventListener('mouseleave', function(){ const pre = root.querySelector('pre[data-ev-hover]'); if (pre && lastHover !== 'out') { lastHover = 'out'; send('cell', pre.dataset.evHover, JSON.stringify({row: -1, col: -1})); } }, true);\n"
    "  let wheelAcc = 0;\n"
    "  root.addEventListener('wheel', function(e){\n"
    "    const pre = e.target.closest('pre[data-ev-scroll]'); if (!pre) return;\n"
    "    e.preventDefault();\n"
    "    const lh = parseFloat(getComputedStyle(pre).lineHeight) || 20;\n"
    "    wheelAcc += e.deltaMode === 1 ? e.deltaY * lh : e.deltaY;\n"
    "    const lines = Math.trunc(wheelAcc / lh); if (!lines) return; wheelAcc -= lines * lh; lastHover = '';\n"
    "    send('cell', pre.dataset.evScroll, JSON.stringify({dy: lines}));\n"
    "  }, {passive: false});\n"
    "  document.addEventListener('paste', function(e){\n"
    "    const pre = root.querySelector('pre[data-ev-paste]'); if (!pre) return;\n"
    "    const t0 = e.composedPath ? e.composedPath()[0] : e.target;\n"
    "    if (t0 && (t0.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(t0.tagName))) return;\n"
    "    const text = (e.clipboardData || window.clipboardData).getData('text'); if (!text) return;\n"
    "    e.preventDefault(); send('input', pre.dataset.evPaste, text);\n"
    "  });\n"
    "  root.addEventListener('keydown', function(e){\n"
    "    if (e.defaultPrevented || e.isComposing) return;\n"
    "    const raw = root.firstElementChild?.dataset.shortcuts;\n"
    "    if (raw && ws?.readyState === WebSocket.OPEN) {\n"
    "      const keys = JSON.parse(raw), mod = e.ctrlKey || e.metaKey;\n"
    "      const name = ({Escape:'esc',' ':'space'})[e.key] || e.key.replace(/^Arrow/,'').toLowerCase();\n"
    "      const chord = (mod?'ctrl-':'')+(e.altKey?'alt-':'')+(e.shiftKey && (mod || e.altKey || e.key.length !== 1)?'shift-':'')+name;\n"
    "      const ctx = e.target.closest('[data-key-context]')?.dataset.keyContext;\n"
    "      const term = keys[ctx]?.[chord] || keys.global[chord];\n"
    "      if (term) { e.preventDefault(); send('click',term,''); return; }\n"
    "    }\n"
    "    if (e.key === 'Enter') {\n"
    "      const el = e.target.closest('[data-ev-enter]');\n"
    "      if (el) { e.preventDefault(); send('enter', el.getAttribute('data-ev-enter'), el.value); }\n"
    "    }\n"
    "  });\n"
    "  connect();\n"
    "})();\n"))

(defn render-web-document
  "Full SSR HTML document for `session`."
  ([session] (render-web-document session false))
  ([session private?]
  (let [frame (render-web-frame session)
        title (or (:title session) "Enchant Portable App")]
    (str "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">"
         "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
         "<title>" title "</title>"
         "<style id=\"ec-live-style\">" (:css frame) "</style>"
         "</head><body>"
         "<div id=\"ec-live-root\"" (when private? " data-private-view=\"true\"") " data-rev=\"" (:rev frame) "\">" (:html frame) "</div>"
         "<script data-patches-only src=\"/__ec/wasm_abi.js\"></script><script src=\"/__ec/loom-fold.js\"></script><script>" web-client-js "</script>"
         "</body></html>"))))

(defn- admitted?
  "Is `tag` one the transport lets through? `tags` is a set of action tags,
   or `:offered` for whatever the current view offers."
  [tags tag]
  (or (= :offered tags) (contains? tags tag)))

(defn visible-term
  "Resolve an event against server-owned terms: the term under `attr`
   (`:on-click`, `:on-input`, `:on-keydown.enter`) of some element the view
   shows now, whose printed form is `wire`. No reader or symbol creation on
   client input. Only explicitly admitted action tags can be dispatched."
  [node tags wire attr]
  (when (vector? node)
    (let [attrs (second node)
          ev (when (map? attrs) (get attrs attr))]
      (if (and (vector? ev) (admitted? tags (first ev))
               (not= :repl/eval-code (first ev)) (= wire (pr-str ev)))
        ev
        (some #(visible-term % tags wire attr) (rest node))))))

(defn visible-click
  "Resolve a click against server-owned terms (see `visible-term`)."
  [node tags wire]
  (visible-term node tags wire :on-click))

(def ^:private max-web-input
  "The longest typed value a restricted page may send."
  8192)

(defn- restricted-event
  "The event a restricted page may dispatch for `msg`, or nil. Clicks are
   always resolved against the view; typed values (`input`, `enter`) only
   when the page opted in with `:web-inputs`, and never longer than
   `max-web-input`."
  [tree tags inputs? msg]
  (let [kind (get msg "kind") term (get msg "term") val (get msg "value" "")]
    (when (string? term)
      (cond
        (= "click" kind) (visible-term tree tags term :on-click)
        (not (and inputs? (string? val) (<= (count val) max-web-input))) nil
        (= "input" kind) (when-let [ev (visible-term tree tags term :on-input)] (conj ev val))
        (= "enter" kind) (visible-term tree tags term :on-keydown.enter)
        :else nil))))

(defn- handle-web-event! [session msg]
  (let [kind (or (get msg "kind") (:kind msg))
        tstr (or (get msg "term") (:term msg))
        val  (or (get msg "value") (:value msg) "")]
    (cond
      ;; how many rows and columns of code the page really shows
      (= kind "viewport")
      (let [m (try (ec.data.json/decode val) (catch _ {}))]
        (when (and (string? tstr) (int? (get m "rows")))
          (swap! layout/code-viewports assoc (keyword tstr) {:rows (get m "rows") :cols (get m "cols" 100) :page (get m "page")})
          (live/touch! session)))
      (= kind "key")
      (when-let [term (try (read-string tstr) (catch _ nil))]
        (let [m (try (ec.data.json/decode val) (catch _ {}))]
          (live/dispatch! session (conj term {:key (keyword (get m "key" "char")) :ch (get m "ch")
                                              :ctrl? (boolean (get m "ctrl")) :alt? (boolean (get m "alt"))}))))
      (= kind "cell")
      (when-let [term (try (read-string tstr) (catch _ nil))]
        (let [m (try (ec.data.json/decode val) (catch _ {}))]
          (live/dispatch! session (conj term (into {} (map (fn [[k v]] [(keyword k) v]) m))))))
      :else
    (if (= kind "region")
      (let [term (if (vector? tstr) tstr [tstr]) tag (first term)]
        (when (string? tag)
          (live/dispatch! session (conj (assoc term 0 (keyword tag)) val))))
      (when (and (string? tstr) (not (str/blank? tstr)))
        (when-let [term (try (read-string tstr) (catch _ nil))]
          (live/dispatch! session (if (= kind "input")
                                    (if (vector? term) (conj term val) [term val])
                                    term))))))))

(defonce ^:private web-topic-seq (atom 0))

(defn- viewer-session [views key make-view]
  (when-not (and (string? key) (re-matches #"[a-zA-Z0-9-]{32,64}" key)) (throw "invalid view id"))
  (let [found (get-in @views [key :session])
        ;; An attached tab can predate the app's document-open hook after a live reload.
        spec (when-not (and found (contains? found :on-document-open)) (make-view))
        session (or found (assoc (live/create-session (assoc spec :private-view true :target :web)) :last-web-frame (atom nil)))
        now (ec.core.time/mono :millisecond)
        state (swap! views
                (fn [xs]
                  (let [kept (if (and (not (contains? xs key)) (>= (count xs) 128))
                               (dissoc xs (first (first (sort-by (fn [[_ v]] (:seen v)) xs)))) xs)
                        current (or (get-in kept [key :session]) session)
                        client (if (contains? current :on-document-open) current
                                 (assoc current :on-document-open (:on-document-open spec)))]
                    (assoc kept key {:session client :seen now}))))]
    (get-in state [key :session])))

(defn start-web!
  "Mount `session` as a live Web server (`ec.http/serve!` + `ec.ws/upgrade` +
   instant `ec.pubsub` push on every REPL eval!). Non-blocking: returns server map
   With :web-clicks #{:app/action ...}, disable HTTP eval and admit only
   clicks declared by the current view (`:web-clicks :offered` admits any
   tag the view offers). `:web-inputs true` also admits typed values for
   `:on-input` and `:on-keydown.enter` terms the view shows. This is a transport filter. The
   application still owns authorization and concurrent decision checks.
   The server registers `:web` in `(:surfaces session)` so it can run simultaneously
   alongside GUI and TUI on one shared REPL port."
  [session opts]
  (when (empty? (live/active-surfaces session))
    (swap! (:ui session) assoc :target :web))
  (let [host  (or (:host opts) "127.0.0.1")
        port  (or (:port opts) 4040)
        topic (str "ui.render.portable/" (name (:id session)) "/" (swap! web-topic-seq inc))
        restricted? (contains? opts :web-clicks)
        tags (let [t (:web-clicks opts)] (if (or (set? t) (= :offered t)) t #{}))
        inputs? (boolean (:web-inputs opts))
        views (atom {})
        fold-js (app/read-text-safe "packages/ui/src/fold.js")
        abi (app/read-text-safe "packages/ui/src/render/wasm_abi.js")
        push! (fn [rev] (ec.pubsub/broadcast topic [:ui.render/frame rev]))
        _     (live/subscribe! session :web-ws push!)
        allowed (set (remove str/blank? (:allow-logins opts)))
        handler
        (fn [conn]
          (let [p (:path conn)
                m (or (:method conn) "GET")
                login (get (:headers conn) "tailscale-user-login")]
            (cond
              ;; An app that can run code or write files names who may use it;
              ;; anyone else (or a request without an identity) is refused.
              (and (seq allowed) (not (contains? allowed login)))
              {:status 403 :headers {"content-type" "text/plain"} :resp-body "Not yours."}

              (= p "/__ec/loom-fold.js")
              {:status 200 :headers {"content-type" "text/javascript"} :resp-body fold-js}
              (= p "/__ec/wasm_abi.js")
              {:status 200 :headers {"content-type" "text/javascript"} :resp-body abi}

              (= p "/__ec/portable-ws")
              (ec.ws/upgrade
                conn
                {:init
                 (fn [_]
                   (let [pid (ec.system.process/self)]
                     (ec.pubsub/subscribe topic pid)
                     {:pid pid :topic topic}))
                 :handle-in
                 (fn [[payload kind] ws-st]
                   (let [msg (when (= kind :text) (try (ec.data.json/decode payload) (catch _ nil)))]
                     (if (= "sync" (get msg "kind"))
                       (let [client (if-let [make-view (:new-view opts)]
                                      (viewer-session views (get msg "viewer") make-view) session)
                             ;; A fresh page has SSR for the primary view. Resync the
                             ;; tab against its own frame before accepting input.
                             rev (if (and (:new-view opts) (not (get msg "resume"))) -1 (get msg "rev"))]
                         (let [last-frame (when-let [frames (:last-web-frame client)] @frames)
                               basis (when (and (get msg "resume") (= rev (:rev last-frame))) last-frame)]
                           (patch-client client (assoc ws-st :client client :frame basis) rev)))
                       (let [client (or (:client ws-st) session) before @(:rev client)]
                         (when (and (map? msg) (or (:client ws-st) (not (:new-view opts))))
                           (if restricted?
                             (when (= @(:rev client) (get-in ws-st [:frame :rev]))
                               (when-let [ev (restricted-event (live/render-hiccup client :web) tags inputs? msg)]
                                 (live/dispatch! client ev)))
                             (handle-web-event! client msg)))
                         (if (= before @(:rev client)) [:ok ws-st]
                           (patch-client client ws-st @(:rev client)))))))
                 :handle-info
                 (fn [msg ws-st]
                   (if (and (:frame ws-st) (vector? msg) (= (first msg) :ui.render/frame)
                            (or (:new-view opts) (> (second msg) (get-in ws-st [:frame :rev]))))
                     (patch-client (or (:client ws-st) session) ws-st (second msg))
                     [:ok ws-st]))
                 :terminate
                 (fn [_ ws-st]
                   (ec.pubsub/unsubscribe (:topic ws-st) (:pid ws-st))
                   :ok)})

              (and restricted? (= p "/repl"))
              {:status 404 :resp-body "Not found"}

              (and (= m "POST") (= p "/repl"))
              (let [body (str (or (:body conn) ""))
                    res  (live/eval-code! session body)]
                {:status  (if (:ok res) 200 400)
                 :headers {"content-type" "application/json; charset=utf-8"}
                 :resp-body (ec.data.json/encode {:ok (:ok res) :text (:text res)})})

              :else
              (or (when-let [http (:http opts)] (http conn))
                  {:status  200
                   :headers {"content-type" "text/html; charset=utf-8"}
                   :resp-body (render-web-document session (some? (:new-view opts)))}))))
        ;; The owner's dev pin (pin a spot, say what is wrong, send it to an
        ;; agent) wraps the page in development, as for every Enchant server.
        pinned (if (and (not= "release" (ec.sys/env "BEAM_LISP_IMAGE"))
                        (not= "0" (ec.sys/env "BL_DEV_PIN")))
                 (try (ec.sys/ensure-loaded "live.dev-pin")
                      ((ec.ns/fetch "live.dev-pin" "wrap-plug") handler)
                      (catch _ handler))
                 handler)
        ;; who may use the page is decided before anything else answers
        gated (if (seq allowed)
                (fn [conn] (if (contains? allowed (get (:headers conn) "tailscale-user-login"))
                             (pinned conn)
                             {:status 403 :headers {"content-type" "text/plain"} :resp-body "Not yours."}))
                pinned)
        srv (ec.http/serve! host port gated)
        _ (when-let [world (:observe opts)]
            (add-watch world topic (fn [_ _ old next]
                                     (when (not= (:next-tx old) (:next-tx next))
                                       ((:notify! session))))))
        url (str "http://" host ":" (:port srv))
        handle {:server srv
                :session session :observe (:observe opts)
                :topic topic
                :port (:port srv)
                :url url}]
    (live/register-surface! session :web
                            {:kind :web
                             :url url
                             :port (:port srv)
                             :handle handle
                             :repaint! (fn [_force?] (push! @(:rev session)))})
    handle))

(defn stop-web! [web-handle]
  (when web-handle
    (live/stop-repl-server! (:repl-server web-handle))
    (when-let [world (:observe web-handle)] (remove-watch world (:topic web-handle)))
    (live/unsubscribe! (:session web-handle) :web-ws)
    (live/unregister-surface! (:session web-handle) :web)
    (ec.http/stop! (:id (:server web-handle)))
    :stopped))

;; ── CLI Arg Parser & Unified Multi-Target Entry Point ───────────────────────

(defn normalize-targets
  "Normalize target specification (`:tui`, `:gui`, `:web`, `:all`, `:gui,tui,web`,
   `\"gui,web\"`, or `[:gui :tui :web]`) into a deduplicated ordered vector of
   valid target keywords from `#{:gui :tui :web}`."
  [spec]
  (let [raw-items (cond
                    (vector? spec) spec
                    (seq? spec)    (vec spec)
                    (nil? spec)    [:tui]
                    :else          [spec])
        expanded  (reduce (fn [acc item]
                            (let [s (str/lower-case (if (keyword? item) (name item) (str item)))]
                              (reduce (fn [a part]
                                        (let [p (str/trim part)]
                                          (cond
                                            (empty? p) a
                                            (= p "all") (into a [:gui :tui :web])
                                            :else (conj a (keyword p)))))
                                      acc
                                      (str/split s ","))))
                          []
                          raw-items)
        deduped   (reduce (fn [acc t]
                            (if (some #(= % t) acc) acc (conj acc t)))
                          []
                          expanded)]
    (if (empty? deduped) [:tui] deduped)))

(defn parse-cli-args
  "Parse `--target gui|tui|web|all|gui,tui,web --port N --repl-port N --width W --height H --screenshot path --headless`."
  [args]
  (loop [xs (vec (or args [])) acc {:target :tui :targets nil :port 4040 :width 1080 :height 720}]
    (if (empty? xs)
      (let [ts (normalize-targets (or (:targets acc) (:target acc)))]
        (assoc acc :targets ts :target (first ts)))
      (let [a (first xs)
            r (subvec xs 1)]
        (cond
          (and (= a "--target") (seq r))
          (let [more (normalize-targets (first r))
                prev (or (:targets acc) [])
                ts   (normalize-targets (into prev more))]
            (recur (subvec r 1) (assoc acc :targets ts :target (first ts))))

          (and (= a "--port") (seq r))
          (recur (subvec r 1) (assoc acc :port (int (read-string (first r)))))

          (and (= a "--repl-port") (seq r))
          (recur (subvec r 1) (assoc acc :repl-port (int (read-string (first r)))))

          (and (= a "--repl-socket") (seq r))
          (recur (subvec r 1) (assoc acc :repl-socket (first r)))

          (and (= a "--width") (seq r))
          (recur (subvec r 1) (assoc acc :width (int (read-string (first r)))))

          (and (= a "--height") (seq r))
          (recur (subvec r 1) (assoc acc :height (int (read-string (first r)))))

          (and (= a "--screenshot") (seq r))
          (recur (subvec r 1) (assoc acc :screenshot (first r)))

          (= a "--headless")
          (recur r (assoc acc :headless true))

          (and (= a "--theme") (seq r))
          (recur (subvec r 1) (assoc acc :theme (keyword (first r))))

          (and (= a "--file") (seq r))
          (recur (subvec r 1) (assoc acc :file (first r)))

          (and (= a "--scale") (seq r))
          (recur (subvec r 1) (assoc acc :scale (double (read-string (first r)))))

          :else
          (recur r acc))))))

(defn run!
  "Run any portable Hiccup `app-spec` on one OR MULTIPLE targets simultaneously
   (`:tui`, `:gui`, `:web`, `:all`, or `[:gui :tui :web]`) sharing ONE live
   `ui.render.session` session and ONE `--repl-port N` socket REPL!"
  [app-spec opts]
  (let [targets (normalize-targets (or (:targets opts) (:target opts) :tui))
        valid?  (every? #(contains? #{:android :gui :tui :web} %) targets)]
    (when-not valid?
      (throw (str "ui.render.portable/run!: unknown target(s) " (pr-str targets))))
    (let [gui?    (boolean (some #(= % :gui) targets))
          tui?    (boolean (some #(= % :tui) targets))
          web?    (boolean (some #(= % :web) targets))
          primary (first targets)
          spec    (cond-> (assoc app-spec :target primary)
                    (:theme opts) (assoc :theme (:theme opts))
                    (:color-mode opts) (assoc :color-mode (:color-mode opts)))
          session (live/create-session spec)]
      (when (some #(= % :android) targets) (android/attach! session))
      (cond
        (= targets [:android])
        (do (when-let [port (:repl-port opts)]
              (android/start-repl! session port))
            session)

        ;; Headless single-frame GUI screenshot shortcut
        (and gui? (not tui?) (not web?) (:screenshot opts) (:headless opts))
        (gpu-gui/run! session opts)

        ;; Non-blocking web server mode (used by tests & REPL embedding)
        (and web? (not gui?) (not tui?) (:non-blocking opts))
        (let [w        (start-web! session opts)
              repl-srv (live/start-background-repl! {:port (:repl-port opts)
                                                     :socket (:repl-socket opts)} session)]
          (println (str "[ui.render.portable] Web server live at " (:url w)
                        (if (contains? opts :web-clicks) " (clicks only"
                          (str " (POST " (:url w) "/repl for live eval"))
                        (when (:repl-port opts) (str " | REPL tcp://127.0.0.1:" (:repl-port opts))) ")"))
          (assoc w :repl-server repl-srv))

        ;; Unified multiplexed event loop (1, 2, or ALL 3 surfaces on ONE REPL port!)
        :else
        (let [repl-srv (live/start-background-repl! {:port (:repl-port opts)
                                                     :socket (:repl-socket opts)} session)
              web-h    (when web? (start-web! session opts))
              gui-h    (when gui? (gpu-gui/attach! session (assoc opts :quiet? tui?)))
              _        (when (and (not tui?) (or web-h (> (count targets) 1)))
                         (println (str "[ui.render.portable] live targets=" (pr-str targets)
                                       (when web-h (str " | Web " (:url web-h)))
                                       (when (:repl-port opts) (str " | REPL tcp://127.0.0.1:" (:repl-port opts))))))
              tui-h    (when tui? (tui/attach! session opts))]
          (try
            (loop []
              (let [now-ms   (ec.core.time/monotonic)
                    rep-wait (when gui-h ((:poll-wait-ms gui-h) now-ms))
                    base-ms  (if gui-h 16 (if tui-h 25 50))
                    poll-ms  (if rep-wait (min base-ms (max 1 rep-wait)) base-ms)
                    pfds     (cond-> (vec (live/repl-poll-fds repl-srv))
                               gui-h (into ((:poll-fds gui-h)))
                               tui-h (into ((:poll-fds tui-h))))
                    ev       (ec.pty/poll [] pfds poll-ms)
                    _        (live/poll-repl-server! repl-srv session)
                    gui-res  (if gui-h ((:step! gui-h) ev) :ok)
                    tui-res  (if (and tui-h (not= gui-res :quit)) ((:step! tui-h) ev) :ok)]
                ;; Sync secondary surface immediately if primary mutated state on this tick
                (when (and gui-h (not= gui-res :quit) (not= tui-res :quit))
                  ((:repaint! gui-h) false))
                (if (or (= gui-res :quit) (= tui-res :quit))
                  :ok
                  (recur))))
            (finally
              ;; Restore terminal FIRST so cleanup/errors print normally!
              (when tui-h ((:close! tui-h)))
              (when gui-h ((:close! gui-h)))
              (when web-h (stop-web! web-h))
              (live/stop-repl-server! repl-srv))))))))
