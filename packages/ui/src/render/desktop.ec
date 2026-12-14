;; Enchant Portable UI — REPL Control & Visual Introspection API (`ui.render.desktop`).
;;
;; Aliased as `gui` inside every live REPL session (`--repl-port 7888`, in-app
;; REPL bar, `POST /repl`, or `ec repl`) so you or an agent can inspect, drive,
;; screenshot, and live-code any running GUI / TUI / Web app instantaneously:
;;
;;   (gui/screenshot "/tmp/shot.png")    ;; capture live PNG (or .ppm)
;;   (gui/click! :btn-cmd)               ;; click any widget by :key
;;   (gui/click-at! 240 120)             ;; click at pixel/cell coordinates
;;   (gui/type! "* TODO Ship it\n")      ;; type into focused editor/input
;;   (gui/key! :char "k" {:ctrl? true})  ;; send shortcut or special key
;;   (gui/focus! :org-editor)            ;; move focus by :key
;;   (gui/scroll! :preview-scroll 4)     ;; scroll a scrollable pane
;;   (gui/nodes)                         ;; list interactive/keyed layout nodes
;;   (gui/node :preview-panel)           ;; inspect exact rect, clip, text, attrs
;;   (gui/state) / (gui/swap! ...)       ;; inspect or mutate app state
;;   (gui/theme! :reactor)               ;; switch Loom theme live
;;   (gui/mode! :split)                  ;; switch layout mode live
;;   (gui/set-view! (fn [s] ...))        ;; hot-swap root view fn live
;;   (gui/stats)                         ;; window size, GPU info, focus, rev
(ns ^:native ui.render.desktop
  (:require [ec.system.realm.reload :as reload] [clojure.string       :as str]
            [ui.input.text         :as ed]
            [ui.render.desktop.gpu        :as gpu-gui]
            [ui.render.input         :as km]
            [ui.render.engine.layout         :as layout]
            [ui.internal.repl :as repl-client]
            [ui.render.session           :as live]
            [ui.render.appearance        :as appearance]
            [ui.style :as look]
            [ui.render.engine.scene :as scene]
            [ui.style.systems :as systems]
            [ui.render.portable       :as portable]
            [ui.render.terminal            :as tui]
            [ui.render.desktop.wayland :as wl]))

(defn- active-session! []
  (or (live/current-session)
      (throw "ui.render.desktop: no active live UI session")))

(defn- surface-of [sess]
  (when-let [sa (:surface sess)] @sa))

(defn- primary-target [sess]
  (or (:kind (surface-of sess)) (:target @(:ui sess)) :gui))

(defn- ensure-nodes
  "Inspect the attached target's last frame, or measure its headless projection."
  ([sess] (ensure-nodes sess (primary-target sess)))
  ([sess target]
   (let [sf (get (live/active-surfaces sess) target)
         nodes (when-let [a (:nodes-atom sf)] @a)]
     (if (seq nodes) nodes
       (let [tui? (= target :tui)
             theme @(:theme sess)
             scale (if-let [a (:scale-atom sf)] @a 1.0)
             metrics (if tui? (assoc layout/tui-metrics :theme theme)
                       (layout/gui-metrics-for (gpu-gui/active-style sess) scale theme))
             w (if-let [a (:w-atom sf)] @a (if tui? 110 1080))
             h (if-let [a (:h-atom sf)] @a (if tui? 32 720))]
         (let [ui @(:ui sess)]
           (layout/layout-in (live/render-hiccup sess target) [0 0 w h] (assoc metrics :interaction ui)
                             (:scrolls ui) (get-in ui [:page-offset target] 0))))))))

(defn gl-frame
  "Project the live view to a phone/Wayland GL display list and hit regions in logical pixels."
  [width height]
  (let [s (active-session!)]
    (scene/gl-frame (live/render-hiccup s :gui) width height @(:theme s)
                    (assoc @(:ui s) :color-mode (appearance/native-mode s)
                           :document-scroll (get-in @(:ui s) [:page-offset :gui] 0)))))

(defn repaint!
  "Force an immediate synchronous repaint of ALL attached surfaces (GUI + TUI + Web)."
  []
  (let [sess (active-session!)]
    (live/touch! sess)
    (live/repaint-all! sess true)
    {:ok true :surfaces (vec (keys (live/active-surfaces sess))) :rev @(:rev sess)}))

;; ── Screenshots (PNG & PPM) ─────────────────────────────────────────────────

(defn screenshot
  "Capture the current live GUI framebuffer to `path` (`.png` or `.ppm`).
   If the live runtime hasn't painted a framebuffer yet (e.g. TUI/Web/headless),
   renders a fresh GPU frame at the current or given `[width height]`."
  ([path] (screenshot path {}))
  ([path opts]
   (let [sess (active-session!)
         sf   (surface-of sess)
         p    (str path)
         png? (str/ends-with? (str/lower-case p) ".png")]
     (if-let [shot-fn (:screenshot! sf)]
       (shot-fn p)
       (if-let [fb (:fb-id sf)]
         (do
           (when-let [rp (:repaint! sf)] (rp true))
           (if png? (ec.gfx/write-png fb p) (ec.gfx/write-ppm fb p))
           {:ok true :path p :w (when-let [wa (:w-atom sf)] @wa) :h (when-let [ha (:h-atom sf)] @ha)
            :format (if png? :png :ppm) :live-fb? true :rev @(:rev sess)})
         (let [w   (or (:width opts) 1080)
               h   (or (:height opts) 720)
               sc  (or (:scale opts) 1.0)
               out (gpu-gui/render-headless sess {:width w :height h :scale sc :screenshot p})]
           {:ok true :path p :w (:w out) :h (:h out)
            :logical-w w :logical-h h :scale (:scale out)
            :format (if png? :png :ppm)
            :live-fb? false :gpu (:gpu out) :rev @(:rev sess)}))))))

(defn snapshot-tui
  "Capture the current app rendered as plain TUI text (cols × rows)."
  ([] (snapshot-tui 110 30))
  ([cols rows]
   (:text (tui/render-headless (active-session!) cols rows))))

;; ── Layout & Tree Introspection ─────────────────────────────────────────────

(defn nodes
  "List all keyed or interactive nodes currently on screen with their rects."
  []
  (let [sess (active-session!)
        ns   (ensure-nodes sess)]
    (vec (keep (fn [nd]
                 (when (or (:key nd) (:interactive? nd))
                   {:key (:key nd)
                    :tag (:tag nd)
                    :kind (:kind nd)
                    :rect (:rect nd)
                    :clip (:clip nd)
                    :interactive? (:interactive? nd)
                    :text (:text nd)}))
               ns))))

(defn node
  "Inspect a single laid-out node by `:key`."
  [k]
  (let [sess (active-session!)
        ns   (ensure-nodes sess)]
    (when-let [nd (tui/find-node-by-key ns k)]
      (select-keys nd [:key :tag :kind :rect :inner :clip :inner-clip
                       :interactive? :text :value :lines :scroll-y]))))

(defn- web-part [tree k]
  (when (layout/element? tree)
    (let [node (layout/portable-node tree) attrs (layout/attrs-of node)]
      (if (= k (or (:key attrs) (:id attrs))) {:attrs attrs}
        (some (fn [child] (web-part child k)) (layout/children-of node))))))

(defn explain
  "Inspect a keyed part on :gui, :tui, :android or :web. Native targets include the measured
   rect. Web reports server-declared facts from its Hiccup tree."
  ([k] (explain k (primary-target (active-session!))))
  ([k target]
   (let [sess (active-session!)
         nd (case target
              :web (web-part (live/render-hiccup sess :web) k)
              (if (contains? #{:gui :tui :android} target)
                (tui/find-node-by-key (ensure-nodes sess target) k)
                (throw (str "unknown UI target " target))))]
     (when-let [id (:data-part (:attrs nd))]
       (let [match (or (get-in nd [:ir :loom])
                       (let [part (keyword id) facts (layout/part-facts (:attrs nd))
                             sys (systems/by-id @(:theme sess))]
                         (assoc (look/inspect part facts (:skin sys) (:viewport-width nd))
                                :part part :facts facts :theme (:id sys))))]
         (cond-> (assoc match :key k :target target)
           (:rect nd) (assoc :rect (:rect nd))))))))

(defn hit
  "Return the topmost interactive node at `(x, y)`."
  [x y]
  (let [sess (active-session!)
        nd   (layout/hit-test (ensure-nodes sess) x y)]
    (when nd
      (select-keys nd [:key :tag :kind :rect :interactive? :text]))))

(defn tree
  "Return the raw current Hiccup tree evaluated from `:view`."
  []
  (live/render-hiccup (active-session!)))

;; ── Interactive Input Injection (Clicks, Typing, Keys, Scroll, Focus) ───────

(defn- send-ui-event! [sess ev]
  (let [sf  (surface-of sess)
        ns  (ensure-nodes sess)
        h   (or (:handle-event! sf)
                (fn [e]
                  (if (= (:target @(:ui sess)) :tui)
                    (tui/handle-input-event! sess ns e)
                    (gpu-gui/handle-gui-event! sess ns e))))
        res (h ev)]
    (when-let [rp (:repaint! sf)] (rp true))
    res))

(defn click-at!
  "Inject a pointer click at `(x, y)` and repaint immediately."
  [x y]
  (let [sess (active-session!)
        nd   (layout/hit-test (ensure-nodes sess) x y)]
    (send-ui-event! sess {:type :mouse :action :down :x x :y y})
    (send-ui-event! sess {:type :mouse :action :up :x x :y y})
    {:ok true :x x :y y :hit (when nd (:key nd)) :rev @(:rev sess)}))

(defn click!
  "Click a widget by its `:key` (at the center of its laid-out rect) and repaint."
  [k]
  (let [nd (node k)]
    (if-not nd
      {:ok false :error (str "no node with key " (pr-str k))}
      (let [[x y w h] (:rect nd)
            cx (+ x (quot (max 1 w) 2))
            cy (+ y (quot (max 1 h) 2))]
        (click-at! cx cy)))))

(defn focus!
  "Move keyboard focus to the node with `:key`."
  [k]
  (let [sess (active-session!)]
    (live/focus! sess k)
    (repaint!)
    {:ok true :focus k}))

(defn hover!
  "Set pointer hover state to `:key` (or `nil` to clear)."
  [k]
  (let [sess (active-session!)]
    (swap! (:ui sess) assoc :hover k)
    (repaint!)
    {:ok true :hover k}))

(defn scroll!
  "Scroll a scrollable pane `:key` by `delta` lines (positive = down, negative = up)."
  [k delta]
  (let [sess (active-session!)]
    (swap! (:ui sess) update-in [:scrolls k] (fn [v] (max 0 (+ (or v 0) delta))))
    (repaint!)
    {:ok true :key k :scroll-y (get-in @(:ui sess) [:scrolls k])}))

(defn key!
  "Inject a key event:
     (gui/key! :enter)
     (gui/key! :backspace)
     (gui/key! :char \"k\" {:ctrl? true})"
  ([k] (key! k nil {}))
  ([k ch] (key! k ch {}))
  ([k ch opts]
   (let [sess (active-session!)
         ev   (merge {:type :key :key k :ctrl? false}
                     (when (some? ch) {:ch (str ch)})
                     (or opts {}))]
     (send-ui-event! sess ev)
     {:ok true :event ev :rev @(:rev sess)})))

(defn type!
  "Type a string character-by-character into the currently focused `:textarea` or `:input`."
  [s]
  (let [sess (active-session!)
        src  (str (or s ""))
        n    (count src)]
    (loop [i 0]
      (when (< i n)
        (let [ch (subs src i (inc i))]
          (if (= ch "\n")
            (send-ui-event! sess {:type :key :key :enter})
            (send-ui-event! sess {:type :key :key :char :ch ch :ctrl? false})))
        (recur (inc i))))
    {:ok true :typed n :focus (:focus @(:ui sess)) :rev @(:rev sess)}))

;; ── Direct State, Theme, Mode & Live View Control ───────────────────────────

(defn state [] @(:state (active-session!)))

(defn swap-state!
  "Apply `(apply swap! state-atom f args)` and immediately repaint."
  [f & args]
  (let [sess (active-session!)
        nxt  (apply swap! (:state sess) f args)]
    (repaint!)
    nxt))

(defn dispatch!
  "Dispatch a closed portable event term (e.g. `[:org/toggle-todo 3]`) and repaint."
  [ev]
  (let [sess (active-session!)
        res  (live/dispatch! sess ev)]
    (repaint!)
    res))

(defn theme!
  "Switch the active Loom theme live (`:loom`, `:ledger`, or `:reactor`)."
  [th]
  (live/set-theme! (active-session!) th)
  (repaint!)
  {:ok true :theme th})

(defn mode!
  "Switch workspace mode (`:split`, `:edit`, or `:preview`)."
  [m]
  (dispatch! [:mode/set m])
  {:ok true :mode m})

(defn style!
  "Switch rendering style live (`:modern` shadcn/TrueType or `:retro` 8x8 pixel art)."
  [st]
  (let [sess (active-session!)]
    (swap! (:ui sess) assoc :style st)
    (swap! (:state sess) assoc :style st)
    (repaint!)
    {:ok true :style st}))

(defn scale!
  "Override HiDPI buffer scale factor live (e.g. `1.0`, `1.5`, `2.0`)."
  [sc]
  (let [sess (active-session!)
        sf   (surface-of sess)]
    (if-let [set-sc (:set-scale! sf)]
      (do (set-sc (double sc)) {:ok true :scale (double sc)})
      {:ok false :error "active surface does not support dynamic scale"})))

(def ^:private core-ui-files
  ["packages/ui/src/components.ec"
   "packages/ui/src/patterns.ec"
   "packages/ui/src/style/theme.ec"
   "packages/ui/src/input/org.ec"
   "packages/ui/src/render/engine/layout.ec"
   "packages/ui/src/render/engine/region.ec"
   "packages/ui/src/render/engine/scene.ec"
   "packages/ui/src/input/text.ec"
   "packages/ui/src/render/input.ec"
   "packages/ui/src/components/portable.ec"
   "packages/ui/src/patterns/keyboard.ec"
   "packages/ui/src/render/desktop/wayland.ec"
   "packages/ui/src/render/terminal.ec"
   "packages/ui/src/render/desktop/gpu.ec"])

(defn reload!
  "Hot-reload UI and/or app `.ec` source files LIVE inside the running window
   with ZERO restart, preserving live session state, editor history, keymap,
   and Wayland connection, then repainting immediately.
   Usage:
     (gui/reload!)                                 ;; reload all core UI modules
     (gui/reload! \"packages/ui/src/render/engine/layout.ec\")     ;; reload one or more files"
  [& paths]
  (let [sess   (active-session!)
        sf     (surface-of sess)
        files  (if (seq paths) (vec paths) core-ui-files)
        receipt (reload/reload-files! files)]
    (reset! ed/SHAPED-CACHE {})
    (try (gpu-gui/invalidate-caches!) (catch _ nil))
    (when-let [wlc (:wlc sf)]
      (swap! wlc assoc :cursor-shape nil))
    (repaint!)
    (assoc receipt :rev @(:rev sess))))

(defn bind-key!
  "Live-bind a key chord (e.g. `\"ctrl-l\"`) in context (`:global`, `:editor`, `:input`, `:palette`)
   to an action keyword or event vector — immediately active with zero restart!"
  [ctx chord action]
  (km/bind! ctx chord action))

(defn keymap
  "Inspect the live layered GPUI-style keymap."
  []
  (km/list-bindings))

(defn set-view!
  "Hot-swap the root view function `(fn [state] hiccup)` live and repaint immediately."
  [f]
  (live/set-view! (active-session!) f)
  (repaint!)
  {:ok true :rev @(:rev (active-session!))})

(defn surfaces
  "Inspect all surfaces currently attached to the live session (GUI, TUI, and/or Web)."
  []
  (let [sess (active-session!)
        sfs  (live/active-surfaces sess)]
    (reduce (fn [acc [k sf]]
              (assoc acc k
                     (case k
                       :gui {:w (when-let [a (:w-atom sf)] @a)
                             :h (when-let [a (:h-atom sf)] @a)
                             :scale (when-let [a (:scale-atom sf)] @a)}
                       :tui {:cols (when-let [a (:w-atom sf)] @a)
                             :rows (when-let [a (:h-atom sf)] @a)}
                       :web {:url (:url sf) :port (:port sf)}
                       {:kind k})))
            {}
            sfs)))

(defn web-start!
  "Attach a live Web server to the CURRENT running session right from the REPL
   (so GUI/TUI + Web share the exact same live state & REPL port!)."
  ([] (web-start! 4040))
  ([port]
   (let [sess (active-session!)]
     (if-let [existing (get (live/active-surfaces sess) :web)]
       {:ok true :already-running? true :url (:url existing) :port (:port existing)}
       (let [h (portable/start-web! sess {:port port})]
         {:ok true :url (:url h) :port (:port h) :surfaces (vec (keys (live/active-surfaces sess)))})))))

(defn web-stop!
  "Detach and stop the Web server attached to the current live session."
  []
  (let [sess (active-session!)]
    (if-let [wsf (get (live/active-surfaces sess) :web)]
      (do
        (portable/stop-web! (:handle wsf))
        {:ok true :stopped true :surfaces (vec (keys (live/active-surfaces sess)))})
      {:ok false :error "no :web surface attached"})))

(defn stats
  "Return live diagnostics for the running UI session (including all attached surfaces)."
  []
  (let [sess (active-session!)
        sf   (surface-of sess)
        ui   @(:ui sess)]
    {:id        (:id sess)
     :target    (or (:kind sf) (:target ui))
     :surfaces  (surfaces)
     :width     (when-let [wa (:w-atom sf)] @wa)
     :height    (when-let [ha (:h-atom sf)] @ha)
     :logical-w (when-let [lwa (:lw-atom sf)] @lwa)
     :logical-h (when-let [lha (:lh-atom sf)] @lha)
     :scale     (when-let [sca (:scale-atom sf)] @sca)
     :theme     @(:theme sess)
     :style     (or (:style @(:state sess)) :modern)
     :focus     (:focus ui)
     :rev       @(:rev sess)
     :nodes     (count (or (when-let [na (:nodes-atom sf)] @na) []))}))

(defn help []
  {:commands
   ["(gui/screenshot \"/tmp/shot.png\")"
    "(gui/snapshot-tui 110 30)"
    "(gui/surfaces) / (gui/web-start! 4040) / (gui/web-stop!)"
    "(gui/nodes) / (gui/node :key) / (gui/explain :key) / (gui/hit x y) / (gui/tree)"
    "(gui/click! :key) / (gui/click-at! x y)"
    "(gui/focus! :key) / (gui/hover! :key) / (gui/scroll! :key delta)"
    "(gui/type! \"text\") / (gui/key! :enter) / (gui/key! :char \"k\" {:ctrl? true})"
    "(gui/state) / (gui/swap-state! assoc :theme :reactor) / (gui/dispatch! [:ev ...])"
    "(gui/theme! :loom|:ledger|:reactor) / (gui/style! :modern|:retro) / (gui/scale! 1.5) / (gui/mode! :split|:edit|:preview)"
    "(gui/reload!) / (gui/reload! \"packages/ui/src/render/engine/layout.ec\")"
    "(gui/bind-key! :editor \"ctrl-l\" :editor/select-line) / (gui/keymap)"
    "(gui/set-view! (fn [s] ...)) / (gui/repaint!) / (gui/stats)"]})

;; ── Remote TCP REPL Client Helper (e.g. from Enchant MCP `enchant_probe`) ───

(defn remote-eval [& args] (apply repl-client/eval! args))
