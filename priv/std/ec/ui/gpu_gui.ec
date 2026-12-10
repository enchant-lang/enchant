;; Enchant Portable UI — Dual-Style GPU GUI Renderer (`ec.ui.gpu-gui`).
;;
;; Renders the EXACT SAME Hiccup + `:look` + Loom Parts/Motifs + semantic
;; primitives (`:progress`, `:checkbox`, `:disclosure`, `:icon`, `:dialog`)
;; in TWO live-selectable rendering styles:
;;   - `:modern` (default, shadcn/ui-inspired):
;;       * Antialiased FreeType 2 TrueType typography (Adwaita/Open Sans + JetBrains Mono)
;;       * Crisp 1px hairlines, shadcn Zinc dark/light contrast, translucent focus rings, elevation shadows
;;       * Real smooth pill progress tracks, high-contrast rounded checkboxes + SDF checkmarks, vector chevrons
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

(defn- sc-px [v sc]
  (if (zero? v) 0 (max 1 (int (+ 0.5 (* (double v) sc))))))

(defn build-scene
  "Compile laid-out Hiccup nodes into a Retro GPU quad + text scene."
  ([nodes th ui-state] (build-scene nodes th ui-state 1.0))
  ([nodes th ui-state dpi-scale]
   (let [sc         (max 1.0 (double (or dpi-scale 1.0)))
         isc        (max 1 (int (+ 0.5 sc)))
         clear-argb (theme/rgb->argb (get-in th [:surfaces :base]))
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
             bw         (if (or (pos? (:bw nd)) focused?) (sc-px (max 1 (:border-w c)) sc) 0)
             rad        (sc-px (:radius c) sc)
             fg-u32     (theme/rgb->argb (:fg c))
             scale      (* isc (layout/text-scale layout/gui-retro-metrics ir))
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
                 lcol (theme/rgb->argb (or (:border c) (get-in th [:lines :subtle])))
                 hh   (sc-px 1 sc)]
             (pack-quad! quads-t [rx ry rw hh] clip lcol 0 0 0)
             (swap! cpu-quads conj {:rect [rx ry rw hh] :clip clip :fill lcol :border 0 :bw 0 :radius 0}))

           (= kind :progress)
           (let [s   (retro-progress-str attrs)
                 ps  (theme/resolve-paint th (or (:tone attrs) :success) :soft)
                 bg  (theme/rgb->argb (:bg ps))
                 fg  (theme/rgb->argb (:fg ps))
                 bd  (theme/rgb->argb (:border ps))
                 [rx ry rw rh] rect
                 pbw (sc-px 1 sc)
                 pr  (sc-px 4 sc)]
             (pack-quad! quads-t [rx ry rw rh] clip bg bd pbw pr)
             (swap! cpu-quads conj {:rect [rx ry rw rh] :clip clip :fill bg :border bd :bw pbw :radius pr})
             (swap! texts conj {:x (+ rx (sc-px 4 sc)) :y (+ ry (quot (max 0 (- rh (* 8 isc))) 2)) :text s
                                :argb fg :scale isc :clip clip}))

           (= kind :checkbox)
           (let [chk? (boolean (:checked? attrs))
                 ps   (theme/resolve-paint th (if chk? :success :neutral) (if chk? :soft :plain))
                 bg   (if (:bg ps) (theme/rgb->argb (:bg ps)) 0)
                 fg   (theme/rgb->argb (:fg ps))
                 bd   (theme/rgb->argb (or (:border ps) (get-in th [:lines :subtle])))
                 [rx ry rw rh] rect
                 txt  (str (if chk? "[x] " "[ ] ") (:text nd))
                 pbw  (sc-px 1 sc)
                 pr   (sc-px 4 sc)]
             (pack-quad! quads-t [rx ry rw rh] clip bg bd pbw pr)
             (swap! cpu-quads conj {:rect [rx ry rw rh] :clip clip :fill bg :border bd :bw pbw :radius pr})
             (swap! texts conj {:x (+ rx (sc-px 6 sc)) :y (+ ry (quot (max 0 (- rh (* 8 isc))) 2)) :text txt
                                :argb fg :scale isc :clip clip}))

           (= kind :disclosure)
           (let [[rx ry rw rh] rect
                 bd  (theme/rgb->argb (get-in th [:lines :subtle]))
                 ch  (if (:open? attrs) "v" ">")
                 pbw (sc-px 1 sc)
                 pr  (sc-px 4 sc)]
             (pack-quad! quads-t [rx ry rw rh] clip 0 bd pbw pr)
             (swap! cpu-quads conj {:rect [rx ry rw rh] :clip clip :fill 0 :border bd :bw pbw :radius pr})
             (swap! texts conj {:x (+ rx (quot (max 0 (- rw (* 8 isc))) 2))
                                :y (+ ry (quot (max 0 (- rh (* 8 isc))) 2))
                                :text ch :argb fg-u32 :scale isc :clip clip}))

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
                 y-off    (quot (max 0 (- lh (* 8 isc))) 2)]
             (when (not (empty? vis))
               (swap! texts conj {:x ix :y (+ iy y-off) :text vis :argb t-argb :scale isc :clip iclip}))
             (when focused?
               (let [cx-px (+ ix (* (- cur hscroll) cw))
                     cw-c  (sc-px 2 sc)
                     caret (theme/rgb->argb (get-in th [:lines :focus]))]
                 (pack-quad! quads-t [cx-px iy cw-c lh] iclip caret 0 0 0)
                 (swap! cpu-quads conj {:rect [cx-px iy cw-c lh] :clip iclip :fill caret :border 0 :bw 0 :radius 0}))))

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
                 y-off     (quot (max 0 (- lh (* 8 isc))) 2)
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
                                          :argb (if act? act-fg ln-fg) :scale isc :clip iclip})
                       (when (not (empty? vis))
                         (swap! texts conj {:x text-x :y (+ py y-off) :text vis
                                            :argb fg-u32 :scale isc :clip iclip}))
                       (when act?
                         (let [cx-px (+ text-x (* (- cur-col hscr) cw))
                               cw-c  (sc-px 2 sc)
                               caret (theme/rgb->argb (get-in th [:lines :focus]))]
                           (pack-quad! quads-t [cx-px py cw-c lh] iclip caret 0 0 0)
                           (swap! cpu-quads conj {:rect [cx-px py cw-c lh] :clip iclip :fill caret :border 0 :bw 0 :radius 0})))))
                   (recur (inc row))))))

           :else nil)))
     {:clear-argb clear-argb
      :quad-words @quads-t
      :cpu-quads  @cpu-quads
      :texts      @texts})))

;; ── Modern (shadcn) Antialiased TrueType + Vector SDF Painter ───────────────

(defn- draw-text-modern! [fb-id x y text argb metrics ir [cx cy cw ch]]
  (when (not (empty? (str (or text ""))))
    (let [[fk px _] (layout/font-spec-for metrics ir)]
      (ec.gfx/draw-text-aa fb-id x y (str text) argb fk px cx cy cw ch))))

(defn classify-org-lines
  "Classify every line of an Org-mode document for `org-modern` mixed-pitch
   rendering: variable-pitch sans for prose/headings/lists/quotes, monospace
   for `#+begin_src` code blocks, `#+...` directives, tables, and drawers."
  [lines]
  (let [n (count lines)]
    (loop [i 0 in-src? false in-q? false out []]
      (if (>= i n)
        out
        (let [ln  (str (or (nth lines i) ""))
              tr  (str/trim ln)
              trl (str/lower-case tr)]
          (cond
            in-src?
            (if (str/starts-with? trl "#+end_src")
              (recur (inc i) false false (conj out {:role :src-delim :level 0}))
              (recur (inc i) true  false (conj out {:role :src :level 0})))

            in-q?
            (if (str/starts-with? trl "#+end_quote")
              (recur (inc i) false false (conj out {:role :quote-delim :level 0}))
              (recur (inc i) false true  (conj out {:role :quote :level 0})))

            (str/starts-with? trl "#+begin_src")
            (recur (inc i) true false (conj out {:role :src-delim :level 0}))

            (str/starts-with? trl "#+begin_quote")
            (recur (inc i) false true (conj out {:role :quote-delim :level 0}))

            (str/starts-with? tr "#+")
            (recur (inc i) false false (conj out {:role :meta :level 0}))

            (str/starts-with? tr "|")
            (recur (inc i) false false (conj out {:role :table :level 0}))

            (and (str/starts-with? tr ":") (str/ends-with? tr ":") (> (count tr) 2))
            (recur (inc i) false false (conj out {:role :drawer :level 0}))

            (str/starts-with? tr "* ")
            (recur (inc i) false false (conj out {:role :heading :level 1}))

            (str/starts-with? tr "** ")
            (recur (inc i) false false (conj out {:role :heading :level 2}))

            (str/starts-with? tr "*** ")
            (recur (inc i) false false (conj out {:role :heading :level 3}))

            (or (str/starts-with? tr "- [ ] ") (str/starts-with? tr "- [X] ") (str/starts-with? tr "- [x] "))
            (recur (inc i) false false (conj out {:role :check :level 0}))

            (or (str/starts-with? tr "- ") (str/starts-with? tr "+ "))
            (recur (inc i) false false (conj out {:role :bullet :level 0}))

            :else
            (recur (inc i) false false (conj out {:role :body :level 0}))))))))

(defn- org-line-style
  "Return `[font-kind px ink-key code-bg? quote-bar?]` for an Org line classification."
  [cls sc]
  (let [role (:role cls)
        lvl  (:level cls)]
    (case role
      :heading     ["sans-bold" (sc-px (case lvl 1 16 2 15 14) sc) :text   false false]
      :src         ["mono"      (sc-px 13 sc)                      :text   true  false]
      :src-delim   ["mono"      (sc-px 12 sc)                      :text-3 true  false]
      :quote-delim ["mono"      (sc-px 12 sc)                      :text-3 false false]
      :quote       ["sans"      (sc-px 14 sc)                      :text-2 false true]
      :meta        ["mono"      (sc-px 12 sc)                      :text-3 false false]
      :table       ["mono"      (sc-px 13 sc)                      :text-2 false false]
      :drawer      ["mono"      (sc-px 12 sc)                      :text-3 false false]
      :check       ["sans"      (sc-px 14 sc)                      :text   false false]
      :bullet      ["sans"      (sc-px 14 sc)                      :text   false false]
      ["sans" (sc-px 14 sc) :text false false])))

(defn- textarea-eff-scroll
  [sy0 cur-ln vis-rows]
  (cond
    (< cur-ln sy0) cur-ln
    (>= cur-ln (+ sy0 vis-rows)) (- cur-ln vis-rows -1)
    :else sy0))

(defn- pixel-x->col
  "Find the character column in `line` whose proportional FreeType width is
   closest to pixel offset `target-x`."
  [line target-x fk px]
  (let [n (count line)]
    (if (or (<= target-x 0) (zero? n))
      0
      (loop [col 1 prev-w 0]
        (if (> col n)
          n
          (let [w (:w (try (ec.gfx/measure-text (subs line 0 col) fk px)
                           (catch _ {:w (* col (max 6 (quot px 2)))})))]
            (if (>= w target-x)
              (if (< (- target-x prev-w) (- w target-x)) (dec col) col)
              (recur (inc col) w))))))))

(defn paint-modern-to-fb!
  "Render laid-out nodes in the default shadcn/ui-inspired `:modern` style:
   crisp 1px borders, translucent focus rings, FreeType 2 TrueType fonts,
   soft drop shadows, floating modal scrims, and vector controls scaled cleanly
   to native HiDPI `scale`."
  ([fb-id w h nodes th ui-state gpu-ctx]
   (paint-modern-to-fb! fb-id w h nodes th ui-state gpu-ctx 1.0))
  ([fb-id w h nodes th ui-state gpu-ctx scale]
   (let [sc         (max 1.0 (double (or scale 1.0)))
         metrics    (layout/gui-metrics-for :modern sc)
         clear-argb (theme/rgb->argb (get-in th [:surfaces :base]))
         focus-k    (:focus ui-state)
         hover-k    (:hover ui-state)
         cursors    (or (:cursors ui-state) {})
         light?     (= (:mode th) :light)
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
             bw         (if (or (pos? (:bw nd)) focused?) (sc-px (max 1 (:border-w c)) sc) 0)
             rad        (sc-px (:radius c) sc)
             fg-u32     (theme/rgb->argb (:fg c))
             lh         (:line-h nd)]

         ;; 1. Floating :dialog scrim + soft shadcn CommandDialog drop shadow
         (when (= tag :dialog)
           (ec.gfx/fill-rect fb-id 0 0 w h (if light? 0x44000000 0x99000000))
           (ec.gfx/drop-shadow fb-id rx (+ ry (sc-px 8 sc)) rw rh (max (sc-px 10 sc) rad)
                               (sc-px 28 sc) (if light? 48 150) 0 0 w h))

         ;; 2. Subtle shadcn card / active-tab elevation shadow on light theme
         (when (and light? (or (contains? #{:section :header} tag)
                               (and (= (:data-part attrs) "tab-trigger")
                                    (= (:surface ir) :selected))))
           (ec.gfx/drop-shadow fb-id rx (+ ry (sc-px 1 sc)) rw rh (max (sc-px 6 sc) rad)
                               (sc-px 6 sc) 16 cx cy cw ch))

         ;; 2b. Subtle shadcn translucent outer focus ring (ring-2 ring-ring/25)
         (when (and focused? (contains? #{:input :textarea :button} tag))
           (let [rg-w   (sc-px 2 sc)
                 rg-col (theme/rgb->argb (get-in th [:lines :focus]) (if light? 44 58))]
             (ec.gfx/rounded-rect fb-id (- rx rg-w) (- ry rg-w)
                                  (+ rw (* 2 rg-w)) (+ rh (* 2 rg-w))
                                  (+ rad rg-w) 0 rg-col rg-w 0 0 w h)))

         ;; 3. Antialiased SDF rounded surface quad
         (when (and (not (contains? #{:progress :checkbox :disclosure :icon} kind))
                    (or (pos? fill-u32) (and (pos? bw) (pos? border-u32))))
           (ec.gfx/rounded-rect fb-id rx ry rw rh rad fill-u32 border-u32 bw cx cy cw ch))

         ;; 3b. Sleek org-modern left bar for blockquotes
         (when (= (:data-part attrs) "blockquote")
           (let [bar-col (theme/rgb->argb (get-in th [:lines :strong]))
                 bar-w   (sc-px 2 sc)
                 pad-y   (sc-px 4 sc)]
             (ec.gfx/rounded-rect fb-id (+ rx (sc-px 1 sc)) (+ ry pad-y)
                                  bar-w (max 2 (- rh (* 2 pad-y))) 1
                                  bar-col 0 0 cx cy cw ch)))

         ;; 4. Content & Semantic Modern (shadcn) Primitives
         (cond
           (= kind :hr)
           (let [lcol (theme/rgb->argb (or (:border c) (get-in th [:lines :subtle])))]
             (ec.gfx/fill-rect fb-id rx ry rw (sc-px 1 sc) lcol))

           ;; ── Smooth shadcn Pill Progress Bar ─────────────────────────────
           (= kind :progress)
           (let [v      (max 0 (or (:value attrs) 0))
                 mx     (max 1 (or (:max attrs) 100))
                 ratio  (min 1.0 (/ (* 1.0 v) mx))
                 bar-w  (sc-px (or (:bar-w attrs) 84) sc)
                 bar-h  (sc-px 6 sc)
                 bar-r  (max 3 (quot bar-h 2))
                 bar-y  (+ ry (quot (max 0 (- rh bar-h)) 2))
                 fill-w (max (if (pos? v) (sc-px 6 sc) 0) (int (+ 0.5 (* ratio bar-w))))
                 track  (theme/rgb->argb (get-in th [:surfaces :hover]))
                 ps     (theme/resolve-paint th (or (:tone attrs) :accent) :solid)
                 fcol   (theme/rgb->argb (:bg ps))
                 cap    (str (or (:caption attrs) ""))]
             (ec.gfx/rounded-rect fb-id rx bar-y bar-w bar-h bar-r track 0 0 cx cy cw ch)
             (when (pos? fill-w)
               (ec.gfx/rounded-rect fb-id rx bar-y fill-w bar-h bar-r fcol 0 0 cx cy cw ch))
             (when (not (empty? cap))
               (let [cap-fg (theme/rgb->argb (get-in th [:inks :text-3]))
                     [fk px _] (layout/font-spec-for metrics {:type :mono-label})
                     tm     (try (ec.gfx/measure-text "0/0" fk px) (catch _ {:h px}))
                     ty     (+ ry (quot (max 0 (- rh (or (:h tm) px))) 2))]
                 (ec.gfx/draw-text-aa fb-id (+ rx bar-w (sc-px 8 sc)) ty cap cap-fg fk px cx cy cw ch)
                 (swap! texts-log conj {:text cap}))))

           ;; ── Crisp shadcn Rounded Checkbox + SDF Checkmark ───────────────
           (= kind :checkbox)
           (let [chk?  (boolean (:checked? attrs))
                 box   (sc-px 16 sc)
                 bx    ix
                 by    (+ iy (quot (max 0 (- ih box)) 2))
                 ps    (theme/resolve-paint th (or (:tone attrs) :accent) :solid)
                 bg    (if chk? (theme/rgb->argb (:bg ps)) (theme/rgb->argb (get-in th [:surfaces :field])))
                 bd    (if chk? (theme/rgb->argb (:border ps)) (theme/rgb->argb (get-in th [:lines :strong])))
                 ck-fg (theme/rgb->argb (:fg ps))
                 lbl   (str (or (:text nd) ""))
                 l-fg  (theme/rgb->argb (get-in th [:inks (if chk? :text-3 :text)]))
                 [fk px _] (layout/font-spec-for metrics {:type :body})
                 tm    (try (ec.gfx/measure-text "Ag" fk px) (catch _ {:h px}))
                 ty    (+ iy (quot (max 0 (- ih (or (:h tm) px))) 2))
                 ip    (sc-px 2 sc)]
             (when hovered?
               (ec.gfx/rounded-rect fb-id rx ry rw rh (sc-px 6 sc)
                                    (theme/rgb->argb (get-in th [:surfaces :hover])) 0 0 cx cy cw ch))
             (ec.gfx/rounded-rect fb-id bx by box box (sc-px 4 sc) bg bd (sc-px 1 sc) cx cy cw ch)
             (when chk?
               (ec.gfx/draw-icon fb-id "check" (+ bx ip) (+ by ip) (- box (* 2 ip)) ck-fg cx cy cw ch))
             (when (not (empty? lbl))
               (ec.gfx/draw-text-aa fb-id (+ bx box (sc-px 9 sc)) ty lbl l-fg fk px cx cy cw ch)
               (swap! texts-log conj {:text lbl})))

           ;; ── Real Antialiased Vector Disclosure Chevron ──────────────────
           (= kind :disclosure)
           (let [open? (boolean (:open? attrs))
                 isz   (sc-px 14 sc)
                 ix0   (+ rx (quot (max 0 (- rw isz)) 2))
                 iy0   (+ ry (quot (max 0 (- rh isz)) 2))
                 ic    (theme/rgb->argb (get-in th [:inks (if hovered? :text :text-3)]))]
             (when hovered?
               (ec.gfx/rounded-rect fb-id rx ry rw rh (sc-px 5 sc)
                                    (theme/rgb->argb (get-in th [:surfaces :hover])) 0 0 cx cy cw ch))
             (ec.gfx/draw-icon fb-id (if open? "chevron-down" "chevron-right") ix0 iy0 isz ic cx cy cw ch))

           ;; ── Standalone SDF Vector Icon ──────────────────────────────────
           (= kind :icon)
           (let [nm  (name (or (:name attrs) :dot))
                 sz  (sc-px (or (:size attrs) 14) sc)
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
                 tm       (try (ec.gfx/measure-text "Ag" fk px) (catch _ {:h px}))
                 cur      (layout/clamp-cursor val-s (or (get cursors k) (count val-s)))
                 mcw      (max 7 (:w (try (ec.gfx/measure-text "M" fk px) (catch _ {:w (sc-px 8 sc)}))))
                 vis-cols (max 1 (quot iw mcw))
                 hscroll  (max 0 (- cur (max 0 (- vis-cols 2))))
                 vis      (if (< hscroll (count shown)) (subs shown hscroll) "")
                 y-off    (quot (max 0 (- ih (or (:h tm) px))) 2)]
             (when (not (empty? vis))
               (ec.gfx/draw-text-aa fb-id ix (+ iy y-off) vis t-argb fk px icx icy icw ich)
               (swap! texts-log conj {:text vis}))
             (when focused?
               (let [pre   (if (> cur hscroll) (subs val-s hscroll cur) "")
                     pre-w (:w (try (ec.gfx/measure-text pre fk px) (catch _ {:w (* (count pre) mcw)})))
                     cx-px (+ ix pre-w)
                     cw-c  (max 2 (sc-px 2 sc))
                     caret (theme/rgb->argb (get-in th [:lines :focus]))]
                 (ec.gfx/rounded-rect fb-id cx-px (+ iy (sc-px 1 sc)) cw-c
                                      (max (sc-px 14 sc) (- ih (sc-px 2 sc))) 1 caret 0 0 icx icy icw ich))))

           ;; ── Org-Modern Mixed-Pitch (or Mono) Multiline Editor ───────────
           (= kind :textarea)
           (let [val-s    (str (or (:value nd) ""))
                 lines    (or (:lines nd) [""])
                 org?     (= (:syntax attrs) :org)
                 classes  (when org? (classify-org-lines lines))
                 cur      (layout/clamp-cursor val-s (or (get cursors k) (count val-s)))
                 lc       (layout/cursor->line-col val-s cur)
                 cur-ln   (:line lc)
                 cur-col  (:col lc)
                 vis-rows (max 1 (quot ih (max 1 lh)))
                 sy       (textarea-eff-scroll (or (:scroll-y nd) 0) cur-ln vis-rows)
                 [gfk gpx _] (layout/font-spec-for metrics {:type :mono})
                 gpx-sm   (sc-px 12 sc)
                 mcw      (max 6 (:w (try (ec.gfx/measure-text "0" gfk gpx-sm) (catch _ {:w (sc-px 7 sc)}))))
                 gutter-px (+ (* 3 mcw) (sc-px 14 sc))
                 text-x    (+ ix gutter-px)
                 text-w    (max mcw (- iw gutter-px))
                 ;; Text clip keeps horizontal pixel scrolling cleanly inside text column
                 tclip     (layout/intersect-rect iclip [text-x iy text-w ih])
                 [tcx tcy tcw tch] tclip
                 g-tm      (try (ec.gfx/measure-text "0" gfk gpx-sm) (catch _ {:h gpx-sm}))
                 gy-off    (quot (max 0 (- lh (or (:h g-tm) gpx-sm))) 2)
                 ln-fg     (theme/rgb->argb (get-in th [:inks :text-3]))
                 act-fg    (theme/rgb->argb (get-in th [:inks :text]))
                 hl-bg     (theme/rgb->argb (get-in th [:surfaces :inset]))
                 code-bg   (theme/rgb->argb (get-in th [:surfaces :sunken]))
                 sep-col   (theme/rgb->argb (get-in th [:lines :subtle]))
                 qbar-col  (theme/rgb->argb (get-in th [:lines :strong]))]
             ;; Subtle vertical gutter hairline
             (ec.gfx/fill-rect fb-id (+ ix gutter-px (- (sc-px 7 sc))) iy (sc-px 1 sc) ih sep-col)
             (loop [row 0]
               (when (< row vis-rows)
                 (let [li (+ sy row)
                       py (+ iy (* row lh))]
                   (when (< li (count lines))
                     (let [ln-s   (nth lines li)
                           lnum   (str (inc li))
                           pad-l  (str (apply str (repeat (max 0 (- 3 (count lnum))) " ")) lnum)
                           act?   (and focused? (= li cur-ln))
                           [lfk lpx ink-k code-bg? qbar?]
                           (if org?
                             (org-line-style (nth classes li) sc)
                             [gfk gpx :text false false])
                           l-tm   (try (ec.gfx/measure-text "Ag" lfk lpx) (catch _ {:h lpx}))
                           ly-off (quot (max 0 (- lh (or (:h l-tm) lpx))) 2)
                           l-fg   (theme/rgb->argb (or (get-in th [:inks ink-k]) (get-in th [:inks :text])))
                           pre    (if act? (subs ln-s 0 (min cur-col (count ln-s))) "")
                           pre-w  (if act?
                                    (:w (try (ec.gfx/measure-text pre lfk lpx)
                                             (catch _ {:w (* (count pre) mcw)})))
                                    0)
                           hpx    (if (and act? (> pre-w (- text-w (sc-px 16 sc))))
                                    (- pre-w (- text-w (sc-px 24 sc)))
                                    0)
                           draw-x (- text-x hpx)]
                       ;; Subtle sunken tint behind code block lines (org-modern)
                       (when (and code-bg? (not act?))
                         (ec.gfx/fill-rect fb-id (- text-x (sc-px 4 sc)) py (+ text-w (sc-px 4 sc)) lh code-bg))
                       ;; Active line highlight
                       (when act?
                         (ec.gfx/rounded-rect fb-id ix py iw lh (sc-px 4 sc) hl-bg 0 0 icx icy icw ich))
                       ;; Subtle left quote accent bar on blockquote lines
                       (when qbar?
                         (ec.gfx/fill-rect fb-id (- text-x (sc-px 2 sc)) (+ py (sc-px 2 sc))
                                           (sc-px 2 sc) (max 2 (- lh (sc-px 4 sc))) qbar-col))
                       ;; Fixed-pitch line number in gutter
                       (ec.gfx/draw-text-aa fb-id ix (+ py gy-off) pad-l
                                            (if act? act-fg ln-fg) gfk gpx-sm icx icy icw ich)
                       ;; Mixed-pitch line text (variable sans for prose/headings, mono for code/meta)
                       (when (not (empty? ln-s))
                         (ec.gfx/draw-text-aa fb-id (+ draw-x (if qbar? (sc-px 6 sc) 0))
                                              (+ py ly-off) ln-s l-fg lfk lpx tcx tcy tcw tch)
                         (swap! texts-log conj {:text ln-s}))
                       ;; Pixel-exact caret
                       (when act?
                         (let [cx-px (+ draw-x (if qbar? (sc-px 6 sc) 0) pre-w)
                               cw-c  (max 2 (sc-px 2 sc))
                               caret (theme/rgb->argb (get-in th [:lines :focus]))]
                           (ec.gfx/rounded-rect fb-id cx-px (+ py (sc-px 2 sc)) cw-c
                                                (max (sc-px 14 sc) (- lh (sc-px 4 sc))) 1 caret 0 0 tcx tcy tcw tch))))))
                 (recur (inc row)))))

           :else nil)))
     {:gpu (assoc gpu-res :style :modern :scale sc :quads (count nodes))
      :texts @texts-log})))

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
  "Render `session` into `fb-id` (sized `phys-w × phys-h`) at HiDPI `scale`."
  ([session fb-id w h gpu-ctx] (render-frame! session fb-id w h gpu-ctx 1.0))
  ([session fb-id w h gpu-ctx scale]
   (let [sc      (max 1.0 (double (or scale 1.0)))
         st-kw   (active-style session)
         metrics (layout/gui-metrics-for st-kw sc)
         hiccup  (live/render-hiccup session)
         ui      @(:ui session)
         th      (theme/get-theme @(:theme session))
         nodes   (layout/layout-tree hiccup w h metrics (:scrolls ui))]
     (if (= st-kw :retro)
       (let [scene (build-scene nodes th ui sc)
             gres  (paint-scene-to-fb! fb-id w h gpu-ctx scene)]
         {:nodes nodes :scene scene :gpu gres :style :retro :scale sc})
       (let [mres  (paint-modern-to-fb! fb-id w h nodes th ui gpu-ctx sc)]
         {:nodes nodes
          :scene {:texts (:texts mres) :cpu-quads nodes}
          :gpu   (:gpu mres)
          :style :modern
          :scale sc})))))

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
                (let [[ix iy _ ih] (:inner nd)
                      cw    (max 1 (:char-w nd))
                      lh    (max 1 (:line-h nd))
                      val-s (str (or (:value nd) ""))
                      lines (or (:lines nd) (layout/split-lines val-s))
                      cur0  (layout/clamp-cursor val-s (or (get-in @ui-atom [:cursors k]) (count val-s)))
                      cur-ln (:line (layout/cursor->line-col val-s cur0))
                      vis-rows (max 1 (quot ih lh))
                      sy    (textarea-eff-scroll (or (:scroll-y nd) 0) cur-ln vis-rows)
                      ln    (min (max 0 (dec (count lines))) (+ sy (quot (max 0 (- my iy)) lh)))
                      sc    (if-let [sa (:scale-atom @(:surface session))] @sa 1.0)
                      st-kw (active-style session)
                      pos   (if (= st-kw :retro)
                              (let [gutter-px (* 4 cw)
                                    col (quot (max 0 (- mx ix gutter-px)) cw)]
                                (layout/line-col->cursor val-s ln col))
                              (let [metrics   (layout/gui-metrics-for :modern sc)
                                    [gfk gpx _] (layout/font-spec-for metrics {:type :mono})
                                    gpx-sm    (sc-px 12 sc)
                                    mcw       (max 6 (:w (try (ec.gfx/measure-text "0" gfk gpx-sm)
                                                              (catch _ {:w (sc-px 7 sc)}))))
                                    gutter-px (+ (* 3 mcw) (sc-px 14 sc))
                                    text-x    (+ ix gutter-px)
                                    org?      (= (:syntax attrs) :org)
                                    [lfk lpx _ _ qbar?]
                                    (if org?
                                      (org-line-style (nth (classify-org-lines lines) ln) sc)
                                      [gfk gpx :text false false])
                                    rel-x     (max 0 (- mx (+ text-x (if qbar? (sc-px 6 sc) 0))))
                                    col       (pixel-x->col (nth lines ln) rel-x lfk lpx)]
                                (layout/line-col->cursor val-s ln col)))]
                  (swap! ui-atom assoc-in [:cursors k] pos))

                (= kind :input)
                (let [[ix _ _ _] (:inner nd)
                      val-s (str (or (:value nd) ""))
                      sc    (if-let [sa (:scale-atom @(:surface session))] @sa 1.0)
                      pos   (if (= (active-style session) :retro)
                              (let [cw (max 1 (:char-w nd))]
                                (layout/clamp-cursor val-s (quot (max 0 (- mx ix)) cw)))
                              (let [metrics (layout/gui-metrics-for :modern sc)
                                    [fk px _] (layout/font-spec-for metrics (:ir nd))]
                                (pixel-x->col val-s (max 0 (- mx ix)) fk px)))]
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
  [session {:keys [width height scale screenshot]}]
  (let [lw      (or width 1080)
        lh      (or height 720)
        sc      (max 1.0 (double (or scale 1.0)))
        w       (max 1 (int (+ 0.5 (* lw sc))))
        h       (max 1 (int (+ 0.5 (* lh sc))))
        fb      (ec.gfx/create w h)
        gpu-ctx (gpu-sh/create-gpu-ctx w h)
        res     (render-frame! session fb w h gpu-ctx sc)]
    (when (and (string? screenshot) (not (str/blank? screenshot)))
      (if (str/ends-with? (str/lower-case screenshot) ".png")
        (try (ec.gfx/write-png fb screenshot)
             (catch _ (ec.gfx/write-ppm fb screenshot)))
        (ec.gfx/write-ppm fb screenshot)))
    (gpu-sh/free-gpu-ctx! gpu-ctx)
    (assoc res :fb fb :w w :h h :logical-w lw :logical-h lh :scale sc)))

;; ── Live Interactive Wayland Event Loop (Native HiDPI + Fractional Scale!) ──

(defn run!
  [session opts]
  (swap! (:ui session) assoc :target :gui)
  (let [lw0 (or (:width opts) 1080)
        lh0 (or (:height opts) 720)
        sc0 (max 1.0 (double (or (:scale opts) 1.0)))]
    (if (and (:screenshot opts) (:headless opts))
      (let [r (render-headless session {:width lw0 :height lh0 :scale sc0 :screenshot (:screenshot opts)})]
        (println (str "[ec.ui.gpu-gui] rendered headless " (:w r) "x" (:h r)
                      " (logical " lw0 "x" lh0 " @" sc0 "x)"
                      " style=" (:style r)
                      " gpu=" (:gpu? (:gpu r))
                      " -> " (:screenshot opts)))
        r)
      (let [wlc      (wl/connect! {:path (:wayland-socket opts)
                                   :title (or (:title opts) (:title session) "Enchant")
                                   :width lw0 :height lh0 :scale (:scale opts)})
            repl-srv (live/start-repl-server! {:port (:repl-port opts)
                                               :socket (:repl-socket opts)})
            lw-a     (atom lw0)
            lh-a     (atom lh0)
            sc-a     (atom sc0)
            [pw0 ph0] (wl/phys-dims lw0 lh0 sc0 false)
            w-a      (atom pw0)
            h-a      (atom ph0)
            fb-id    (ec.gfx/create pw0 ph0)
            gpu-a    (atom (gpu-sh/create-gpu-ctx pw0 ph0))
            nodes-a  (atom [])
            last-rev (atom -1)
            sync-fb! (fn [nlw nlh nsc]
                       (let [lw (max 320 (int nlw))
                             lh (max 240 (int nlh))
                             sc (max 1.0 (double nsc))
                             [pw ph] (wl/phys-dims lw lh sc (some? (:wp-viewport @wlc)))]
                         (reset! lw-a lw)
                         (reset! lh-a lh)
                         (reset! sc-a sc)
                         (when (or (not= pw @w-a) (not= ph @h-a))
                           (reset! w-a pw)
                           (reset! h-a ph)
                           (ec.gfx/resize! fb-id pw ph)
                           (gpu-sh/free-gpu-ctx! @gpu-a)
                           (reset! gpu-a (gpu-sh/create-gpu-ctx pw ph)))
                         (reset! last-rev -1)))
            repaint! (fn [force?]
                       (let [rev @(:rev session)]
                         (when (and (:configured? @wlc) (or force? (not= rev @last-rev)))
                           (let [[epw eph] (wl/phys-dims @lw-a @lh-a @sc-a (some? (:wp-viewport @wlc)))]
                             (when (or (not= epw @w-a) (not= eph @h-a))
                               (sync-fb! @lw-a @lh-a @sc-a)))
                           (let [pw  @w-a
                                 ph  @h-a
                                 lw  @lw-a
                                 lh  @lh-a
                                 sc  @sc-a
                                 res (render-frame! session fb-id pw ph @gpu-a sc)]
                             (reset! nodes-a (:nodes res))
                             (wl/present-fb! wlc fb-id pw ph lw lh sc)
                             (reset! last-rev rev)))))]
        (reset! (:surface session)
                {:kind :gui
                 :fb-id fb-id
                 :w-atom w-a
                 :h-atom h-a
                 :lw-atom lw-a
                 :lh-atom lh-a
                 :scale-atom sc-a
                 :set-scale! (fn [nsc]
                               (swap! wlc assoc :scale (double nsc) :scale-override? true)
                               (sync-fb! @lw-a @lh-a nsc)
                               (repaint! true))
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
                                 :logical-w @lw-a :logical-h @lh-a :scale @sc-a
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
                                    (do (sync-fb! (:width e) (:height e) @sc-a) false)
                                    (= (:type e) :scale)
                                    (do (sync-fb! @lw-a @lh-a (:scale e)) false)
                                    :else
                                    (let [r (= :quit (handle-gui-event! session @nodes-a e))]
                                      (when (and (not r)
                                                 (or (= (:type e) :key)
                                                     (and (= (:type e) :mouse) (= (:action e) :down))))
                                        (repaint! false))
                                      r)))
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
