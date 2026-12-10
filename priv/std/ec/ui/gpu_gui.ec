;; Enchant Portable UI — Dual-Style GPU GUI Renderer (`ec.ui.gpu-gui`).
;;
;; Renders the EXACT SAME Hiccup + `:look` + Loom Parts/Motifs + GPUI/CUI
;; semantic primitives (`:progress`, `:checkbox`, `:disclosure`, `:icon`, `:dialog`)
;; in TWO live-selectable rendering styles:
;;   - `:modern` (default, GPUI/Loom):
;;       * Antialiased FreeType 2 TrueType typography (Adwaita/Open Sans + JetBrains Mono)
;;       * Silky antialiased SDF rounded quads, subtle elevation shadows, floating modal scrims
;;       * Real graphical progress pill tracks, rounded checkboxes + SDF checkmarks, vector chevrons
;;   - `:retro` (8x8 pixel-art heritage):
;;       * Pure-Enchant SPIR-V 1.3 Vulkan compute shader (`ec.ui.gpu-shader`)
;;       * Crisp 8x8 bitmap font & classic ASCII-style controls
(ns ec.ui.gpu-gui
  (:require [clojure.string       :as str]
            [ec.ui.gpu-shader     :as gpu-sh]
            [ec.ui.layout         :as layout]
            [ec.ui.live           :as live]
            [ec.ui.theme          :as theme]
            [ec.ui.tui            :as tui]
            [ec.ui.wayland-client :as wl]))

(defn active-style [session]
  (or (:style @(:state session))
      (:style @(:ui session))
      :modern))

;; ── Retro Scene Packing (Vulkan SPIR-V Quad Buffer + 8x8 Text List) ─────────

(defn- clamp-u32 [v]
  (max 0 (int v)))

(defn- pack-quad!
  [quads-a [x y w h] [cx cy cw ch] fill-argb border-argb bw radius]
  (let [x0 (max x cx)
        y0 (max y cy)
        x1 (min (+ x w) (+ cx cw))
        y1 (min (+ y h) (+ cy ch))
        rw (- x1 x0)
        rh (- y1 y0)]
    (when (and (pos? rw) (pos? rh) (or (pos? fill-argb) (and (pos? bw) (pos? border-argb))))
      (let [r-clamped (min (max 0 (int radius)) (quot rw 2) (quot rh 2))]
        (swap! quads-a into
               [(clamp-u32 x0) (clamp-u32 y0) (clamp-u32 rw) (clamp-u32 rh)
                (clamp-u32 fill-argb) (clamp-u32 border-argb)
                (clamp-u32 bw) (clamp-u32 r-clamped)])))))

(defn- retro-progress-str [attrs]
  (let [v     (max 0 (or (:value attrs) 0))
        mx    (max 1 (or (:max attrs) 100))
        width (max 6 (or (:width attrs) 8))
        fill  (int (+ 0.5 (* (min 1.0 (/ (* 1.0 v) mx)) width)))
        cap   (:caption attrs)]
    (str "[" (apply str (repeat fill "#")) (apply str (repeat (max 0 (- width fill)) "-")) "]"
         (when cap (str " " cap)))))

(defn build-scene
  "Compile laid-out Hiccup nodes into a Retro GPU quad + text scene."
  [nodes th ui-state]
  (let [clear-argb (theme/rgb->argb (get-in th [:surfaces :base]))
        focus-k    (:focus ui-state)
        hover-k    (:hover ui-state)
        cursors    (or (:cursors ui-state) {})
        quads-t    (atom [])
        cpu-quads  (atom [])
        texts      (atom [])]
    (doseq [nd nodes]
      (let [kind     (:kind nd)
            ir       (:ir nd)
            attrs    (:attrs nd)
            k        (:key nd)
            focused? (and (some? k) (= k focus-k))
            hovered? (and (some? k) (= k hover-k))
            c        (theme/resolve-node-colors th ir focused? hovered?)
            rect     (:rect nd)
            inner    (:inner nd)
            clip     (:clip nd)
            iclip    (:inner-clip nd)
            [ix iy iw ih] inner
            fill-u32   (if (:bg c) (theme/rgb->argb (:bg c)) 0)
            border-u32 (if (:border c) (theme/rgb->argb (:border c)) 0)
            bw         (if (or (pos? (:bw nd)) focused?) (max 1 (:border-w c)) 0)
            rad        (:radius c)
            fg-u32     (theme/rgb->argb (:fg c))
            scale      (layout/text-scale layout/gui-retro-metrics ir)
            lh         (:line-h nd)
            cw         (:char-w nd)]
        (when (and (not (contains? #{:progress :checkbox :disclosure :icon} kind))
                   (or (pos? fill-u32) (and (pos? bw) (pos? border-u32))))
          (pack-quad! quads-t rect clip fill-u32 border-u32 bw rad)
          (swap! cpu-quads conj {:rect rect :clip clip :fill fill-u32
                                 :border border-u32 :bw bw :radius rad}))
        (cond
          (= kind :hr)
          (let [[rx ry rw _] rect
                lcol (theme/rgb->argb (or (:border c) (get-in th [:lines :subtle])))]
            (pack-quad! quads-t [rx ry rw 1] clip lcol 0 0 0)
            (swap! cpu-quads conj {:rect [rx ry rw 1] :clip clip :fill lcol :border 0 :bw 0 :radius 0}))

          (= kind :progress)
          (let [s   (retro-progress-str attrs)
                ps  (theme/resolve-paint th (or (:tone attrs) :success) :soft)
                bg  (theme/rgb->argb (:bg ps))
                fg  (theme/rgb->argb (:fg ps))
                bd  (theme/rgb->argb (:border ps))
                [rx ry rw rh] rect]
            (pack-quad! quads-t [rx ry rw rh] clip bg bd 1 4)
            (swap! cpu-quads conj {:rect [rx ry rw rh] :clip clip :fill bg :border bd :bw 1 :radius 4})
            (swap! texts conj {:x (+ rx 4) :y (+ ry (quot (max 0 (- rh 8)) 2)) :text s
                               :argb fg :scale 1 :clip clip}))

          (= kind :checkbox)
          (let [chk? (boolean (:checked? attrs))
                ps   (theme/resolve-paint th (if chk? :success :neutral) (if chk? :soft :plain))
                bg   (if (:bg ps) (theme/rgb->argb (:bg ps)) 0)
                fg   (theme/rgb->argb (:fg ps))
                bd   (theme/rgb->argb (or (:border ps) (get-in th [:lines :subtle])))
                [rx ry rw rh] rect
                txt  (str (if chk? "[x] " "[ ] ") (:text nd))]
            (pack-quad! quads-t [rx ry rw rh] clip bg bd 1 4)
            (swap! cpu-quads conj {:rect [rx ry rw rh] :clip clip :fill bg :border bd :bw 1 :radius 4})
            (swap! texts conj {:x (+ rx 6) :y (+ ry (quot (max 0 (- rh 8)) 2)) :text txt
                               :argb fg :scale 1 :clip clip}))

          (= kind :disclosure)
          (let [[rx ry rw rh] rect
                bd (theme/rgb->argb (get-in th [:lines :subtle]))
                ch (if (:open? attrs) "v" ">")]
            (pack-quad! quads-t [rx ry rw rh] clip 0 bd 1 4)
            (swap! cpu-quads conj {:rect [rx ry rw rh] :clip clip :fill 0 :border bd :bw 1 :radius 4})
            (swap! texts conj {:x (+ rx (quot (max 0 (- rw 8)) 2))
                               :y (+ ry (quot (max 0 (- rh 8)) 2))
                               :text ch :argb fg-u32 :scale 1 :clip clip}))

          (or (= kind :text) (= kind :leaf))
          (let [lines (or (:lines nd) [])
                y-off (quot (max 0 (- lh (* 8 scale))) 2)]
            (loop [i 0]
              (when (< i (count lines))
                (let [ln (nth lines i)]
                  (when (not (empty? ln))
                    (swap! texts conj {:x ix :y (+ iy (* i lh) y-off) :text ln
                                       :argb fg-u32 :scale scale :clip iclip})))
                (recur (inc i)))))

          (= kind :input)
          (let [val-s    (str (or (:value nd) ""))
                ph       (str (or (:placeholder nd) ""))
                empty-v? (empty? val-s)
                shown    (if (and empty-v? (not focused?)) ph val-s)
                t-argb   (if (and empty-v? (not focused?))
                           (theme/rgb->argb (get-in th [:inks :text-3]))
                           fg-u32)
                cur      (layout/clamp-cursor val-s (or (get cursors k) (count val-s)))
                vis-cols (max 1 (quot iw (max 1 cw)))
                hscroll  (max 0 (- cur (max 0 (- vis-cols 2))))
                vis      (if (< hscroll (count shown)) (subs shown hscroll) "")
                y-off    (quot (max 0 (- lh 8)) 2)]
            (when (not (empty? vis))
              (swap! texts conj {:x ix :y (+ iy y-off) :text vis :argb t-argb :scale 1 :clip iclip}))
            (when focused?
              (let [cx-px (+ ix (* (- cur hscroll) cw))
                    caret (theme/rgb->argb (get-in th [:lines :focus]))]
                (pack-quad! quads-t [cx-px iy 2 lh] iclip caret 0 0 0)
                (swap! cpu-quads conj {:rect [cx-px iy 2 lh] :clip iclip :fill caret :border 0 :bw 0 :radius 0}))))

          (= kind :textarea)
          (let [val-s    (str (or (:value nd) ""))
                lines    (or (:lines nd) [""])
                cur      (layout/clamp-cursor val-s (or (get cursors k) (count val-s)))
                lc       (layout/cursor->line-col val-s cur)
                cur-ln   (:line lc)
                cur-col  (:col lc)
                vis-rows (max 1 (quot ih (max 1 lh)))
                sy0      (or (:scroll-y nd) 0)
                sy       (cond
                           (< cur-ln sy0) cur-ln
                           (>= cur-ln (+ sy0 vis-rows)) (- cur-ln vis-rows -1)
                           :else sy0)
                gutter-px (* 4 cw)
                text-x    (+ ix gutter-px)
                text-w    (max cw (- iw gutter-px))
                vis-cols  (max 1 (quot text-w cw))
                y-off     (quot (max 0 (- lh 8)) 2)
                ln-fg     (theme/rgb->argb (get-in th [:inks :text-3]))
                act-fg    (theme/rgb->argb (get-in th [:inks :accent]))
                hl-bg     (theme/rgb->argb (get-in th [:surfaces :inset]))]
            (loop [row 0]
              (when (< row vis-rows)
                (let [li (+ sy row)
                      py (+ iy (* row lh))]
                  (when (< li (count lines))
                    (let [ln-s (nth lines li)
                          lnum (str (inc li))
                          pad-l (str (apply str (repeat (max 0 (- 3 (count lnum))) " ")) lnum)
                          act? (and focused? (= li cur-ln))
                          hscr (if act? (max 0 (- cur-col (max 0 (- vis-cols 2)))) 0)
                          vis0 (if (< hscr (count ln-s)) (subs ln-s hscr) "")
                          ovf? (> (count vis0) vis-cols)
                          vis  (if ovf? (str (subs vis0 0 (max 0 (dec vis-cols))) ">") vis0)]
                      (when act?
                        (pack-quad! quads-t [ix py iw lh] iclip hl-bg 0 0 0)
                        (swap! cpu-quads conj {:rect [ix py iw lh] :clip iclip :fill hl-bg :border 0 :bw 0 :radius 0}))
                      (swap! texts conj {:x ix :y (+ py y-off) :text pad-l
                                         :argb (if act? act-fg ln-fg) :scale 1 :clip iclip})
                      (when (not (empty? vis))
                        (swap! texts conj {:x text-x :y (+ py y-off) :text vis
                                           :argb fg-u32 :scale 1 :clip iclip}))
                      (when act?
                        (let [cx-px (+ text-x (* (- cur-col hscr) cw))
                              caret (theme/rgb->argb (get-in th [:lines :focus]))]
                          (pack-quad! quads-t [cx-px py 2 lh] iclip caret 0 0 0)
                          (swap! cpu-quads conj {:rect [cx-px py 2 lh] :clip iclip :fill caret :border 0 :bw 0 :radius 0})))))
                  (recur (inc row))))))

          :else nil)))
    {:clear-argb clear-argb
     :quad-words @quads-t
     :cpu-quads  @cpu-quads
     :texts      @texts}))

;; ── Modern GPUI/Loom Antialiased TrueType + Vector SDF Painter ──────────────

(defn- draw-text-modern! [fb-id x y text argb metrics ir [cx cy cw ch]]
  (when (not (empty? (str (or text ""))))
    (let [[fk px _] (layout/font-spec-for metrics ir)]
      (ec.gfx/draw-text-aa fb-id x y (str text) argb fk px cx cy cw ch))))

(defn paint-modern-to-fb!
  "Render laid-out nodes with silky antialiased SDF rounded quads, FreeType 2
   TrueType fonts, soft drop shadows, floating modal scrims, and real graphical
   GPUI/CUI primitives (`:progress`, `:checkbox`, `:disclosure`, `:icon`)."
  [fb-id w h nodes th ui-state gpu-ctx]
  (let [metrics    layout/gui-modern-metrics
        clear-argb (theme/rgb->argb (get-in th [:surfaces :base]))
        focus-k    (:focus ui-state)
        hover-k    (:hover ui-state)
        cursors    (or (:cursors ui-state) {})
        light?     (= (:mode th) :light)
        ;; Fast Vulkan GPU clear pass when available, else CPU fill
        gpu-res    (if (and gpu-ctx (:available gpu-ctx) (= (:w gpu-ctx) w) (= (:h gpu-ctx) h))
                     (try (gpu-sh/render-quads-to-fb! gpu-ctx fb-id w h clear-argb [])
                          (catch _ {:gpu? false}))
                     {:gpu? false})
        texts-log  (atom [])]
    (when-not (:gpu? gpu-res)
      (ec.gfx/fill-rect fb-id 0 0 w h clear-argb))
    (doseq [nd nodes]
      (let [kind     (:kind nd)
            tag      (:tag nd)
            ir       (:ir nd)
            attrs    (:attrs nd)
            k        (:key nd)
            focused? (and (some? k) (= k focus-k))
            hovered? (and (some? k) (= k hover-k))
            c        (theme/resolve-node-colors th ir focused? hovered?)
            rect     (:rect nd)
            [rx ry rw rh] rect
            inner    (:inner nd)
            [ix iy iw ih] inner
            clip     (:clip nd)
            [cx cy cw ch] clip
            iclip    (:inner-clip nd)
            [icx icy icw ich] iclip
            fill-u32   (if (:bg c) (theme/rgb->argb (:bg c)) 0)
            border-u32 (if (:border c) (theme/rgb->argb (:border c)) 0)
            bw         (if (or (pos? (:bw nd)) focused?) (max 1 (:border-w c)) 0)
            rad        (:radius c)
            fg-u32     (theme/rgb->argb (:fg c))
            lh         (:line-h nd)]

        ;; 1. Floating :dialog scrim + soft drop shadow
        (when (= tag :dialog)
          (ec.gfx/fill-rect fb-id 0 0 w h (if light? 0x55000000 0x99000000))
          (ec.gfx/drop-shadow fb-id rx (+ ry 6) rw rh (max 10 rad) 26 (if light? 64 140) 0 0 w h))

        ;; 2. Subtle card/panel elevation shadow on light theme
        (when (and light? (contains? #{:section} tag))
          (ec.gfx/drop-shadow fb-id rx (+ ry 2) rw rh (max 8 rad) 10 20 cx cy cw ch))

        ;; 3. Antialiased SDF rounded surface quad
        (when (and (not (contains? #{:progress :checkbox :disclosure :icon} kind))
                   (or (pos? fill-u32) (and (pos? bw) (pos? border-u32))))
          (ec.gfx/rounded-rect fb-id rx ry rw rh rad fill-u32 border-u32 bw cx cy cw ch))

        ;; 4. Content & Semantic GPUI/CUI Primitives
        (cond
          (= kind :hr)
          (let [lcol (theme/rgb->argb (or (:border c) (get-in th [:lines :subtle])))]
            (ec.gfx/fill-rect fb-id rx ry rw 1 lcol))

          ;; ── Real Smooth Pill Progress Bar ───────────────────────────────
          (= kind :progress)
          (let [v      (max 0 (or (:value attrs) 0))
                mx     (max 1 (or (:max attrs) 100))
                ratio  (min 1.0 (/ (* 1.0 v) mx))
                bar-w  (or (:bar-w attrs) 84)
                bar-h  7
                bar-y  (+ ry (quot (max 0 (- rh bar-h)) 2))
                fill-w (max (if (pos? v) 6 0) (int (+ 0.5 (* ratio bar-w))))
                track  (theme/rgb->argb (get-in th [:surfaces :sunken]))
                tr-bd  (theme/rgb->argb (get-in th [:lines :subtle]))
                ps     (theme/resolve-paint th (or (:tone attrs) :success) :solid)
                fcol   (theme/rgb->argb (:bg ps))
                cap    (str (or (:caption attrs) ""))]
            (ec.gfx/rounded-rect fb-id rx bar-y bar-w bar-h 4 track tr-bd 1 cx cy cw ch)
            (when (pos? fill-w)
              (ec.gfx/rounded-rect fb-id rx bar-y fill-w bar-h 4 fcol 0 0 cx cy cw ch))
            (when (not (empty? cap))
              (let [cap-fg (theme/rgb->argb (get-in th [:inks :text-2]))
                    ty     (+ ry (quot (max 0 (- rh 15)) 2))]
                (draw-text-modern! fb-id (+ rx bar-w 8) ty cap cap-fg metrics {:type :mono-label} clip)
                (swap! texts-log conj {:text cap}))))

          ;; ── Real Rounded Checkbox + Antialiased SDF Checkmark ───────────
          (= kind :checkbox)
          (let [chk?  (boolean (:checked? attrs))
                box   16
                bx    ix
                by    (+ iy (quot (max 0 (- ih box)) 2))
                ps    (theme/resolve-paint th :success :solid)
                bg    (if chk? (theme/rgb->argb (:bg ps)) (theme/rgb->argb (get-in th [:surfaces :field])))
                bd    (if chk? (theme/rgb->argb (:border ps)) (theme/rgb->argb (get-in th [:lines :normal])))
                ck-fg (theme/rgb->argb (:fg ps))
                lbl   (str (or (:text nd) ""))
                l-fg  (theme/rgb->argb (get-in th [:inks (if chk? :text-2 :text)]))
                ty    (+ iy (quot (max 0 (- ih 19)) 2))]
            (when hovered?
              (ec.gfx/rounded-rect fb-id rx ry rw rh 6 (theme/rgb->argb (get-in th [:surfaces :hover])) 0 0 cx cy cw ch))
            (ec.gfx/rounded-rect fb-id bx by box box 4 bg bd 1 cx cy cw ch)
            (when chk?
              (ec.gfx/draw-icon fb-id "check" (+ bx 2) (+ by 2) (- box 4) ck-fg cx cy cw ch))
            (when (not (empty? lbl))
              (draw-text-modern! fb-id (+ bx box 9) ty lbl l-fg metrics {:type :body} clip)
              (swap! texts-log conj {:text lbl})))

          ;; ── Real Antialiased Vector Disclosure Chevron ──────────────────
          (= kind :disclosure)
          (let [open? (boolean (:open? attrs))
                isz   14
                ix0   (+ rx (quot (max 0 (- rw isz)) 2))
                iy0   (+ ry (quot (max 0 (- rh isz)) 2))
                ic    (theme/rgb->argb (get-in th [:inks (if hovered? :text :text-3)]))]
            (when hovered?
              (ec.gfx/rounded-rect fb-id rx ry rw rh 5 (theme/rgb->argb (get-in th [:surfaces :hover])) 0 0 cx cy cw ch))
            (ec.gfx/draw-icon fb-id (if open? "chevron-down" "chevron-right") ix0 iy0 isz ic cx cy cw ch))

          ;; ── Standalone SDF Vector Icon ──────────────────────────────────
          (= kind :icon)
          (let [nm  (name (or (:name attrs) :dot))
                sz  (or (:size attrs) 14)
                ic  (theme/rgb->argb (or (get-in th [:inks (:tone attrs)]) (get-in th [:inks :text-2])))]
            (ec.gfx/draw-icon fb-id nm rx ry sz ic cx cy cw ch))

          ;; ── Antialiased TrueType Text Leaf ──────────────────────────────
          (or (= kind :text) (= kind :leaf))
          (let [lines (or (:lines nd) [])
                [fk px _] (layout/font-spec-for metrics ir)
                tm    (try (ec.gfx/measure-text "Ag" fk px) (catch _ {:h px}))
                th-px (or (:h tm) px)
                y-off (quot (max 0 (- lh th-px)) 2)]
            (loop [i 0]
              (when (< i (count lines))
                (let [ln (nth lines i)]
                  (when (not (empty? ln))
                    (ec.gfx/draw-text-aa fb-id ix (+ iy (* i lh) y-off) ln fg-u32 fk px icx icy icw ich)
                    (swap! texts-log conj {:text ln})))
                (recur (inc i)))))

          ;; ── Antialiased JetBrains Mono Single-Line Input ────────────────
          (= kind :input)
          (let [val-s    (str (or (:value nd) ""))
                ph       (str (or (:placeholder nd) ""))
                empty-v? (empty? val-s)
                shown    (if (and empty-v? (not focused?)) ph val-s)
                t-argb   (if (and empty-v? (not focused?))
                           (theme/rgb->argb (get-in th [:inks :text-3]))
                           fg-u32)
                [fk px _] (layout/font-spec-for metrics ir)
                cur      (layout/clamp-cursor val-s (or (get cursors k) (count val-s)))
                mcw      (max 7 (:w (try (ec.gfx/measure-text "M" fk px) (catch _ {:w 8}))))
                vis-cols (max 1 (quot iw mcw))
                hscroll  (max 0 (- cur (max 0 (- vis-cols 2))))
                vis      (if (< hscroll (count shown)) (subs shown hscroll) "")
                y-off    (quot (max 0 (- ih 17)) 2)]
            (when (not (empty? vis))
              (ec.gfx/draw-text-aa fb-id ix (+ iy y-off) vis t-argb fk px icx icy icw ich)
              (swap! texts-log conj {:text vis}))
            (when focused?
              (let [pre   (if (> cur hscroll) (subs val-s hscroll cur) "")
                    pre-w (:w (try (ec.gfx/measure-text pre fk px) (catch _ {:w (* (count pre) mcw)})))
                    cx-px (+ ix pre-w)
                    caret (theme/rgb->argb (get-in th [:lines :focus]))]
                (ec.gfx/rounded-rect fb-id cx-px (+ iy 1) 2 (max 14 (- ih 2)) 1 caret 0 0 icx icy icw ich))))

          ;; ── Antialiased JetBrains Mono Multiline Org Source Editor ──────
          (= kind :textarea)
          (let [val-s    (str (or (:value nd) ""))
                lines    (or (:lines nd) [""])
                cur      (layout/clamp-cursor val-s (or (get cursors k) (count val-s)))
                lc       (layout/cursor->line-col val-s cur)
                cur-ln   (:line lc)
                cur-col  (:col lc)
                vis-rows (max 1 (quot ih (max 1 lh)))
                sy0      (or (:scroll-y nd) 0)
                sy       (cond
                           (< cur-ln sy0) cur-ln
                           (>= cur-ln (+ sy0 vis-rows)) (- cur-ln vis-rows -1)
                           :else sy0)
                [fk px _] (layout/font-spec-for metrics ir)
                mcw      (max 7 (:w (try (ec.gfx/measure-text "M" fk px) (catch _ {:w 8}))))
                gutter-px (+ (* 3 mcw) 14)
                text-x    (+ ix gutter-px)
                text-w    (max mcw (- iw gutter-px))
                vis-cols  (max 1 (quot text-w mcw))
                y-off     (quot (max 0 (- lh 17)) 2)
                ln-fg     (theme/rgb->argb (get-in th [:inks :text-3]))
                act-fg    (theme/rgb->argb (get-in th [:inks :accent]))
                hl-bg     (theme/rgb->argb (get-in th [:surfaces :inset]))
                sep-col   (theme/rgb->argb (get-in th [:lines :subtle]))]
            ;; Subtle vertical gutter hairline
            (ec.gfx/fill-rect fb-id (+ ix gutter-px -7) iy 1 ih sep-col)
            (loop [row 0]
              (when (< row vis-rows)
                (let [li (+ sy row)
                      py (+ iy (* row lh))]
                  (when (< li (count lines))
                    (let [ln-s (nth lines li)
                          lnum (str (inc li))
                          pad-l (str (apply str (repeat (max 0 (- 3 (count lnum))) " ")) lnum)
                          act? (and focused? (= li cur-ln))
                          hscr (if act? (max 0 (- cur-col (max 0 (- vis-cols 2)))) 0)
                          vis0 (if (< hscr (count ln-s)) (subs ln-s hscr) "")
                          ovf? (> (count vis0) vis-cols)
                          vis  (if ovf? (str (subs vis0 0 (max 0 (dec vis-cols))) "…") vis0)]
                      (when act?
                        (ec.gfx/rounded-rect fb-id ix py iw lh 4 hl-bg 0 0 icx icy icw ich))
                      (ec.gfx/draw-text-aa fb-id ix (+ py y-off) pad-l
                                           (if act? act-fg ln-fg) fk px icx icy icw ich)
                      (when (not (empty? vis))
                        (ec.gfx/draw-text-aa fb-id text-x (+ py y-off) vis
                                             fg-u32 fk px icx icy icw ich)
                        (swap! texts-log conj {:text vis}))
                      (when act?
                        (let [pre   (if (> cur-col hscr) (subs ln-s hscr cur-col) "")
                              pre-w (:w (try (ec.gfx/measure-text pre fk px) (catch _ {:w (* (count pre) mcw)})))
                              cx-px (+ text-x pre-w)
                              caret (theme/rgb->argb (get-in th [:lines :focus]))]
                          (ec.gfx/rounded-rect fb-id cx-px (+ py 2) 2 (max 14 (- lh 4)) 1 caret 0 0 icx icy icw ich))))))
                (recur (inc row)))))

          :else nil)))
    {:gpu (assoc gpu-res :style :modern :quads (count nodes))
     :texts @texts-log}))

;; ── Retro Frame Rasterizer (Vulkan SPIR-V Primary + CPU SDF Fallback) ───────

(defn paint-scene-to-fb!
  [fb-id w h gpu-ctx scene]
  (let [gpu-res (if (and gpu-ctx (:available gpu-ctx) (= (:w gpu-ctx) w) (= (:h gpu-ctx) h))
                  (try
                    (gpu-sh/render-quads-to-fb! gpu-ctx fb-id w h (:clear-argb scene) (:quad-words scene))
                    (catch _ {:gpu? false}))
                  {:gpu? false})]
    (when-not (:gpu? gpu-res)
      (ec.gfx/fill-rect fb-id 0 0 w h (:clear-argb scene))
      (doseq [q (:cpu-quads scene)]
        (let [[x y rw rh] (:rect q)
              [cx cy cw ch] (:clip q)]
          (ec.gfx/rounded-rect fb-id x y rw rh (:radius q) (:fill q) (:border q) (:bw q) cx cy cw ch))))
    (doseq [t (:texts scene)]
      (let [[cx cy cw ch] (:clip t)]
        (ec.gfx/draw-text-clipped fb-id (:x t) (:y t) (:text t) (:argb t) (:scale t) cx cy cw ch)))
    (assoc gpu-res :style :retro)))

(defn render-frame!
  "Render `session` into `fb-id` using the active style (`:modern` or `:retro`)."
  [session fb-id w h gpu-ctx]
  (let [st-kw   (active-style session)
        metrics (layout/gui-metrics-for st-kw)
        hiccup  (live/render-hiccup session)
        ui      @(:ui session)
        th      (theme/get-theme @(:theme session))
        nodes   (layout/layout-tree hiccup w h metrics (:scrolls ui))]
    (if (= st-kw :retro)
      (let [scene (build-scene nodes th ui)
            gres  (paint-scene-to-fb! fb-id w h gpu-ctx scene)]
        {:nodes nodes :scene scene :gpu gres :style :retro})
      (let [mres  (paint-modern-to-fb! fb-id w h nodes th ui gpu-ctx)]
        {:nodes nodes
         :scene {:texts (:texts mres) :cpu-quads nodes}
         :gpu   (:gpu mres)
         :style :modern}))))

;; ── Pixel-Space Mouse/Key Adapter ───────────────────────────────────────────

(defn handle-gui-event! [session nodes ev]
  (let [ui-atom (:ui session)]
    (cond
      (= (:type ev) :close) :quit

      (= (:type ev) :mouse)
      (let [act (:action ev)
            mx  (:x ev)
            my  (:y ev)]
        (cond
          (= act :move)
          (let [nd (layout/hit-test nodes mx my)
                hk (when nd (:key nd))]
            (when (not= hk (:hover @ui-atom))
              (swap! ui-atom assoc :hover hk)))

          (= act :down)
          (when-let [nd (layout/hit-test nodes mx my)]
            (let [k (:key nd)
                  kind (:kind nd)
                  attrs (:attrs nd)]
              (when k (swap! ui-atom assoc :focus k))
              (cond
                (= kind :textarea)
                (let [[ix iy _ _] (:inner nd)
                      cw (max 1 (:char-w nd))
                      lh (max 1 (:line-h nd))
                      sy (or (:scroll-y nd) 0)
                      ln (+ sy (quot (max 0 (- my iy)) lh))
                      gutter-px (+ (* 3 cw) 14)
                      col (quot (max 0 (- mx ix gutter-px)) cw)
                      pos (layout/line-col->cursor (:value nd) ln col)]
                  (swap! ui-atom assoc-in [:cursors k] pos))

                (= kind :input)
                (let [[ix _ _ _] (:inner nd)
                      cw (max 1 (:char-w nd))
                      pos (layout/clamp-cursor (:value nd) (quot (max 0 (- mx ix)) cw))]
                  (swap! ui-atom assoc-in [:cursors k] pos))

                (:on-click attrs)
                (live/dispatch! session (:on-click attrs))

                :else nil)))

          (or (= act :wheel-up) (= act :wheel-down))
          (when-let [sn (layout/hit-scroll nodes mx my)]
            (let [k (:key sn)
                  d (if (= act :wheel-up) -3 3)]
              (swap! ui-atom update-in [:scrolls k] (fn [v] (max 0 (+ (or v 0) d))))))

          :else nil)
        :ok)

      (= (:type ev) :key)
      (tui/handle-input-event! session nodes ev)

      :else :ok)))

;; ── Headless Single-Frame Render (PNG & PPM Screenshots) ────────────────────

(defn render-headless
  [session {:keys [width height screenshot]}]
  (let [w       (or width 1080)
        h       (or height 720)
        fb      (ec.gfx/create w h)
        gpu-ctx (gpu-sh/create-gpu-ctx w h)
        res     (render-frame! session fb w h gpu-ctx)]
    (when (and (string? screenshot) (not (str/blank? screenshot)))
      (if (str/ends-with? (str/lower-case screenshot) ".png")
        (try (ec.gfx/write-png fb screenshot)
             (catch _ (ec.gfx/write-ppm fb screenshot)))
        (ec.gfx/write-ppm fb screenshot)))
    (gpu-sh/free-gpu-ctx! gpu-ctx)
    (assoc res :fb fb :w w :h h)))

;; ── Live Interactive Wayland Event Loop ─────────────────────────────────────

(defn run!
  [session opts]
  (swap! (:ui session) assoc :target :gui)
  (let [w0 (or (:width opts) 1080)
        h0 (or (:height opts) 720)]
    (if (and (:screenshot opts) (:headless opts))
      (let [r (render-headless session {:width w0 :height h0 :screenshot (:screenshot opts)})]
        (println (str "[ec.ui.gpu-gui] rendered headless " w0 "x" h0
                      " style=" (:style r)
                      " gpu=" (:gpu? (:gpu r))
                      " -> " (:screenshot opts)))
        r)
      (let [wlc      (wl/connect! {:path (:wayland-socket opts)
                                   :title (or (:title opts) (:title session) "Enchant")
                                   :width w0 :height h0})
            repl-srv (live/start-repl-server! {:port (:repl-port opts)
                                               :socket (:repl-socket opts)})
            w-a      (atom w0)
            h-a      (atom h0)
            fb-id    (ec.gfx/create w0 h0)
            gpu-a    (atom (gpu-sh/create-gpu-ctx w0 h0))
            nodes-a  (atom [])
            last-rev (atom -1)
            repaint! (fn [force?]
                       (let [rev @(:rev session)]
                         (when (and (:configured? @wlc) (or force? (not= rev @last-rev)))
                           (let [w   @w-a
                                 h   @h-a
                                 res (render-frame! session fb-id w h @gpu-a)]
                             (reset! nodes-a (:nodes res))
                             (wl/present-fb! wlc fb-id w h)
                             (reset! last-rev rev)))))]
        (reset! (:surface session)
                {:kind :gui
                 :fb-id fb-id
                 :w-atom w-a
                 :h-atom h-a
                 :nodes-atom nodes-a
                 :repaint! repaint!
                 :handle-event! (fn [ev]
                                  (let [res (handle-gui-event! session @nodes-a ev)]
                                    (repaint! true)
                                    res))
                 :screenshot! (fn [path]
                                (repaint! true)
                                (if (str/ends-with? (str/lower-case path) ".png")
                                  (ec.gfx/write-png fb-id path)
                                  (ec.gfx/write-ppm fb-id path))
                                {:ok true :path path :w @w-a :h @h-a
                                 :style (active-style session)
                                 :rev @(:rev session) :gpu (:available @gpu-a)})})
        (println (str "[ec.ui.gpu-gui] connected to Wayland (" (:path @wlc) ")"
                      " | style=" (name (active-style session))
                      " | FreeType=" (:freetype? (ec.gfx/font-info))
                      " | GPU=" (:available @gpu-a)
                      (when (:repl-port opts) (str " | REPL tcp://127.0.0.1:" (:repl-port opts)))))
        (try
          (loop []
            (let [pfds (into [(:fd @wlc)] (live/repl-poll-fds repl-srv))
                  _    (ec.pty/poll [] pfds 16)
                  _    (live/poll-repl-server! repl-srv session)
                  evs  (wl/poll-events! wlc)
                  quit? (reduce (fn [q? e]
                                  (cond
                                    q? true
                                    (= (:type e) :resize)
                                    (let [nw (max 320 (:width e))
                                          nh (max 240 (:height e))]
                                      (reset! w-a nw)
                                      (reset! h-a nh)
                                      (ec.gfx/resize! fb-id nw nh)
                                      (gpu-sh/free-gpu-ctx! @gpu-a)
                                      (reset! gpu-a (gpu-sh/create-gpu-ctx nw nh))
                                      (reset! last-rev -1)
                                      false)
                                    :else
                                    (= :quit (handle-gui-event! session @nodes-a e))))
                                false
                                evs)]
              (if (or quit? (:closed? @wlc))
                :ok
                (do
                  (repaint! false)
                  (recur)))))
          (finally
            (live/stop-repl-server! repl-srv)
            (gpu-sh/free-gpu-ctx! @gpu-a)
            (wl/disconnect! wlc)))))))
