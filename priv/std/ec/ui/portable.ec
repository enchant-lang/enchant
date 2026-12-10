;; Enchant Portable UI — Unified Multi-Target Runner (`ec.ui.portable`).
;;
;; Write ONE Hiccup + `:look` + Loom Parts/Motifs app and run or move it freely
;; across:
;;   - `:web`  -> Native HTTP + WebSocket live push + SSR + Loom CSS (`ec.surface`)
;;   - `:tui`  -> Interactive truecolor TUI (`ec.ui.tui`) over shared Flexbox layout
;;   - `:gui`  -> GPU-accelerated Vulkan SPIR-V + pure-Enchant Wayland window (`ec.ui.gpu-gui`)
;;
;; Every target shares the exact same `ec.ui.live` session, so ANY REPL eval
;; (in-process, TCP/Unix REPL socket, HTTP `POST /repl`, or in-app REPL bar)
;; updates ALL attached UIs immediately with zero hot-reload or restart!
(ns ec.ui.portable
  (:require [clojure.string :as str]
            [ec.surface    :as surface]
            [ec.ui.gpu-gui :as gpu-gui]
            [ec.ui.layout  :as layout]
            [ec.ui.live    :as live]
            [ec.ui.theme   :as theme]
            [ec.ui.tui     :as tui]))

;; ── Portable Hiccup -> Web HTML/CSS Compiler ────────────────────────────────

(defn- norm-web-tag [tag]
  (case tag
    :row    :div
    :stack  :div
    :box    :div
    :scroll :div
    :text   :span
    :badge  :span
    tag))

(defn- normalize-web-node [node]
  (cond
    (nil? node) nil
    (= node false) nil
    (or (string? node) (number? node)) (str node)
    (layout/element? node)
    (let [raw-tag (first node)
          attrs   (layout/attrs-of node)
          kids    (layout/children-of node)]
      (cond
        ;; Real HTML/CSS Progress Pill Track
        (= raw-tag :progress)
        (let [v   (max 0 (or (:value attrs) 0))
              mx  (max 1 (or (:max attrs) 100))
              pct (int (+ 0.5 (* 100.0 (min 1.0 (/ (* 1.0 v) mx)))))]
          [:div {:data-part "progress" :style "display:inline-flex;align-items:center;gap:8px;"}
           [:div {:style "width:88px;height:7px;border-radius:999px;background:var(--ec-sunken);border:1px solid var(--line-subtle);overflow:hidden;"}
            [:div {:style (str "height:100%;width:" pct "%;border-radius:999px;background:var(--lm-accent);")}]]
           (when (:caption attrs)
             [:span {:style "font:600 11px/1 ui-monospace,monospace;color:var(--ink-2);"} (str (:caption attrs))])])

        ;; Real Styled Checkbox with Checkmark
        (= raw-tag :checkbox)
        (let [chk? (boolean (:checked? attrs))
              k-s  (when-let [k (:key attrs)] (name k))]
          [:button {:type "button"
                    :data-part "check"
                    :id (when k-s (str "ec-" k-s))
                    :data-ev-click (when (:on-click attrs) (pr-str (:on-click attrs)))
                    :style "display:inline-flex;align-items:center;gap:9px;background:transparent;border:0;padding:3px 4px;text-align:left;"}
           [:span {:style (str "display:inline-flex;align-items:center;justify-content:center;width:16px;height:16px;border-radius:4px;font-size:11px;font-weight:700;"
                               (if chk?
                                 "background:#268a4e;color:#fff;border:1px solid #42b06c;"
                                 "background:var(--ec-field);color:transparent;border:1px solid var(--line-normal);"))}
            (if chk? "✓" "")]
           [:span {:style (if chk? "color:var(--ink-2);" "color:var(--ink);")} (str (or (:label attrs) ""))]])

        ;; Real Chevron Disclosure Button
        (= raw-tag :disclosure)
        (let [open? (boolean (:open? attrs))
              k-s   (when-let [k (:key attrs)] (name k))]
          [:button {:type "button"
                    :data-part "disclosure"
                    :id (when k-s (str "ec-" k-s))
                    :data-ev-click (when (:on-click attrs) (pr-str (:on-click attrs)))
                    :style "display:inline-flex;align-items:center;justify-content:center;width:22px;height:22px;border:0;background:transparent;color:var(--ink-3);padding:0;"}
           (if open? "▾" "▸")])

        ;; Floating Modal Dialog Overlay
        (= raw-tag :dialog)
        [:div {:style "position:fixed;inset:0;background:rgba(0,0,0,0.55);display:flex;align-items:flex-start;justify-content:center;padding-top:10vh;z-index:50;"}
         (into [:div {:style "width:min(560px,92vw);background:var(--ec-raised);border:1px solid var(--line-normal);border-radius:12px;padding:16px;box-shadow:0 24px 64px rgba(0,0,0,0.45);display:flex;flex-direction:column;gap:10px;"}]
               (vec (keep normalize-web-node kids)))]

        :else
        (let [tag       (norm-web-tag raw-tag)
              k-str     (when-let [k (or (:key attrs) (:id attrs))]
                          (if (keyword? k) (name k) (str k)))
              base-look (let [l (:look attrs)]
                          (cond
                            (and (= raw-tag :row) (nil? l)) [:row]
                            (and (= raw-tag :stack) (nil? l)) [:stack]
                            (and (= raw-tag :scroll) (nil? l)) [:stack {:grow true}]
                            :else l))
              a1        (-> (dissoc attrs :paint :flow :dir :surface :tone :ink :line :border
                                    :gap :pad :grow :align :justify :width :w :height :h
                                    :max-w :scroll :on-click :on-input :on-keydown.enter :value)
                            (cond->
                              base-look (assoc :look base-look)
                              k-str (assoc :data-key k-str :id (or (:id attrs) (str "ec-" k-str)))
                              (= raw-tag :scroll) (assoc :data-ec-scroll "1")
                              (:on-click attrs) (assoc :data-ev-click (pr-str (:on-click attrs)))
                              (:on-input attrs) (assoc :data-ev-input (pr-str (:on-input attrs)))
                              (:on-keydown.enter attrs) (assoc :data-ev-enter (pr-str (:on-keydown.enter attrs)))
                              (and (= tag :input) (contains? attrs :value)) (assoc :value (str (:value attrs)))))
              kids'     (if (and (= tag :textarea) (contains? attrs :value))
                          [(str (:value attrs))]
                          (vec (keep normalize-web-node kids)))]
          (into [tag a1] kids'))))
    :else (str node)))

(defn render-web-frame
  "Render `session` into `{:html s :css s :rev n :theme kw}` for SSR & live WS push."
  [session]
  (let [raw-tree (live/render-hiccup session :web)
        web-tree (normalize-web-node raw-tree)
        compiled (surface/compile-tree web-tree)
        th-css   (theme/theme->web-css @(:theme session))
        full-css (str th-css "\n" (or (:css compiled) ""))
        html     (ec.html/render (:tree compiled))]
    {:html  html
     :css   full-css
     :rev   @(:rev session)
     :theme @(:theme session)}))

(def ^:private web-client-js
  (str
    "(function(){\n"
    "  const root = document.getElementById('ec-live-root');\n"
    "  const styleEl = document.getElementById('ec-live-style');\n"
    "  const proto = location.protocol === 'https:' ? 'wss://' : 'ws://';\n"
    "  let ws = null;\n"
    "  function connect(){\n"
    "    ws = new WebSocket(proto + location.host + '/__ec/portable-ws');\n"
    "    ws.onmessage = function(ev){\n"
    "      try {\n"
    "        const msg = JSON.parse(ev.data);\n"
    "        if (msg.css != null) styleEl.textContent = msg.css;\n"
    "        if (msg.html != null) {\n"
    "          const act = document.activeElement;\n"
    "          const aid = act && act.id;\n"
    "          const s0 = act && typeof act.selectionStart === 'number' ? act.selectionStart : null;\n"
    "          const s1 = act && typeof act.selectionEnd === 'number' ? act.selectionEnd : null;\n"
    "          const st = act ? act.scrollTop : 0;\n"
    "          root.innerHTML = msg.html;\n"
    "          if (aid) {\n"
    "            const el = document.getElementById(aid);\n"
    "            if (el) {\n"
    "              el.focus();\n"
    "              if (s0 != null && el.setSelectionRange) { try { el.setSelectionRange(s0, s1); } catch(_){} }\n"
    "              el.scrollTop = st;\n"
    "            }\n"
    "          }\n"
    "        }\n"
    "      } catch(e) { console.error(e); }\n"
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
    "  root.addEventListener('keydown', function(e){\n"
    "    if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'k') { e.preventDefault(); send('click', '[:palette/toggle]', ''); return; }\n"
    "    if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'z') { e.preventDefault(); send('click', '[:history/undo]', ''); return; }\n"
    "    if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'y') { e.preventDefault(); send('click', '[:history/redo]', ''); return; }\n"
    "    if (e.key === 'Escape') { send('click', '[:palette/close]', ''); return; }\n"
    "    if (e.key === 'Enter') {\n"
    "      const el = e.target.closest('[data-ev-enter]');\n"
    "      if (el) { e.preventDefault(); send('enter', el.getAttribute('data-ev-enter'), el.value); }\n"
    "    }\n"
    "  });\n"
    "  connect();\n"
    "})();\n"))

(defn render-web-document
  "Full SSR HTML document for `session`."
  [session]
  (let [frame (render-web-frame session)
        title (or (:title session) "Enchant Portable App")]
    (str "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">"
         "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
         "<title>" title "</title>"
         "<style id=\"ec-live-style\">" (:css frame) "</style>"
         "</head><body>"
         "<div id=\"ec-live-root\">" (:html frame) "</div>"
         "<script>" web-client-js "</script>"
         "</body></html>")))

(defn- handle-web-event! [session msg]
  (let [kind (or (get msg "kind") (:kind msg))
        tstr (or (get msg "term") (:term msg))
        val  (or (get msg "value") (:value msg) "")]
    (when (and (string? tstr) (not (str/blank? tstr)))
      (let [term (try (read-string tstr) (catch _ nil))]
        (when term
          (let [ev (if (= kind "input")
                     (if (vector? term) (conj term val) [term val])
                     term)]
            (live/dispatch! session ev)))))))

(defonce ^:private web-topic-seq (atom 0))

(defn start-web!
  "Mount `session` as a live Web server (`ec.http/serve!` + `ec.ws/upgrade` +
   instant `ec.pubsub` push on every REPL eval!). Non-blocking: returns server map
   and registers `:web` in `(:surfaces session)` so it can run simultaneously
   alongside GUI and TUI on one shared REPL port."
  [session opts]
  (when (empty? (live/active-surfaces session))
    (swap! (:ui session) assoc :target :web))
  (let [host  (or (:host opts) "127.0.0.1")
        port  (or (:port opts) 4040)
        topic (str "ec.ui.portable/" (name (:id session)) "/" (swap! web-topic-seq inc))
        push! (fn [_rev]
                (let [f (render-web-frame session)]
                  (ec.pubsub/broadcast topic [:ec.ui/frame (ec.json/encode f)])))
        _     (live/subscribe! session :web-ws push!)
        handler
        (fn [conn]
          (let [p (:path conn)
                m (or (:method conn) "GET")]
            (cond
              (= p "/__ec/portable-ws")
              (ec.ws/upgrade
                conn
                {:init
                 (fn [_]
                   (let [pid (ec.proc/self)]
                     (ec.pubsub/subscribe topic pid)
                     {:pid pid :topic topic}))
                 :handle-in
                 (fn [[payload kind] ws-st]
                   (when (= kind :text)
                     (let [msg (try (ec.json/decode payload) (catch _ nil))]
                       (when (map? msg)
                         (handle-web-event! session msg))))
                   [:ok ws-st])
                 :handle-info
                 (fn [msg ws-st]
                   (if (and (vector? msg) (= (first msg) :ec.ui/frame))
                     [:push :text (second msg) ws-st]
                     [:ok ws-st]))
                 :terminate
                 (fn [_ ws-st]
                   (ec.pubsub/unsubscribe (:topic ws-st) (:pid ws-st))
                   :ok)})

              (and (= m "POST") (= p "/repl"))
              (let [body (str (or (:body conn) ""))
                    res  (live/eval-code! session body)]
                {:status  (if (:ok res) 200 400)
                 :headers {"content-type" "application/json; charset=utf-8"}
                 :resp-body (ec.json/encode {:ok (:ok res) :text (:text res)})})

              :else
              {:status  200
               :headers {"content-type" "text/html; charset=utf-8"}
               :resp-body (render-web-document session)})))
        srv (ec.http/serve! host port handler)
        url (str "http://" host ":" (:port srv))
        handle {:server srv
                :session session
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
   `ec.ui.live` session and ONE `--repl-port N` socket REPL!"
  [app-spec opts]
  (let [targets (normalize-targets (or (:targets opts) (:target opts) :tui))
        valid?  (every? #(contains? #{:gui :tui :web} %) targets)]
    (when-not valid?
      (throw (str "ec.ui.portable/run!: unknown target(s) " (pr-str targets))))
    (let [gui?    (boolean (some #(= % :gui) targets))
          tui?    (boolean (some #(= % :tui) targets))
          web?    (boolean (some #(= % :web) targets))
          primary (first targets)
          spec    (cond-> (assoc app-spec :target primary)
                    (:theme opts) (assoc :theme (:theme opts)))
          session (live/create-session spec)]
      (cond
        ;; Headless single-frame GUI screenshot shortcut
        (and gui? (not tui?) (not web?) (:screenshot opts) (:headless opts))
        (gpu-gui/run! session opts)

        ;; Non-blocking web server mode (used by tests & REPL embedding)
        (and web? (not gui?) (not tui?) (:non-blocking opts))
        (let [w        (start-web! session opts)
              repl-srv (live/start-repl-server! {:port (:repl-port opts)
                                                 :socket (:repl-socket opts)})]
          (println (str "[ec.ui.portable] Web server live at " (:url w)
                        " (POST " (:url w) "/repl for live eval"
                        (when (:repl-port opts) (str " | REPL tcp://127.0.0.1:" (:repl-port opts))) ")"))
          (assoc w :repl-server repl-srv))

        ;; Unified multiplexed event loop (1, 2, or ALL 3 surfaces on ONE REPL port!)
        :else
        (let [repl-srv (live/start-repl-server! {:port (:repl-port opts)
                                                 :socket (:repl-socket opts)})
              web-h    (when web? (start-web! session opts))
              gui-h    (when gui? (gpu-gui/attach! session (assoc opts :quiet? tui?)))
              _        (when (and (not tui?) (or web-h (> (count targets) 1)))
                         (println (str "[ec.ui.portable] live targets=" (pr-str targets)
                                       (when web-h (str " | Web " (:url web-h)))
                                       (when (:repl-port opts) (str " | REPL tcp://127.0.0.1:" (:repl-port opts))))))
              tui-h    (when tui? (tui/attach! session opts))]
          (try
            (loop []
              (let [now-ms   (ec.time/monotonic)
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
