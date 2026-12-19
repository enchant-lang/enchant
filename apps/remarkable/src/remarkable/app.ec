(ns remarkable.app
  "Enchant Paper Tablet & Emulator Runtime (`remarkable.app`).

   Combines:
     - Xochitl-grade display backend auto-selection (`rm2fb` / `mxcfb` true
       per-rect waveforms, AppLoad `qtfb` with zero double-flash + Bayer4
       dither, or headless browser mirror).
     - 12ms `:du` live stylus streaming + selective `:gl16` pen-up settle.
     - Marker Plus eraser tail (`BTN_TOOL_RUBBER`) + palm rejection.
     - 1-tap Bullet Journal signifiers + proofreader gestures (`✓ — > ○`)
       backed by durable Datom (`datom.store.durable`) and O(Δ) DBSP."
  (:require [clojure.string :as str]
            [datom :as d]
            [remarkable.bujo :as bujo]
            [remarkable.eink :as eink]
            [remarkable.ink :as ink]
            [remarkable.ocr :as ocr]
            [remarkable.org :as porg]
            [remarkable.rm-format :as rmf]
            [remarkable.store :as store]
            [remarkable.ui-tablet :as uit]
            [ui.render.delta :as delta]))

;; ── Linux evdev Constants ────────────────────────────────────────────────

(def ev-syn 0)
(def syn-report 0)
(def syn-dropped 3)
(def ev-key 1)
(def ev-abs 3)
(def btn-tool-pen 0x140)
(def btn-tool-rubber 0x141)
(def btn-touch 0x14a)
(def abs-x 0x00)
(def abs-y 0x01)
(def abs-pressure 0x18)
(def abs-distance 0x19)
(def abs-mt-slot 0x2f)
(def abs-mt-x 0x35)
(def abs-mt-y 0x36)
(def abs-mt-tracking-id 0x39)

(defonce *runtime* (atom nil))
(defonce *pen-pressure-threshold* (atom 0.01))
(defonce *pen-max-contact-dist* (atom nil))

(defn- env [k default]
  (let [v (ec.sys/env k)]
    (if (or (nil? v) (= v "")) default v)))

(defn- env-int [k default]
  (let [v (ec.sys/env k)]
    (if (or (nil? v) (= v "")) default (parse-long v))))

;; ── Evdev Decoders (Pen + Marker Plus Eraser Tail + Capacitive Touch) ────

(defn scale-axis [val bounds span]
  (if (and bounds (> (second bounds) (first bounds)))
    (let [[mn mx] bounds
          clamped (min mx (max mn val))]
      (quot (* (- clamped mn) (dec span)) (- mx mn)))
    val))

(defn touch-step [tr [kind code value] w h flip-y? abs-bounds]
  (cond
    (= kind ev-abs)
    (cond
      (= code abs-mt-slot) [(assoc tr :slot value) nil]
      (and (:slot tr) (pos? (:slot tr))) [tr nil]
      (= code abs-mt-x)
      (let [sx (scale-axis value (:mt-x abs-bounds) w)]
        [(cond-> (assoc tr :x sx) (nil? (:x0 tr)) (assoc :x0 sx)) nil])
      (= code abs-mt-y)
      (let [sy0 (scale-axis value (:mt-y abs-bounds) h)
            sy (if flip-y? (- (dec h) sy0) sy0)]
        [(cond-> (assoc tr :y sy) (nil? (:y0 tr)) (assoc :y0 sy)) nil])
      (= code abs-mt-tracking-id)
      (if (neg? value)
        (if (and (:x tr) (:y tr))
          (let [dx (- (:x tr) (or (:x0 tr) (:x tr)))
                dy (- (:y tr) (or (:y0 tr) (:y tr)))]
            [{} (cond
                  (and (> (abs dx) 120) (> (abs dx) (* 2 (abs dy))))
                  [:swipe (if (neg? dx) :next :prev)]
                  (and (< (abs dx) 38) (< (abs dy) 38))
                  [:tap (:x tr) (:y tr)]
                  :else nil)])
          [{} nil])
        [(assoc tr :down? true) nil])
      :else [tr nil])
    :else [tr nil]))

(defn pen-step
  "Decode Wacom EMR stylus packet into `:stroke-start`/`:stroke-pt`/`:stroke-end`
   or `:erase-pt` when the Marker Plus eraser tail (`BTN_TOOL_RUBBER`) is active."
  [tr [kind code value] w h abs-bounds]
  (cond
    (and (= kind ev-key) (or (= code btn-tool-pen) (= code btn-tool-rubber)))
    (if (pos? value)
      [(assoc tr :in-range? true :eraser? (= code btn-tool-rubber)) []]
      (let [acts (cond-> []
                   (:started? tr) (conj [:stroke-end])
                   (:in-range? tr) (conj [:hover-end]))]
        [(assoc tr :in-range? false :btn-touch? false :started? false
                :eraser? false :raw-p 0 :raw-dist nil :mode :out)
         acts]))

    (and (= kind ev-key) (= code btn-touch))
    (if (pos? value)
      [(assoc tr :btn-touch? true) []]
      [(assoc tr :btn-touch? false :started? false :raw-p 0
              :mode (if (:in-range? tr) :hover :out))
       (if (:started? tr) [[:stroke-end]] [])])

    (= kind ev-abs)
    (cond
      (= code abs-x) [(assoc tr :raw-x value) []]
      (= code abs-y) [(assoc tr :raw-y value) []]
      (= code abs-pressure) [(assoc tr :raw-p value) []]
      (= code abs-distance) [(assoc tr :raw-dist value) []]
      :else [tr []])

    (and (= kind ev-syn) (= code syn-dropped))
    [(assoc tr :btn-touch? false :started? false :raw-p 0 :raw-dist nil :dropped? true
            :mode (if (:in-range? tr) :hover :out))
     (if (:started? tr) [[:stroke-end]] [])]

    (and (= kind ev-syn) (= code syn-report))
    (let [has-xy? (and (some? (:raw-x tr)) (some? (:raw-y tr)))
          xb (:x abs-bounds) yb (:y abs-bounds)
          x-span (if xb (- (second xb) (first xb)) 0)
          y-span (if yb (- (second yb) (first yb)) 0)
          rotated? (and (< w h) (> x-span y-span) (pos? y-span))
          sx (when has-xy?
               (if rotated? (scale-axis (:raw-y tr) yb w) (scale-axis (:raw-x tr) xb w)))
          sy (when has-xy?
               (if rotated? (- (dec h) (scale-axis (:raw-x tr) xb h)) (scale-axis (:raw-y tr) yb h)))
          p-bounds (:pressure abs-bounds)
          has-p? (and p-bounds (some? (:raw-p tr)) (> (second p-bounds) (first p-bounds)))
          p-min (if has-p? (first p-bounds) 0)
          p-span (if has-p? (- (second p-bounds) p-min) 0)
          p-thresh @*pen-pressure-threshold*
          p-on (if has-p? (+ p-min (max 1 (int (* p-thresh p-span)))) 0)
          p-off (if has-p? (+ p-min (max 1 (int (* 0.5 p-thresh p-span)))) 0)
          press-ok? (if has-p?
                      (if (:started? tr) (>= (:raw-p tr) p-off) (>= (:raw-p tr) p-on))
                      true)
          max-dist @*pen-max-contact-dist*
          dist-ok? (or (nil? max-dist) (nil? (:raw-dist tr)) (<= (:raw-dist tr) max-dist))
          contact? (and has-xy? (:btn-touch? tr) dist-ok? press-ok?)]
      (if contact?
        (if (:eraser? tr)
          [(assoc tr :started? true :mode :erase :sx sx :sy sy) [[:erase-pt sx sy]]]
          (let [p (if has-p?
                    (max 0.2 (min 1.3 (/ (double (- (:raw-p tr) p-min)) (double p-span))))
                    0.85)]
            (if (:started? tr)
              [(assoc tr :mode :contact :sx sx :sy sy) [[:stroke-pt sx sy p]]]
              [(assoc tr :started? true :mode :contact :sx sx :sy sy) [[:stroke-start sx sy p]]])))
        (let [end-acts (if (:started? tr) [[:stroke-end]] [])]
          (if (and has-xy? (or (:in-range? tr) (and (some? (:raw-dist tr)) (pos? (:raw-dist tr)))))
            [(assoc tr :started? false :in-range? true :mode :hover :sx sx :sy sy)
             (conj end-acts [:hover sx sy (or (:raw-dist tr) 0)])]
            [(assoc tr :started? false :mode :out) end-acts]))))

    :else [tr []]))

(defn pen-step-batch [init-tr evs w h abs-bounds]
  (let [n (count evs)]
    (loop [i 0 tr init-tr acts [] drops 0]
      (if (>= i n)
        [tr acts drops]
        (let [ev (nth evs i) kind (nth ev 0) code (nth ev 1)]
          (if (and (= kind ev-abs) (not= code abs-x) (not= code abs-y)
                   (not= code abs-pressure) (not= code abs-distance))
            (recur (inc i) tr acts drops)
            (let [[tr2 a2] (pen-step tr ev w h abs-bounds)
                  dropped? (:dropped? tr2)
                  tr3 (if dropped? (dissoc tr2 :dropped?) tr2)]
              (recur (inc i) tr3 (if (seq a2) (into acts a2) acts) (if dropped? (inc drops) drops)))))))))

;; ── Display Backend Discovery (Xochitl-Grade First!) ─────────────────────

(defn open-panel!
  "Select the highest-control EPD backend available:
     - When `QTFB_KEY` or `QTFB_SHIM_KEY` is set (AppLoad launch), connect
       directly to AppLoad's `qtfb` socket so the allocated window initializes
       immediately.
     - Otherwise try direct `rm2fb` (`/dev/shm/swtfb.01`) -> `qtfb` -> `mxcfb` (`/dev/fb0`)."
  []
  (when-not (= "1" (env "EC_RM_HEADLESS" "0"))
    (let [pref (str/lower-case (env "EC_RM_BACKEND" "auto"))
          fmt (env "EC_RM_FORMAT" "rm2fb")
          sock (env "EC_RM_SOCKET" "/tmp/qtfb.sock")
          qtfb-env (or (ec.sys/env "QTFB_KEY") (ec.sys/env "QTFB_SHIM_KEY"))
          key (env-int "QTFB_KEY" (env-int "QTFB_SHIM_KEY" 245209899))
          w-env (ec.sys/env "EC_RM_WIDTH")
          connect-qtfb (fn []
                         (if (and w-env (not= w-env ""))
                           (ec.rm/connect key fmt sock (parse-long w-env))
                           (ec.rm/connect key fmt sock)))]
      (cond
        (= pref "rm2fb") (ec.rm/connect-rm2fb)
        (= pref "mxcfb") (ec.rm/connect-mxcfb "/dev/fb0")
        (or (= pref "qtfb") (and qtfb-env (not= qtfb-env "")))
        (connect-qtfb)
        :else
        (or (when (ec.io.files/file? "/dev/shm/swtfb.01")
              (try (ec.rm/connect-rm2fb) (catch _ nil)))
            (try (connect-qtfb) (catch _ nil))
            (when (ec.io.files/file? "/dev/fb0")
              (try (ec.rm/connect-mxcfb "/dev/fb0") (catch _ nil))))))))

(defn- make-panel-sink [panel]
  (let [per-rect? (boolean (:per-rect-waveforms? panel))
        pid (:id panel)]
    {:id :eink-panel
     :slots 1
     :max-rects 16
     :full-refresh-after 28
     :present! (fn [fb _w _h _copy damage full? _slot]
                 (if (or full? (= damage :all))
                   (let [wf (eink/schedule-waveform (if full? :clean-refresh :page-turn) per-rect?)]
                     (ec.rm/present pid fb wf)
                     (when (and full? (not per-rect?))
                       ;; Only request hardware flash on explicit Clean, NEVER double-flashing!
                       (try (ec.rm/full-refresh pid) (catch _ nil))))
                   (let [wf (eink/schedule-waveform :ui-delta per-rect?)]
                     (doseq [[x y dw dh] damage]
                       (ec.rm/present pid fb x y dw dh wf)))))}))

(defn- make-ws-sink [cid color?]
  (let [ws-mode (if color? :rgb :grey)]
    {:id [:ws cid]
     :slots 1
     :max-rects 16
     :present! (fn [fb w h _copy damage full? _slot]
                 (if (or full? (= damage :all))
                   (ec.ws/send-frame cid fb 0 0 w h ws-mode)
                   (doseq [[x y dw dh] damage]
                     (ec.ws/send-frame cid fb x y dw dh ws-mode))))}))

;; ── Action Dispatcher ────────────────────────────────────────────────────

(defn current-doc-key [st]
  (case (:view st)
    :bujo     (str "bujo:" (name (or (:horizon st) :today)))
    :notebook (or (:file (:doc st)) "notebook")
    :scratch  "scratch"
    "library"))

(defn- list-notebooks [dir]
  (if (and dir (ec.io.files/dir? dir))
    (->> (ec.io.files/ls dir)
         (map str)
         (filter #(or (str/ends-with? % ".ec.org") (str/ends-with? % ".ec")))
         sort
         vec)
    []))

(defn- load-doc-file [dir f]
  (let [p (str dir "/" f)
        src (if (ec.io.files/file? p) (ec.io.files/read p) "")]
    (assoc (porg/parse-doc p src) :file f)))

(defn- scan-meta [dir apps]
  (reduce (fn [m f]
            (let [d (load-doc-file dir f)]
              (assoc m f {:title (:title d) :subtitle (:subtitle d)})))
          {} apps))

(defn apply-action!
  "Pure-ish UI action handler for both tablet taps/gestures and companion controls."
  [state-atom store-h ink-h apps-dir action]
  (let [kind (first action)
        st @state-atom]
    (case kind
      :toggle-rail
      (swap! state-atom update :rail-open? not)

      :nav
      (let [target (second action)]
        (case target
          :bujo    (swap! state-atom assoc :view :bujo :page 0 :tame-open? false)
          :library (let [apps (list-notebooks apps-dir)
                         pdfs (filterv #(not (str/blank? (or (:prism/pdf-name %) "")))
                                       (store/entities-with (store/db store-h) :prism/id))]
                     (swap! state-atom assoc :view :library :apps apps :meta (scan-meta apps-dir apps)
                            :done-pdfs pdfs :page 0 :tame-open? false))
          :scratch (swap! state-atom assoc :view :scratch :page 0 :tame-open? false)
          nil))

      :bujo-horizon
      (swap! state-atom assoc :horizon (second action) :page 0)

      :bujo-cycle
      (bujo/cycle-state! store-h (second action))

      :bujo-top3
      (bujo/toggle-top3! store-h (second action))

      :bujo-migrate
      (bujo/migrate-bullet! store-h (second action))

      :bujo-add
      (bujo/rapid-add! store-h (second action) (or (:horizon st) :today) "Sanctuary")

      :toggle-tame
      (swap! state-atom update :tame-open? not)

      :tame-act
      (bujo/tame-act! store-h (second action) (nth action 2))

      :lib-tab
      (let [tab (second action)]
        (if (and (= tab :xochitl) (nil? (:xochitl-docs st)))
          (let [xdir (env "EC_RM_XOCHITL_DIR" "/home/root/.local/share/remarkable/xochitl")]
            (swap! state-atom assoc :lib-tab tab :xochitl-docs (rmf/scan-xochitl-library xdir)))
          (swap! state-atom assoc :lib-tab tab)))

      :open-notebook
      (let [f (second action)
            doc (load-doc-file apps-dir f)]
        (reset! porg/*active-doc* doc)
        (swap! state-atom assoc :view :notebook :doc doc :page 0))

      :open-xochitl
      (let [d (second action)]
        (when (= (:format d) :rm)
          (swap! state-atom assoc :view :scratch :page 0)))

      :cycle-tool
      (swap! state-atom update :tool uit/next-pen-tool)

      :toggle-eraser
      (swap! state-atom update :tool #(if (= % :eraser) :fineliner :eraser))

      :toggle-template
      (swap! state-atom update :sheet-template #(if (= % :dots) :lined :dots))

      :undo
      (when (ink/undo! ink-h (current-doc-key st) (:page st))
        (swap! state-atom update :ink-rev (fnil inc 0)))

      :redo
      (when (ink/redo! ink-h (current-doc-key st) (:page st))
        (swap! state-atom update :ink-rev (fnil inc 0)))

      :clear-scratch
      (do (ink/clear-page! ink-h "scratch" 0)
          (swap! state-atom update :ink-rev (fnil inc 0)))

      :clean-refresh
      (swap! state-atom assoc :force-full? true)

      :page-delta
      (if (= (:view st) :bujo)
        (let [hs [:today :weekly :monthly :future]
              idx (or (first (keep-indexed #(when (= %2 (:horizon st)) %1) hs)) 0)
              nxt (nth hs (mod (+ idx (second action)) (count hs)))]
          (swap! state-atom assoc :horizon nxt))
        (swap! state-atom update :page #(max 0 (+ % (second action)))))

      :toggle-todo
      (when-let [doc (:doc st)]
        (when-let [blk (first (filter #(= (:id %) (second action)) (:blocks doc)))]
          (when-let [nsrc (porg/toggle-todo-in-src doc blk)]
            (ec.io.files/write (:path doc) nsrc)
            (swap! state-atom assoc :doc (assoc (porg/parse-doc (:path doc) nsrc) :file (:file doc))))))

      :toggle-check
      (when-let [doc (:doc st)]
        (when-let [blk (first (filter #(= (:id %) (second action)) (:blocks doc)))]
          (when-let [nsrc (porg/toggle-check-in-src doc blk)]
            (ec.io.files/write (:path doc) nsrc)
            (swap! state-atom assoc :doc (assoc (porg/parse-doc (:path doc) nsrc) :file (:file doc))))))

      :run-cell
      (when-let [doc (:doc st)]
        (when-let [blk (first (filter #(= (:id %) (second action)) (:blocks doc)))]
          (let [res (porg/eval-cell! (:code blk))]
            (swap! state-atom assoc-in [:results (:file doc) (:id blk)] res))))

      :read-ink
      (when-let [rt @*runtime*]
        (let [ostore (force (:ocr-store rt))
              strokes (ink/strokes-for ink-h (current-doc-key st) (:page st))
              res (ocr/recognize-strokes ostore strokes)
              txt (:text res)]
          (swap! state-atom assoc :ocr-text (if (str/blank? txt) "no ink on page" txt))))

      :promote-ocr
      (when-let [txt (:ocr-text st)]
        (let [kind (or (second action) :action)]
          (bujo/rapid-add! store-h {:kind kind :text txt :horizon (or (:horizon st) :today) :origin "handwriting"})
          (ink/clear-page! ink-h (current-doc-key st) (:page st))
          (swap! state-atom assoc :ocr-text nil :ink-rev (inc (or (:ink-rev st) 0)))))

      :dismiss-ocr
      (swap! state-atom assoc :ocr-text nil)

      nil)))

(defn- two [n] (if (< n 10) (str "0" n) (str n)))
(defn- utc-clock []
  (let [[_ [hh mm ss]] (ec.core.time/utc-now)]
    [(str (two hh) ":" (two mm)) ss]))

(defn- open-inputs []
  (vec (keep (fn [i]
               (when-let [fd (ec.rm/input-open (str "/dev/input/event" i))]
                 (let [info (ec.rm/input-info fd)]
                   (if (or (= (:kind info) :pen) (= (:kind info) :touch))
                     (assoc info :fd fd)
                     (do (ec.rm/input-close fd) nil)))))
             (range 8))))

;; ── Main Tablet / Emulator Loop ──────────────────────────────────────────

(defn run-tablet!
  "Boot Enchant Paper on a reMarkable tablet (rm2fb / mxcfb / qtfb) or headless
   emulator with live WebSocket frame mirror."
  [opts]
  (let [root (or (:root opts) (env "EC_RM_ROOT" "."))
        ;; Connect to qtfb / rm2fb FIRST so AppLoad's framebuffer initializes immediately!
        panel (open-panel!)
        per-rect? (boolean (:per-rect-waveforms? panel))
        _ (eink/init-fonts! root)
        w (if panel (:w panel) (env-int "EC_RM_WIDTH" 1404))
        h (if panel (:h panel) (env-int "EC_RM_HEIGHT" 1872))
        color? (= "1" (env "EC_RM_COLOR" (if (nil? panel) "1" "0")))
        data-dir (or (:data-dir opts) (env "EC_RM_DATA" (str root "/data")))
        apps-dir (or (:apps-dir opts) (env "EC_RM_APPS" (str root "/notebooks")))
        xochitl-dir (env "EC_RM_XOCHITL_DIR" "/home/root/.local/share/remarkable/xochitl")
        web-port (or (:port opts) (env-int "EC_RM_WEB_PORT" 8080))
        web-host (or (:host opts) (env "EC_RM_WEB_HOST" "127.0.0.1"))
        flip-y? (= "1" (env "EC_RM_FLIP_Y" "1"))
        store-h (or (:store opts) (store/open! data-dir))
        ink-h (ink/open-ink store-h)
        ocr-store (delay (ocr/open-ocr-store (eink/enchant-font :sans)))
        fb (ec.gfx/create w h)
        hub (delta/create-hub w h)
        _ (when panel (delta/attach-sink! hub (make-panel-sink panel)))
        web-fd (if (pos? web-port)
                 (try (ec.ws/listen web-port web-host) (catch _ -1))
                 -1)
        inputs (if panel (open-inputs) [])
        state (atom {:w w :h h :color? color?
                     :view :bujo
                     :horizon :today
                     :rail-open? true
                     :tame-open? false
                     :lib-tab :notebooks
                     :sheet-template :dots
                     :apps (list-notebooks apps-dir)
                     :meta (scan-meta apps-dir (list-notebooks apps-dir))
                     :xochitl-docs nil
                     :done-pdfs []
                     :results {}
                     :page 0
                     :tool :fineliner
                     :ink-rev 0
                     :ocr-text nil
                     :force-full? false
                     :clock (first (utc-clock))})
        shown (atom [])
        last-rendered (atom nil)
        live-stroke (atom nil)
        ink-dirty (atom [])
        settle-bbox (atom nil)
        settle-at (atom nil)
        deferred-datom-at (atom nil)
        pen-in-range? (atom false)
        last-pen-ms (atom 0)
        last-ink-flush-ms (atom 0)
        touch-trackers (atom {})
        pen-trackers (atom {})
        web (atom {})
        _ (reset! *runtime* {:state state :store store-h :ink ink-h :ocr-store ocr-store
                             :fb fb :hub hub :panel panel :apps-dir apps-dir})
        flush-live-ink!
        (fn []
          (let [rects @ink-dirty]
            (when (seq rects)
              (reset! ink-dirty [])
              (reset! last-ink-flush-ms (ec.core.time/monotonic))
              (let [coalesced (delta/coalesce-damage rects w h 4)]
                (when (seq coalesced)
                  ;; Track combined stroke bbox for selective flashless GL16 settle on pen-up!
                  (doseq [r coalesced]
                    (swap! settle-bbox #(if % (delta/union-rect % r) r)))
                  (if (and panel per-rect?)
                    (let [wf (eink/schedule-waveform :live-ink true)]
                      (doseq [[x y dw dh] coalesced]
                        (ec.rm/present (:id panel) fb x y dw dh wf)))
                    (delta/broadcast-damage! hub fb coalesced false true)))))))
        handle-tap! (fn [x y]
                      (when-let [act (uit/hit-test @shown x y)]
                        (when (not= (first act) :bujo-gesture-target)
                          (apply-action! state store-h ink-h apps-dir act))))
        ink-start! (fn [x y p]
                     (let [st @state
                           hit (uit/hit-test @shown x y)
                           ctrl-hit? (and hit (not= (first hit) :bujo-gesture-target)
                                          (not= (first hit) :toggle-check)
                                          (not= (first hit) :toggle-todo))]
                       (cond
                         (= (:tool st) :eraser)
                         (when (ink/erase-near! ink-h (current-doc-key st) (:page st) x y 24)
                           (swap! state update :ink-rev (fnil inc 0)))

                         (or (= (:tool st) :tap) (= (:view st) :library) ctrl-hit?)
                         (reset! live-stroke {:tap-candidate [x y]})

                         :else
                         (let [{:keys [width color]} (ink/pen-style (:tool st) color?)
                               anc (uit/anchor-at @shown x y)
                               r (max 0.8 (* width (or p 0.85)))
                               bb (ec.gfx/draw-circle fb x y r color)]
                           (reset! live-stroke {:doc (current-doc-key st) :page (:page st)
                                                :anchor anc :pen (:tool st) :width width :color color
                                                :lx x :ly y :lp (or p 0.85) :points [[x y (or p 0.85)]]})
                           (when bb (swap! ink-dirty conj bb))))))
        ink-point! (fn [x y p]
                     (when-let [ls @live-stroke]
                       (when-let [lx (:lx ls)]
                         (let [ly (:ly ls)]
                           (when (or (not= x lx) (not= y ly))
                             (let [p2 (or p 0.85)
                                   r (max 0.8 (* (:width ls) (* 0.5 (+ (:lp ls) p2))))
                                   bb (ec.gfx/draw-stroke fb lx ly x y r (:color ls))]
                               (reset! live-stroke (assoc ls :lx x :ly y :lp p2 :points (conj (:points ls) [x y p2])))
                               (when bb (swap! ink-dirty conj bb))))))))
        ink-end! (fn []
                   (flush-live-ink!)
                   (when-let [ls @live-stroke]
                     (reset! live-stroke nil)
                     (let [now (ec.core.time/monotonic)]
                       (reset! last-pen-ms now)
                       (if-let [[tx ty] (:tap-candidate ls)]
                         (handle-tap! tx ty)
                         (let [pts (:points ls)]
                           (when (seq pts)
                             ;; Check Bullet Journal proofreader gestures (✓ — > ○) over bullet rows!
                             (let [cx (quot (+ (apply min (map first pts)) (apply max (map first pts))) 2)
                                   cy (quot (+ (apply min (map second pts)) (apply max (map second pts))) 2)
                                   hit (uit/hit-test @shown cx cy)
                                   bujo-target? (and hit (= (first hit) :bujo-gesture-target))
                                   g (when bujo-target? (ocr/recognize-gesture [ls]))]
                               (if (and bujo-target? g)
                                 (do
                                   (bujo/apply-gesture! store-h (second hit) g)
                                   (reset! settle-bbox nil)
                                   (swap! state update :ink-rev (fnil inc 0)))
                                 (do
                                   (ink/commit-stroke-async! ink-h ls)
                                   (reset! settle-at (+ now 420))
                                   (reset! deferred-datom-at (+ now 650)))))))))))
        render-and-present!
        (fn []
          (let [st @state
                pal (eink/palette (:color? st))
                after (uit/scene st store-h ink-h)
                force-full? (:force-full? st)
                damage (if force-full?
                         (do (swap! state assoc :force-full? false)
                             (eink/render! fb w h (:paper pal) [] after))
                         (eink/render! fb w h (:paper pal) @shown after))]
            (reset! shown after)
            (reset! last-rendered [@state (d/basis-t (store/db store-h))])
            (delta/broadcast-damage! hub fb damage force-full?)
            (delta/sync-newcomers! hub fb)))]
    (println "enchant-paper" w "x" h
             (if panel (str "backend:" (name (:backend panel))) "headless")
             (if per-rect? "per-rect-waveforms" "global-waveform")
             (if (pos? web-port) (str "mirror:" web-host ":" web-port) "no-mirror"))
    (render-and-present!)
    ;; Only switch qtfb to ufast when per-rect waveforms are NOT available natively!
    (when (and panel (not per-rect?))
      (try (ec.rm/set-refresh-mode (:id panel) (keyword (env "EC_RM_REFRESH_MODE" "ufast")))
           (catch _ nil)))
    (loop []
      (let [[clock secs] (utc-clock)
            fds (vec (concat (when (>= web-fd 0) [web-fd])
                             (map :fd (vals @web))
                             (map :fd inputs)))
            wait (cond
                   (or @settle-at @deferred-datom-at) 60
                   :else (max 250 (* 1000 (- 60 secs))))
            ready (set (ec.os/poll fds wait))]
        ;; 1. Hardware Tablet Input (Pen + Marker Plus Eraser + Palm-Rejected Multi-Touch)
        (doseq [dev inputs]
          (let [fd (:fd dev)]
            (when (contains? ready fd)
              (let [t0 (ec.core.time/monotonic)]
                (loop [evs (ec.rm/input-read fd) reads 1]
                  (when (seq evs)
                    (if (= (:kind dev) :pen)
                      (let [prev-tr (get @pen-trackers fd {})
                            [tr acts _] (pen-step-batch prev-tr evs w h (:abs dev))]
                        (swap! pen-trackers assoc fd tr)
                        (doseq [a acts]
                          (case (first a)
                            :stroke-start (do (reset! pen-in-range? true) (ink-start! (nth a 1) (nth a 2) (nth a 3)))
                            :stroke-pt    (ink-point! (nth a 1) (nth a 2) (nth a 3))
                            :erase-pt     (when (ink/erase-near! ink-h (current-doc-key @state) (:page @state) (nth a 1) (nth a 2) 24)
                                            (swap! state update :ink-rev (fnil inc 0)))
                            :stroke-end   (ink-end!)
                            :hover        (do (reset! pen-in-range? true) (reset! last-pen-ms (ec.core.time/monotonic)))
                            :hover-end    (do (reset! pen-in-range? false) (reset! last-pen-ms (ec.core.time/monotonic)))
                            nil)))
                      ;; Capacitive touch with 250ms palm rejection
                      (let [palm? (or @pen-in-range? (some? @live-stroke) (< (- (ec.core.time/monotonic) @last-pen-ms) 250))]
                        (if palm?
                          (swap! touch-trackers assoc fd {})
                          (doseq [ev evs]
                            (let [[tr gest] (touch-step (get @touch-trackers fd {}) ev w h flip-y? (:abs dev))]
                              (swap! touch-trackers assoc fd tr)
                              (when gest
                                (case (first gest)
                                  :tap   (handle-tap! (nth gest 1) (nth gest 2))
                                  :swipe (apply-action! state store-h ink-h apps-dir [:page-delta (if (= (second gest) :next) 1 -1)])
                                  nil)))))))
                    (let [now (ec.core.time/monotonic)]
                      (when (and (seq @ink-dirty) (>= (- now @last-ink-flush-ms) 12))
                        (flush-live-ink!))
                      (when (and (< reads 4) (< (- now t0) 14))
                        (recur (ec.rm/input-read fd) (inc reads))))))))))
        (flush-live-ink!)
        ;; 2. Browser Mirror WebSocket
        (when (contains? ready web-fd)
          (when-let [c (ec.ws/accept web-fd)] (swap! web assoc (:id c) c)))
        (doseq [[cid c] @web]
          (when (contains? ready (:fd c))
            (doseq [ev (ec.ws/poll cid true)]
              (case (:type ev)
                :http (ec.ws/send-http cid 200 "text/plain; charset=utf-8" "Enchant Paper Mirror WebSocket active. Connect Atelier on /.")
                :ready (do (delta/attach-sink! hub (make-ws-sink cid color?))
                           (ec.ws/send-text cid (str "size " w " " h " " (if color? "rgb" "grey"))))
                :closed (do (swap! web dissoc cid) (delta/detach-sink! hub [:ws cid]))
                :msg (let [parts (str/split (or (:text ev) "") #" ")]
                       (case (first parts)
                         "tap" (when (>= (count parts) 3) (handle-tap! (parse-long (nth parts 1)) (parse-long (nth parts 2))))
                         "stroke-start" (when (>= (count parts) 3) (ink-start! (parse-long (nth parts 1)) (parse-long (nth parts 2)) 0.85))
                         "stroke-pt" (when (>= (count parts) 3) (ink-point! (parse-long (nth parts 1)) (parse-long (nth parts 2)) 0.85))
                         "stroke-end" (ink-end!)
                         nil))
                nil))))
        ;; 3. Idle GL16 Pen-Up Settle + Durable Datom Flush + Scene Render
        (when (nil? @live-stroke)
          (let [now (ec.core.time/monotonic)]
            (when (not= clock (:clock @state))
              (swap! state assoc :clock clock))
            ;; Selective flashless GL16 anti-aliasing settle over just the drawn stroke bbox!
            (when (and panel per-rect? @settle-at (>= now @settle-at) (not @pen-in-range?))
              (reset! settle-at nil)
              (when-let [[sx sy sw sh] @settle-bbox]
                (reset! settle-bbox nil)
                (ec.rm/present (:id panel) fb sx sy sw sh (eink/schedule-waveform :ink-settle true))))
            (when (and @deferred-datom-at (not @pen-in-range?) (>= now @deferred-datom-at))
              (reset! deferred-datom-at nil)
              (ink/flush-datom! ink-h))
            (when (not= [@state (d/basis-t (store/db store-h))] @last-rendered)
              (render-and-present!))))
        (doseq [[cid _] @web] (ec.ws/flush cid))
        (recur)))))
