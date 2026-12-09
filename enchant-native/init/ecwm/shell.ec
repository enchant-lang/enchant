;; ecwm/shell.ec — Pure-Enchant Noctalia-Style Floating Pill Bar,
;; Control Center Drawer & Harness Copilot REPL Overlay.
;; Rendered natively in ecwm using first-party frosted-glass & radial-gauge shaders.

(ns ecwm.shell
  (:require [clojure.string :as str]
            [ecwm.shaders :as sh]
            [ecwm.wm :as wm]))

(defn- trunc [s n]
  (let [ss (str (or s ""))]
    (if (> (count ss) n)
      (str (subs ss 0 (max 0 (- n 2))) "..")
      ss)))

(defn- hit? [r px py]
  (and (>= px (:x r)) (< px (+ (:x r) (:w r)))
       (>= py (:y r)) (< py (+ (:y r) (:h r)))))

(defn find-hit [hits px py]
  (first (filter (fn [h] (hit? h px py)) (reverse hits))))

(defn render-bar! [fb st]
  (let [vw (:width st)
        th (:theme st)
        cfg (:shader-cfg st)
        pal (sh/palette th)
        by 8
        bh 38
        hits (atom [])]
    ;; ── LEFT ISLAND: Enchant Logo + Semantic Workspaces + Window Pills ──
    (let [lx 12
          ws-list [[:all "ALL"] [:apps "APPS"] [:sys "SYS"] [:heavy "HEAVY"]]
          wins (wm/visible-windows st)
          lw (+ 108 (* (count ws-list) 56) (* (min 4 (count wins)) 104) 16)]
      (sh/render-glass-pill! fb lx by (min lw 510) bh 14 th cfg false)
      (ec.gfx/draw-text fb (+ lx 12) (+ by 15) "✦ ecwm" (:accent pal) 1)
      ;; Semantic workspace pills
      (loop [i 0 cx (+ lx 76)]
        (when (< i (count ws-list))
          (let [[wkw label] (nth ws-list i)
                act? (= (:workspace st) wkw)
                pw 50]
            (when act?
              (ec.gfx/fill-rect fb cx (+ by 6) pw 26 (:pill-act pal)))
            (ec.gfx/draw-text fb (+ cx 6) (+ by 15) label
                              (if act? (:accent pal) (:muted pal)) 1)
            (swap! hits conj {:x cx :y (+ by 6) :w pw :h 26 :action [:ws wkw]})
            (recur (inc i) (+ cx pw 4)))))
      ;; Open window pills
      (let [base-x (+ lx 76 (* (count ws-list) 54) 8)]
        (loop [i 0 cx base-x]
          (when (and (< i (min 3 (count wins))) (< (+ cx 70) (+ lx 504)))
            (let [w (nth wins i)
                  act? (= (:id w) (:focused st))
                  lbl (str (if (:frozen? w) "❄" "")
                           (trunc (or (:app-id w) (:title w) "win") 7))
                  pw 68]
              (ec.gfx/fill-rect fb cx (+ by 6) pw 26
                                (if act? (:pill-act pal) 0x44ffffff))
              (ec.gfx/draw-text fb (+ cx 6) (+ by 15) lbl
                                (if (:frozen? w) (:accent pal)
                                    (if act? (:fg pal) (:muted pal))) 1)
              (swap! hits conj {:x cx :y (+ by 6) :w pw :h 26 :action [:focus (:id w)]})
              (recur (inc i) (+ cx pw 6)))))))

    ;; ── CENTER ISLAND: Focused Window + Cgroup Telemetry + Quick Actions ──
    (let [cw 372
          cx (int (/ (- vw cw) 2))
          fw (get-in st [:windows (:focused st)])]
      (sh/render-glass-pill! fb cx by cw bh 14 th cfg false)
      (if fw
        (let [title (trunc (or (:title fw) (:app-id fw) "window") 18)
              cg-txt (str (or (:mem-mb fw) 0) "M " (or (:pids fw) 1) "p")]
          (ec.gfx/draw-text fb (+ cx 12) (+ by 10) title (:fg pal) 1)
          (ec.gfx/draw-text fb (+ cx 12) (+ by 23) cg-txt (:accent pal) 1)
          ;; Freeze button
          (let [bx (+ cx 236)]
            (ec.gfx/fill-rect fb bx (+ by 7) 42 24 (if (:frozen? fw) (:accent pal) 0x3338bdf8))
            (ec.gfx/draw-text fb (+ bx 6) (+ by 15) (if (:frozen? fw) "THAW" "❄FRZ") (:fg pal) 1)
            (swap! hits conj {:x bx :y (+ by 7) :w 42 :h 24 :action [:freeze (:id fw)]}))
          ;; Width cycle button
          (let [bx (+ cx 284)]
            (ec.gfx/fill-rect fb bx (+ by 7) 40 24 0x33c084fc)
            (ec.gfx/draw-text fb (+ bx 4) (+ by 15) "WIDE" (:fg pal) 1)
            (swap! hits conj {:x bx :y (+ by 7) :w 40 :h 24 :action [:width]}))
          ;; Close button
          (let [bx (+ cx 330)]
            (ec.gfx/fill-rect fb bx (+ by 7) 30 24 0x44f87171)
            (ec.gfx/draw-text fb (+ bx 11) (+ by 15) "×" (:danger pal) 1)
            (swap! hits conj {:x bx :y (+ by 7) :w 30 :h 24 :action [:close (:id fw)]})))
        (ec.gfx/draw-text fb (+ cx 24) (+ by 15) "EnchantOS Pure Wayland · Click ✦" (:muted pal) 1)))

    ;; ── RIGHT ISLAND: Gauges + FPS/Shader + Copilot + Theme + Control ──
    (let [rw 406
          rx (- vw rw 12)]
      (sh/render-glass-pill! fb rx by rw bh 14 th cfg false)
      ;; CPU radial gauge shader
      (ec.gfx/shader fb :radial-gauge (+ rx 10) (+ by 7) 24 24
        {:pct (/ (or (:cpu-pct st) 12) 100.0) :fg (:accent pal) :track 0x33ffffff :thick 3.0})
      (ec.gfx/draw-text fb (+ rx 38) (+ by 10) (str "CPU " (or (:cpu-pct st) 0) "%") (:fg pal) 1)
      (ec.gfx/draw-text fb (+ rx 38) (+ by 22) (str "SHD " (int (/ (or (:last-shader-us st) 0) 1000.0)) "ms") (:muted pal) 1)
      ;; RAM radial gauge shader
      (ec.gfx/shader fb :radial-gauge (+ rx 106) (+ by 7) 24 24
        {:pct (/ (or (:ram-pct st) 18) 100.0) :fg (:accent2 pal) :track 0x33ffffff :thick 3.0})
      (ec.gfx/draw-text fb (+ rx 134) (+ by 10) (str "RAM " (or (:ram-pct st) 0) "%") (:fg pal) 1)
      (ec.gfx/draw-text fb (+ rx 134) (+ by 22) (str (or (:fps st) 0) " FPS") (:ok pal) 1)
      ;; Copilot button
      (let [bx (+ rx 200)]
        (ec.gfx/fill-rect fb bx (+ by 7) 72 24 (if (:copilot? st) (:pill-act pal) 0x33c084fc))
        (ec.gfx/draw-text fb (+ bx 6) (+ by 15) "✦ REPL" (:accent2 pal) 1)
        (swap! hits conj {:x bx :y (+ by 7) :w 72 :h 24 :action [:toggle-copilot]}))
      ;; Theme pill
      (let [bx (+ rx 278)]
        (ec.gfx/fill-rect fb bx (+ by 7) 54 24 0x3338bdf8)
        (ec.gfx/draw-text fb (+ bx 6) (+ by 15) (:name pal) (:accent pal) 1)
        (swap! hits conj {:x bx :y (+ by 7) :w 54 :h 24 :action [:cycle-theme]}))
      ;; Control Center toggle
      (let [bx (+ rx 338)]
        (ec.gfx/fill-rect fb bx (+ by 7) 58 24 (if (:control? st) (:pill-act pal) 0x33ffffff))
        (ec.gfx/draw-text fb (+ bx 6) (+ by 15) "⚙ CTL" (:fg pal) 1)
        (swap! hits conj {:x bx :y (+ by 7) :w 58 :h 24 :action [:toggle-control]})))

    @hits))

(defn render-control-center! [fb st]
  (if-not (:control? st)
    []
    (let [vw (:width st)
          th (:theme st)
          cfg (:shader-cfg st)
          pal (sh/palette th)
          pw 340
          ph 348
          px (- vw pw 16)
          py 58
          hits (atom [])]
      (sh/render-glass-pill! fb px py pw ph 16 th cfg false)
      (ec.gfx/draw-text fb (+ px 16) (+ py 14) "ENCHANT CONTROL CENTER" (:accent pal) 1)
      ;; Layout mode selector
      (ec.gfx/draw-text fb (+ px 16) (+ py 38) "WM LAYOUT MODE" (:muted pal) 1)
      (doseq [[i [m lbl]] (map-indexed vector [[:scroll "SCROLL"] [:tile "TILE"] [:monocle "MONOCLE"]])]
        (let [bx (+ px 16 (* i 104)) by (+ py 54)]
          (ec.gfx/fill-rect fb bx by 96 26 (if (= (:mode st) m) (:pill-act pal) 0x33ffffff))
          (ec.gfx/draw-text fb (+ bx 14) (+ by 9) lbl (:fg pal) 1)
          (swap! hits conj {:x bx :y by :w 96 :h 26 :action [:mode m]})))
      ;; First-party Shaders toggles
      (ec.gfx/draw-text fb (+ px 16) (+ py 96) "FIRST-PARTY SHADERS" (:muted pal) 1)
      (doseq [[i [k lbl]] (map-indexed vector [[:aurora? "Aurora Mesh"]
                                               [:glass? "Frosted Glass"]
                                               [:focus-aura? "Focus Aura"]
                                               [:frozen-fx? "Frozen Frost"]])]
        (let [bx (+ px 16 (* (mod i 2) 156))
              by (+ py 112 (* (int (/ i 2)) 32))
              on? (get cfg k)]
          (ec.gfx/fill-rect fb bx by 148 26 (if on? (:pill-act pal) 0x22ffffff))
          (ec.gfx/draw-text fb (+ bx 8) (+ by 9) (str (if on? "● " "  ") lbl)
                            (if on? (:ok pal) (:muted pal)) 1)
          (swap! hits conj {:x bx :y by :w 148 :h 26 :action [:toggle-shader k]})))
      ;; Quick App Launchers (isolated ecinit cgroups!)
      (ec.gfx/draw-text fb (+ px 16) (+ py 188) "LAUNCH IN ECINIT CGROUP" (:muted pal) 1)
      (doseq [[i [app lbl]] (map-indexed vector [[:browser "Browser"] [:foot "Shell"] [:ectop "ectop"]])]
        (let [bx (+ px 16 (* i 104)) by (+ py 204)]
          (ec.gfx/fill-rect fb bx by 96 28 0x4438bdf8)
          (ec.gfx/draw-text fb (+ bx 12) (+ by 10) lbl (:fg pal) 1)
          (swap! hits conj {:x bx :y by :w 96 :h 28 :action [:launch app]})))
      ;; Time-Travel Undo & Benchmarks
      (let [by (+ py 248)]
        (ec.gfx/fill-rect fb (+ px 16) by 148 28 0x44c084fc)
        (ec.gfx/draw-text fb (+ px 26) (+ by 10)
                          (str "◀ UNDO (" (count (:undo-stack st)) ")") (:fg pal) 1)
        (swap! hits conj {:x (+ px 16) :y by :w 148 :h 28 :action [:undo]})
        (ec.gfx/fill-rect fb (+ px 174) by 148 28 0x3334d399)
        (ec.gfx/draw-text fb (+ px 184) (+ by 10) "▶ SCROLL NEXT" (:ok pal) 1)
        (swap! hits conj {:x (+ px 174) :y by :w 148 :h 28 :action [:focus-next]}))
      ;; Live benchmark readout
      (ec.gfx/draw-text fb (+ px 16) (+ py 294)
                        (str "SHADER: " (or (:last-shader-us st) 0) "us  BLIT: " (or (:last-blit-us st) 0) "us")
                        (:accent pal) 1)
      (ec.gfx/draw-text fb (+ px 16) (+ py 314)
                        (str "FRAME:  " (or (:last-frame-us st) 0) "us  WINS: " (count (:windows st)))
                        (:muted pal) 1)
      @hits)))

(defn render-copilot! [fb st]
  (if-not (:copilot? st)
    []
    (let [vw (:width st)
          th (:theme st)
          cfg (:shader-cfg st)
          pal (sh/palette th)
          pw 680
          ph 210
          px (int (/ (- vw pw) 2))
          py 72
          hits (atom [])]
      (sh/render-glass-pill! fb px py pw ph 16 th cfg false)
      (ec.gfx/draw-text fb (+ px 18) (+ py 14) "✦ ENCHANT HARNESS COPILOT · LIVE COMPOSITOR REPL" (:accent2 pal) 1)
      ;; Input box
      (ec.gfx/fill-rect fb (+ px 16) (+ py 36) (- pw 32) 32 0xaa060a12)
      (ec.gfx/draw-text fb (+ px 24) (+ py 48)
                        (str "> " (or (:copilot-input st) "") "_")
                        (:fg pal) 1)
      ;; Result output
      (ec.gfx/draw-text fb (+ px 20) (+ py 82)
                        (trunc (or (:copilot-out st) "Type (help), (theme :dusk), (mode :tile), (freeze!), (launch :firefox)") 78)
                        (:ok pal) 1)
      ;; One-click preset Enchant expressions!
      (ec.gfx/draw-text fb (+ px 20) (+ py 112) "QUICK LIVE-EVAL PRESETS (ZERO RESTART):" (:muted pal) 1)
      (doseq [[i expr] (map-indexed vector
                         ["(theme :dusk)"
                          "(mode :tile)"
                          "(shader :blur 16)"
                          "(freeze!)"
                          "(launch :browser)"
                          "(undo!)"])]
        (let [col (mod i 3)
              row (int (/ i 3))
              bx (+ px 18 (* col 216))
              by (+ py 130 (* row 34))]
          (ec.gfx/fill-rect fb bx by 206 26 0x337aa2f7)
          (ec.gfx/draw-text fb (+ bx 8) (+ by 9) expr (:accent pal) 1)
          (swap! hits conj {:x bx :y by :w 206 :h 26 :action [:copilot-run expr]})))
      @hits)))
