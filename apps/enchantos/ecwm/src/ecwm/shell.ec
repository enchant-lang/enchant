;; ecwm owns window-manager commands. UI owns the controls and their geometry.
;; The native compositor draws the original glass shell (floating islands,
;; radial gauges, Control Center, REPL) straight into the framebuffer; web
;; viewers get the same controls as UI scenes (`web-frame`).
(ns ecwm.shell
  (:require [clojure.string :as str]
            [ui.patterns :as motif] [ui.style :as look] [ui.render.engine.gl :as gl]
            [ui.render.engine.scene :as scene] [ui.render.web :as web]
            [ecwm.layout :as wm] [ecwm.render.shaders :as sh] [ecwm.shell.sidebar :as sidebar]))

(def find-hit gl/find-hit)

(defn- label [s] {:label s})
(defn- command
  ([s action] (command s action false))
  ([s action selected?] {:label s :action action :selected? selected?}))

(defn- short-title [s length]
  (let [s (str (or s "Window"))]
    (if (> (count s) length) (str (subs s 0 (dec length)) "…") s)))

(defn bar-tree [st]
  (let [window (get-in st [:windows (:focused st)])]
    (motif/action-strip
      (concat [(label "ecwm")]
              (for [[ws title] [[:all "All"] [:apps "Apps"] [:sys "System"] [:heavy "Heavy"]]]
                (command title [:ws ws] (= ws (:workspace st))))
              (for [w (take 3 (wm/visible-windows st))]
                (command (str (when (:frozen? w) "❄ ") (short-title (or (:app-id w) (:title w)) 9))
                         [:focus (:id w)] (= (:id w) (:focused st))))
              (when window
                [(label (str (short-title (:title window) 18) " · " (or (:mem-mb window) 0) "M "
                             (or (:pids window) 1) "p"))
                 (command (if (:frozen? window) "Thaw" "Freeze") [:freeze (:id window)])
                 (command "Width" [:width]) (command "Close" [:close (:id window)])])
              [(label (str "CPU " (or (:cpu-pct st) 0) "% · RAM " (or (:ram-pct st) 0) "% · "
                           (or (:fps st) 0) " fps · shader " (quot (or (:last-shader-us st) 0) 1000) " ms"))
               (command "REPL" [:toggle-copilot] (:copilot? st))
               (command (name (or (:theme st) :night)) [:cycle-theme])
               (command "Controls" [:toggle-control] (:control? st))]))))

(defn control-tree [st]
  (motif/control-panel "Control center"
    [(for [m [:scroll :tile :monocle]] (command (name m) [:mode m] (= m (:mode st))))
     (for [[k title] [[:aurora? "Aurora"] [:glass? "Glass"] [:focus-aura? "Focus aura"] [:frozen-fx? "Frost"]]]
       (command title [:toggle-shader k] (get (:shader-cfg st) k)))
     (for [[app title] [[:browser "Browser"] [:foot "Shell"] [:ectop "ectop"]]]
       (command title [:launch app]))
     [(command (str "Undo (" (count (:undo-stack st)) ")") [:undo])
      (command "Next window" [:focus-next])]
     [(label (str "Shader " (:last-shader-us st) " µs · Blit " (:last-blit-us st) " µs · Frame "
                  (:last-frame-us st) " µs · " (count (:windows st)) " windows"))]]))

(defn copilot-tree [st]
  (motif/control-panel "Compositor REPL"
    [[(label (str "> " (:copilot-input st) "▏"))]
     [(label (str (or (:copilot-out st) "Enter (help) to list commands.")))]
     (for [expr ["(theme :dusk)" "(mode :tile)" "(shader :blur 16)" "(freeze!)" "(launch :browser)" "(undo!)"]]
       (command expr [:copilot-run expr]))]))

(defn- system-id [st]
  (case (:theme st) :day :ledger :dusk :reactor :loom))

(defonce ^:private last-scenes (atom {}))

(defn- project [id tree rect system optics]
  (let [signature [tree rect system optics (look/revision)] previous (get @last-scenes id)]
    (if (= signature (:signature previous)) (:scene previous)
      (let [frame (assoc (scene/project tree rect system optics) :id id
                         :html (delay (ec.html/render (:tree (web/compile-tree tree)))))]
        (swap! last-scenes assoc id {:signature signature :scene frame}) frame))))

(defn- frozen-overlays [st system optics]
  (for [{:keys [wid x y w]} (wm/compute-layout st)
        :when (get-in st [:windows wid :frozen?])]
    (project (str "frozen-" wid)
             (motif/action-strip [(label "Cgroup frozen") (command "Thaw" [:freeze wid])])
             [(+ x 14) (+ y 14) (min 240 w) nil] system optics)))

(defn scenes [st]
  (let [vw (:width st) w (max 1 (- vw 16)) system (system-id st)
        optics (select-keys (:shader-cfg st) [:glass? :blur])
        bar (project :bar (bar-tree st) [8 8 w nil] system optics)
        top (+ 16 (nth (:bounds bar) 3)) panel-width (min w 384) repl-width (min w 680)
        frames (cond-> (conj (vec (frozen-overlays st system optics)) bar)
                 (:control? st) (conj (project :control (control-tree st) [(- vw panel-width 8) top panel-width nil] system optics))
                 (:copilot? st) (conj (project :copilot (copilot-tree st) [(quot (- vw repl-width) 2) top repl-width nil] system optics)))]
    (swap! last-scenes select-keys (mapv :id frames))
    frames))

;; ── Native glass shell ──────────────────────────────────────────────────────
;; The Wayland Delta viewer's bar, drawn natively: three glass islands of
;; glowing pixel text and rounded pills that light up under the pointer.
;; An island is a row of items, measured first so its glass fits them:
;;   [:pill label kind action active?]  [:text s color]  [:gauge pct color]

(defn- trunc [s n]
  (let [ss (str (or s ""))]
    (if (> (count ss) n) (str (subs ss 0 (max 0 (- n 2))) "..") ss)))

(def ^:private bar-y 8)
(def ^:private bar-h 40)
(def ^:private pill-h 24)
(def ^:private gap 6)

(defn- item-w [[k a]]
  (condp = k
    :pill (+ 18 (sh/text-w a))
    :text (sh/text-w a)
    :gauge 22
    :space a
    0))

(defn- island-w [items]
  (+ 22 (reduce + 0 (map item-w items)) (* gap (max 0 (dec (count items))))))

(defn- island!
  "Draw `items` in a glass island at (x, bar-y); returns its hit rectangles."
  [fb st x items]
  (let [th (:theme st) cfg (:shader-cfg st) pal (sh/palette th)
        w (island-w items) hits (atom [])
        glow (when-not (= th :day) (sh/with-alpha (:accent pal) 0x59))
        py (+ bar-y (quot (- bar-h pill-h) 2))]
    (sh/island! fb x bar-y w bar-h th cfg)
    (loop [is items cx (+ x 11)]
      (when-let [[k a b c d] (first is)]
        (condp = k
          :pill (let [pw (sh/pill! fb cx py nil pill-h a b d (= c (:hover st)) pal)]
                  (swap! hits conj {:x cx :y py :w pw :h pill-h :action c}))
          :text (sh/glow-text! fb cx (+ bar-y 16) a b glow)
          :gauge (ec.gfx/shader fb :radial-gauge cx (+ bar-y 9) 22 22
                                {:pct (/ (max 0 (min 100 (or a 0))) 100.0) :fg b :track 0x2effffff :thick 3.0})
          nil)
        (recur (rest is) (+ cx (item-w (first is)) gap))))
    @hits))

(defn- bar-items [st]
  (let [pal (sh/palette (:theme st))
        sidebar? (sidebar/enabled? st)
        wins (wm/visible-windows st)
        fw (get-in st [:windows (:focused st)])]
    {:left (vec (concat
                  [[:text (str "✦ " (or (get-in st [:sidebar :model "brand"]) "ECWM")) (:accent pal)]]
                  (when sidebar? [[:pill "RAIL" :plain [:sidebar-toggle] (sidebar/shown? st)]])
                  (for [[k l] [[:all "ALL"] [:apps "APPS"] [:sys "SYS"] [:heavy "HEAVY"]]]
                    [:pill l :plain [:ws k] (= (:workspace st) k)])
                  (for [w (take 3 wins)]
                    [:pill (str (if (:frozen? w) "❄" "") (str/upper-case (trunc (or (:app-id w) (:title w) "win") 8)))
                     :plain [:focus (:id w)] (= (:id w) (:focused st))])))
     :center (if fw
               [[:text (str/upper-case (trunc (or (:title fw) (:app-id fw) "window") 22)) (:fg pal)]
                [:text (str (or (:mem-mb fw) 0) "M " (or (:pids fw) 1) "P") (:accent pal)]
                [:pill (if (:frozen? fw) "THAW" "❄FRZ") :plain [:freeze (:id fw)] (:frozen? fw)]
                [:pill "WIDE" :plain [:width] false]
                [:pill "×" :danger [:close (:id fw)] false]]
               [[:text (if sidebar? "SELECT AN ITEM ON THE LEFT" "ENCHANTOS PURE WAYLAND") (:muted pal)]])
     :right [[:gauge (:cpu-pct st) (:accent pal)]
             [:text (str "CPU " (or (:cpu-pct st) 0) "%") (:fg pal)]
             [:gauge (:ram-pct st) (:accent2 pal)]
             [:text (str "RAM " (or (:ram-pct st) 0) "%") (:fg pal)]
             [:text (str (or (:fps st) 0) "FPS") (:ok pal)]
             [:pill "✦ REPL" :mag [:toggle-copilot] (:copilot? st)]
             [:pill (:name pal) :plain [:cycle-theme] true]
             [:pill "⚙ CTL" :plain [:toggle-control] (:control? st)]]}))

(defn- render-bar! [fb st]
  (let [vw (:width st)
        {:keys [left center right]} (bar-items st)
        lw (island-w left) cw (island-w center) rw (island-w right)
        rx (- vw rw 12)
        ;; The title island centres in the room the side islands leave.
        cx (max (+ 12 lw 12) (min (- rx cw 12) (quot (- vw cw) 2)))]
    (vec (concat (island! fb st 12 left)
                 (when (> (- rx 12) (+ 12 lw 12 cw)) (island! fb st cx center))
                 (island! fb st rx right)))))

(defn- panel-pill!
  "A pill inside a drawer; registers its hit rectangle."
  [fb st hits x y w h label kind action active?]
  (let [pw (sh/pill! fb x y w h label kind active? (= action (:hover st)) (sh/palette (:theme st)))]
    (swap! hits conj {:x x :y y :w pw :h h :action action})
    pw))

(defn- render-control-center! [fb st]
  (if-not (:control? st)
    []
    (let [vw (:width st) th (:theme st) cfg (:shader-cfg st) pal (sh/palette th)
          pw 348 ph 392 px (- vw pw 14) py 58 hits (atom [])
          x0 (+ px 16) glow (sh/with-alpha (:accent pal) 0x59)
          section! (fn [y label] (sh/glow-text! fb x0 (+ py y) label (:muted pal) nil))]
      (sh/island! fb px py pw ph th cfg)
      (sh/glow-text! fb x0 (+ py 16) "ENCHANT CONTROL CENTER" (:accent pal) glow)
      (section! 40 "WM LAYOUT MODE")
      (doseq [[i [m lbl]] (map-indexed vector [[:scroll "SCROLL"] [:tile "TILE"] [:monocle "MONOCLE"]])]
        (panel-pill! fb st hits (+ x0 (* i 108)) (+ py 54) 102 26 lbl :plain [:mode m] (= (:mode st) m)))
      (section! 96 "FIRST-PARTY SHADERS")
      (doseq [[i [k lbl]] (map-indexed vector [[:aurora? "AURORA MESH"] [:glass? "FROSTED GLASS"]
                                               [:focus-aura? "FOCUS AURA"] [:frozen-fx? "FROZEN ICE"]
                                               [:crt? "CRT SCANLINES"] [:night-fx? "NIGHT WARMTH"]])]
        (let [on? (boolean (get cfg k))]
          (panel-pill! fb st hits (+ x0 (* (mod i 2) 162)) (+ py 110 (* (quot i 2) 32)) 154 26
                       (str (if on? "● " "○ ") lbl) :plain [:toggle-shader k] on?)))
      (section! 218 (if (sidebar/enabled? st) "LAUNCH ON THIS DESKTOP" "LAUNCH IN ECINIT CGROUP"))
      (doseq [[i [app lbl]] (map-indexed vector [[:browser "BROWSER"] [:foot "SHELL"] [:ectop "TOP"]])]
        (panel-pill! fb st hits (+ x0 (* i 108)) (+ py 232) 102 26 lbl :plain [:launch app] true))
      (panel-pill! fb st hits x0 (+ py 272) 154 26 (str "◀ UNDO (" (count (:undo-stack st)) ")") :mag [:undo] false)
      (panel-pill! fb st hits (+ x0 162) (+ py 272) 154 26 "▶ SCROLL NEXT" :plain [:focus-next] true)
      (sh/glow-text! fb x0 (+ py 318)
                     (str "SHD " (or (:last-shader-us st) 0) "US  BLIT " (or (:last-blit-us st) 0) "US") (:accent pal) glow)
      (sh/glow-text! fb x0 (+ py 338)
                     (str "FRAME " (or (:last-frame-us st) 0) "US  WINS " (count (:windows st))) (:muted pal) nil)
      (sh/glow-text! fb x0 (+ py 358) (str (or (:fps st) 0) " FPS  " (str/upper-case (name (or (:mode st) :scroll))))
                     (:ok pal) nil)
      @hits)))

(defn- render-copilot! [fb st]
  (if-not (:copilot? st)
    []
    (let [vw (:width st) th (:theme st) cfg (:shader-cfg st) pal (sh/palette th)
          x0 (wm/work-x st)
          pw (min 700 (- vw x0 40)) ph 220 px (+ x0 (max 16 (quot (- vw x0 pw) 2))) py 68 hits (atom [])
          mag (:accent2 pal)]
      (sh/island! fb px py pw ph th cfg mag)
      (sh/glow-text! fb (+ px 18) (+ py 18) "✦ ENCHANT HARNESS COPILOT · LIVE COMPOSITOR REPL" mag (sh/with-alpha mag 0x66))
      (panel-pill! fb st hits (+ px pw -46) (+ py 10) 30 24 "×" :danger [:toggle-copilot] false)
      (sh/glow-pill! fb (+ px 16) (+ py 42) (- pw 32) 32 {:radius 8 :fill 0xb3060a12 :border (sh/with-alpha mag 0x55)})
      (sh/glow-text! fb (+ px 26) (+ py 54) (str "> " (or (:copilot-input st) "") "_") (:fg pal) nil)
      (sh/glow-text! fb (+ px 20) (+ py 90)
                     (trunc (or (:copilot-out st) "READY · TYPE (HELP), OR CLICK A PRESET") (quot (- pw 40) 8))
                     (:ok pal) (sh/with-alpha (:ok pal) 0x40))
      (sh/glow-text! fb (+ px 20) (+ py 118) "QUICK LIVE-EVAL PRESETS (ZERO RESTART)" (:muted pal) nil)
      (let [cw (quot (- pw 36 12) 3)]
        (doseq [[i expr] (map-indexed vector ["(theme :dusk)" "(theme :night)" "(mode :tile)"
                                              "(mode :scroll)" "(freeze!)" "(undo!)"])]
          (panel-pill! fb st hits (+ px 18 (* (mod i 3) (+ cw 6))) (+ py 136 (* (quot i 3) 34)) cw 26
                       expr :plain [:copilot-run expr] true)))
      @hits)))

(defn- render-frozen-badges! [fb st]
  (let [pal (sh/palette (:theme st)) hits (atom []) acc (:accent pal)]
    (doseq [{:keys [wid x y]} (wm/compute-layout st)
            :when (get-in st [:windows wid :frozen?])]
      (let [bx (+ (max x (wm/work-x st)) 14) by (+ y 14) label "❄ CGROUP FROZEN · 0.0% CPU"
            bw (+ 24 (sh/text-w label) 12 62)]
        (sh/glow-pill! fb bx by bw 32 {:radius 8 :fill 0xe6081224 :border acc :glow (sh/with-alpha acc 0x8c) :spread 20})
        (sh/glow-text! fb (+ bx 12) (+ by 12) label 0xffe0f2fe (sh/with-alpha acc 0x80))
        (panel-pill! fb st hits (+ bx bw -70) (+ by 4) 60 24 "THAW" :plain [:freeze wid] true)))
    @hits))

(defn render!
  "Paint the shared UI scenes with the same hit rectangles as OpenGL and web."
  [fb st]
  (let [frames (scenes st)]
    (doseq [frame frames]
      (scene/paint-items! fb (:items frame)))
    (vec (mapcat :hits frames))))

(defn render-native!
  "Draw the shell over the composited windows; returns its hit rectangles,
   topmost last."
  [fb st]
  (vec (concat (render-frozen-badges! fb st)
               (sidebar/render! fb st)
               (render-bar! fb st)
               (render-control-center! fb st)
               (render-copilot! fb st))))

(defn web-frame [st]
  {:type "shell" :skin (name (system-id st)) :effects (:shader-cfg st)
   :layers (mapv (fn [{:keys [id bounds html]}]
                   {:id (if (keyword? id) (name id) id) :bounds bounds :html (force html)})
                 (scenes st))})

(defn web-action [st term]
  (some (fn [hit] (when (= term (pr-str (:action hit))) (:action hit)))
        (mapcat :hits (scenes st))))
