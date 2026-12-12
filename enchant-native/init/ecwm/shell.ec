;; ecwm owns window-manager commands. Loom owns the controls and their geometry.
;; The native compositor draws the original glass shell (floating islands,
;; radial gauges, Control Center, REPL) straight into the framebuffer; web
;; viewers get the same controls as Loom scenes (`web-frame`).
(ns ecwm.shell
  (:require [clojure.string :as str]
            [loom.motif :as motif] [loom.look :as look] [loom.gl :as gl]
            [ec.ui.scene :as scene] [ec.ui.web :as web]
            [ecwm.wm :as wm] [ecwm.shaders :as sh] [ecwm.loom :as loom]))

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

(defn- trunc [s n]
  (let [ss (str (or s ""))]
    (if (> (count ss) n) (str (subs ss 0 (max 0 (- n 2))) "..") ss)))

(defn- button! [fb hits x y w h fill label color action]
  (ec.gfx/fill-rect fb x y w h fill)
  (ec.gfx/draw-text fb (+ x 6) (+ y (quot (- h 8) 2)) label color 1)
  (swap! hits conj {:x x :y y :w w :h h :action action}))

(defn- render-bar! [fb st]
  (let [vw (:width st) th (:theme st) cfg (:shader-cfg st) pal (sh/palette th)
        by 8 bh 38 hits (atom [])
        loom? (loom/enabled? st)]
    ;; ── LEFT ISLAND: logo, (loom rail toggle), workspaces, window pills ──
    (let [lx 12
          ws-list [[:all "ALL"] [:apps "APPS"] [:sys "SYS"] [:heavy "HEAVY"]]
          wins (wm/visible-windows st)
          lw (min 510 (+ 108 (if loom? 58 0) (* (count ws-list) 54) (* (min 3 (count wins)) 74) 16))]
      (sh/render-glass-pill! fb lx by lw bh 14 th cfg false)
      (ec.gfx/draw-text fb (+ lx 12) (+ by 15) (if loom? "✦ loom" "✦ ecwm") (:accent pal) 1)
      (let [cx0 (+ lx 76)
            cx0 (if loom?
                  (do (button! fb hits cx0 (+ by 6) 52 26
                               (if (loom/shown? st) (:pill-act pal) 0x22ffffff)
                               "RAIL" (if (loom/shown? st) (:accent pal) (:muted pal)) [:loom-toggle])
                      (+ cx0 58))
                  cx0)
            cx1 (loop [i 0 cx cx0]
                  (if (>= i (count ws-list))
                    cx
                    (let [[wkw label] (nth ws-list i) act? (= (:workspace st) wkw)]
                      (when act? (ec.gfx/fill-rect fb cx (+ by 6) 50 26 (:pill-act pal)))
                      (ec.gfx/draw-text fb (+ cx 6) (+ by 15) label (if act? (:accent pal) (:muted pal)) 1)
                      (swap! hits conj {:x cx :y (+ by 6) :w 50 :h 26 :action [:ws wkw]})
                      (recur (inc i) (+ cx 54)))))]
        (loop [i 0 cx (+ cx1 8)]
          (when (and (< i (min 3 (count wins))) (< (+ cx 70) (+ lx lw -4)))
            (let [w (nth wins i) act? (= (:id w) (:focused st))]
              (button! fb hits cx (+ by 6) 68 26 (if act? (:pill-act pal) 0x44ffffff)
                       (str (if (:frozen? w) "❄" "") (trunc (or (:app-id w) (:title w) "win") 7))
                       (cond (:frozen? w) (:accent pal) act? (:fg pal) :else (:muted pal))
                       [:focus (:id w)])
              (recur (inc i) (+ cx 74)))))))

    ;; ── CENTER ISLAND: focused window, cgroup telemetry, quick actions ──
    (let [cw 372 cx (int (/ (- vw cw) 2))
          fw (get-in st [:windows (:focused st)])]
      (sh/render-glass-pill! fb cx by cw bh 14 th cfg false)
      (if fw
        (do
          (ec.gfx/draw-text fb (+ cx 12) (+ by 10) (trunc (or (:title fw) (:app-id fw) "window") 26) (:fg pal) 1)
          (ec.gfx/draw-text fb (+ cx 12) (+ by 23) (str (or (:mem-mb fw) 0) "M " (or (:pids fw) 1) "p") (:accent pal) 1)
          (button! fb hits (+ cx 236) (+ by 7) 42 24 (if (:frozen? fw) (:accent pal) 0x3338bdf8)
                   (if (:frozen? fw) "THAW" "❄FRZ") (:fg pal) [:freeze (:id fw)])
          (button! fb hits (+ cx 284) (+ by 7) 40 24 0x33c084fc "WIDE" (:fg pal) [:width])
          (button! fb hits (+ cx 330) (+ by 7) 30 24 0x44f87171 " ×" (:danger pal) [:close (:id fw)]))
        (ec.gfx/draw-text fb (+ cx 24) (+ by 15)
                          (if loom? "Pick a task on the left - ⚙ CTL for apps" "EnchantOS Pure Wayland · Click ✦")
                          (:muted pal) 1)))

    ;; ── RIGHT ISLAND: radial gauges, frame stats, REPL, theme, control ──
    (let [rw 406 rx (- vw rw 12)]
      (sh/render-glass-pill! fb rx by rw bh 14 th cfg false)
      (ec.gfx/shader fb :radial-gauge (+ rx 10) (+ by 7) 24 24
                     {:pct (/ (or (:cpu-pct st) 12) 100.0) :fg (:accent pal) :track 0x33ffffff :thick 3.0})
      (ec.gfx/draw-text fb (+ rx 38) (+ by 10) (str "CPU " (or (:cpu-pct st) 0) "%") (:fg pal) 1)
      (ec.gfx/draw-text fb (+ rx 38) (+ by 22) (str "SHD " (int (/ (or (:last-shader-us st) 0) 1000.0)) "ms") (:muted pal) 1)
      (ec.gfx/shader fb :radial-gauge (+ rx 106) (+ by 7) 24 24
                     {:pct (/ (or (:ram-pct st) 18) 100.0) :fg (:accent2 pal) :track 0x33ffffff :thick 3.0})
      (ec.gfx/draw-text fb (+ rx 134) (+ by 10) (str "RAM " (or (:ram-pct st) 0) "%") (:fg pal) 1)
      (ec.gfx/draw-text fb (+ rx 134) (+ by 22) (str (or (:fps st) 0) " FPS") (:ok pal) 1)
      (button! fb hits (+ rx 200) (+ by 7) 72 24 (if (:copilot? st) (:pill-act pal) 0x33c084fc)
               "✦ REPL" (:accent2 pal) [:toggle-copilot])
      (button! fb hits (+ rx 278) (+ by 7) 54 24 0x3338bdf8 (:name pal) (:accent pal) [:cycle-theme])
      (button! fb hits (+ rx 338) (+ by 7) 58 24 (if (:control? st) (:pill-act pal) 0x33ffffff)
               "⚙ CTL" (:fg pal) [:toggle-control]))
    @hits))

(defn- render-control-center! [fb st]
  (if-not (:control? st)
    []
    (let [vw (:width st) th (:theme st) cfg (:shader-cfg st) pal (sh/palette th)
          pw 340 ph 380 px (- vw pw 16) py 58 hits (atom [])
          section! (fn [y label] (ec.gfx/draw-text fb (+ px 16) (+ py y) label (:muted pal) 1))]
      (sh/render-glass-pill! fb px py pw ph 16 th cfg false)
      (ec.gfx/draw-text fb (+ px 16) (+ py 14) "ENCHANT CONTROL CENTER" (:accent pal) 1)
      (section! 38 "WM LAYOUT MODE")
      (doseq [[i [m lbl]] (map-indexed vector [[:scroll "SCROLL"] [:tile "TILE"] [:monocle "MONOCLE"]])]
        (button! fb hits (+ px 16 (* i 104)) (+ py 54) 96 26 (if (= (:mode st) m) (:pill-act pal) 0x33ffffff)
                 (str "  " lbl) (:fg pal) [:mode m]))
      (section! 96 "FIRST-PARTY SHADERS")
      (doseq [[i [k lbl]] (map-indexed vector [[:aurora? "Aurora Mesh"] [:glass? "Frosted Glass"]
                                               [:focus-aura? "Focus Aura"] [:frozen-fx? "Frozen Frost"]
                                               [:night-fx? "Night Light"]])]
        (let [on? (get cfg k)]
          (button! fb hits (+ px 16 (* (mod i 2) 156)) (+ py 112 (* (int (/ i 2)) 32)) 148 26
                   (if on? (:pill-act pal) 0x22ffffff) (str (if on? "● " "  ") lbl)
                   (if on? (:ok pal) (:muted pal)) [:toggle-shader k])))
      (section! 220 (if (loom/enabled? st) "LAUNCH ON THIS DESKTOP" "LAUNCH IN ECINIT CGROUP"))
      (doseq [[i [app lbl]] (map-indexed vector [[:browser "Browser"] [:foot "Shell"] [:ectop "top"]])]
        (button! fb hits (+ px 16 (* i 104)) (+ py 236) 96 28 0x4438bdf8 (str "  " lbl) (:fg pal) [:launch app]))
      (let [by (+ py 280)]
        (button! fb hits (+ px 16) by 148 28 0x44c084fc (str " ◀ UNDO (" (count (:undo-stack st)) ")") (:fg pal) [:undo])
        (button! fb hits (+ px 174) by 148 28 0x3334d399 " ▶ SCROLL NEXT" (:ok pal) [:focus-next]))
      (ec.gfx/draw-text fb (+ px 16) (+ py 328)
                        (str "SHADER: " (or (:last-shader-us st) 0) "us  BLIT: " (or (:last-blit-us st) 0) "us") (:accent pal) 1)
      (ec.gfx/draw-text fb (+ px 16) (+ py 348)
                        (str "FRAME:  " (or (:last-frame-us st) 0) "us  WINS: " (count (:windows st))) (:muted pal) 1)
      @hits)))

(defn- render-copilot! [fb st]
  (if-not (:copilot? st)
    []
    (let [vw (:width st) th (:theme st) cfg (:shader-cfg st) pal (sh/palette th)
          pw 680 ph 210 px (int (/ (- vw pw) 2)) py 72 hits (atom [])]
      (sh/render-glass-pill! fb px py pw ph 16 th cfg false)
      (ec.gfx/draw-text fb (+ px 18) (+ py 14) "✦ ENCHANT HARNESS COPILOT · LIVE COMPOSITOR REPL" (:accent2 pal) 1)
      (ec.gfx/fill-rect fb (+ px 16) (+ py 36) (- pw 32) 32 0xaa060a12)
      (ec.gfx/draw-text fb (+ px 24) (+ py 48) (str "> " (or (:copilot-input st) "") "_") (:fg pal) 1)
      (ec.gfx/draw-text fb (+ px 20) (+ py 82)
                        (trunc (or (:copilot-out st) "Type (help), (theme :dusk), (mode :tile), (freeze!), (launch :browser)") 78)
                        (:ok pal) 1)
      (ec.gfx/draw-text fb (+ px 20) (+ py 112) "QUICK LIVE-EVAL PRESETS (ZERO RESTART):" (:muted pal) 1)
      (doseq [[i expr] (map-indexed vector ["(theme :dusk)" "(mode :tile)" "(shader :blur 16)"
                                            "(freeze!)" "(launch :browser)" "(undo!)"])]
        (button! fb hits (+ px 18 (* (mod i 3) 216)) (+ py 130 (* (int (/ i 3)) 34)) 206 26 0x337aa2f7
                 expr (:accent pal) [:copilot-run expr]))
      @hits)))

(defn- render-frozen-badges! [fb st]
  (let [th (:theme st) cfg (:shader-cfg st) pal (sh/palette th) hits (atom [])]
    (doseq [{:keys [wid x y]} (wm/compute-layout st)
            :when (get-in st [:windows wid :frozen?])]
      (sh/render-glass-pill! fb (+ x 16) (+ y 16) 270 30 10 th cfg true)
      (ec.gfx/draw-text fb (+ x 28) (+ y 27) "❄ CGROUP FROZEN · 0.0% CPU" (:fg pal) 1)
      (swap! hits conj {:x (+ x 16) :y (+ y 16) :w 270 :h 30 :action [:freeze wid]}))
    @hits))

(defn render!
  "Draw the shell over the composited windows; returns its hit rectangles,
   topmost last."
  [fb st]
  (vec (concat (render-frozen-badges! fb st)
               (loom/render! fb st)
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
