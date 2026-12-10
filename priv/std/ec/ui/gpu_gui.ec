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
            [ec.ui.editor         :as ed]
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

(def classify-org-lines ed/classify-org-lines)

(defn- draw-text-modern! [fb-id x y text argb metrics ir [cx cy cw ch]]
  (when (not (empty? (str (or text ""))))
    (let [[fk px _] (layout/font-spec-for metrics ir)]
      (ec.gfx/draw-text-aa fb-id x y (str text) argb fk px cx cy cw ch))))

(defn- textarea-gutter-px [sc]
  (let [gpx-sm (sc-px 12 sc)
        mcw    (max 6 (:w (try (ec.gfx/measure-text "0" "mono" gpx-sm)
                               (catch _ {:w (sc-px 7 sc)}))))]
    (+ (* 3 mcw) (sc-px 14 sc))))

;; ── Floating shadcn Context Menu (Right-Click Popover) ──────────────────────

(defn build-context-menu-items [target-kind]
  (let [ml? (= target-kind :textarea)
        ed? (or ml? (= target-kind :input))]
    (if ed?
      (vec (remove nil?
                   [{:id :cut      :label "Cut"              :kbd "Ctrl-X" :action :ctx/cut}
                    {:id :copy     :label "Copy"             :kbd "Ctrl-C" :action :ctx/copy}
                    {:id :paste    :label "Paste"            :kbd "Ctrl-V" :action :ctx/paste}
                    {:sep? true}
                    {:id :sel-all  :label "Select All"       :kbd "Ctrl-A" :action :ctx/select-all}
                    (when ml? {:id :sel-line :label "Select Line"    :kbd "Ctrl-L" :action :ctx/select-line})
                    (when ml? {:id :dup      :label "Duplicate Line" :kbd "Ctrl-D" :action :ctx/duplicate})
                    (when ml? {:id :comment  :label "Toggle Comment" :kbd "Ctrl-/" :action :ctx/comment})
                    {:sep? true}
                    {:id :undo     :label "Undo"             :kbd "Ctrl-Z" :action :ctx/undo}
                    {:id :redo     :label "Redo"             :kbd "Ctrl-Y" :action :ctx/redo}
                    {:sep? true}
                    {:id :cmd      :label "Command Palette…" :kbd "Ctrl-K" :action :ctx/palette}]))
      [{:id :cmd   :label "Command Palette…" :kbd "Ctrl-K" :action :ctx/palette}
       {:id :save  :label "Save Document"    :kbd "Ctrl-S" :action :ctx/save}
       {:sep? true}
       {:id :theme :label "Cycle Theme"      :kbd "Ctrl-T" :action :ctx/theme}
       {:id :mode  :label "Cycle Layout"     :kbd "Ctrl-P" :action :ctx/mode}
       {:sep? true}
       {:id :undo  :label "Undo"             :kbd "Ctrl-Z" :action :ctx/undo}
       {:id :redo  :label "Redo"             :kbd "Ctrl-Y" :action :ctx/redo}])))

(defn context-menu-layout
  "Compute pixel geometry for a floating shadcn `ContextMenu` clamped inside `[w h]`."
  [menu w h sc]
  (let [items  (or (:items menu) [])
        pad    (sc-px 5 sc)
        mw     (sc-px 220 sc)
        item-h (sc-px 28 sc)
        sep-h  (sc-px 9 sc)
        inner-h (reduce (fn [acc it] (+ acc (if (:sep? it) sep-h item-h))) 0 items)
        mh     (+ (* 2 pad) inner-h)
        margin (sc-px 8 sc)
        x0     (int (or (:x menu) 0))
        y0     (int (or (:y menu) 0))
        mx     (max margin (min (- w mw margin) (if (> (+ x0 mw margin) w) (- x0 mw) x0)))
        my     (max margin (min (- h mh margin) (if (> (+ y0 mh margin) h) (- y0 mh) y0)))
        rows   (loop [i 0 cy (+ my pad) out []]
                 (if (>= i (count items))
                   out
                   (let [it (nth items i)
                         rh (if (:sep? it) sep-h item-h)]
                     (recur (inc i)
                            (+ cy rh)
                            (conj out {:idx i :item it :rect [(+ mx pad) cy (- mw (* 2 pad)) rh]})))))]
    {:rect [mx my mw mh] :rows rows}))

(defonce LAYOUT-CACHE (atom nil))
(defonce FRAME-CACHE (atom nil))
(defonce CACHE-EPOCH (atom 0))

(defn invalidate-caches!
  "Clear cached Hiccup/layout and incremental overlay frame state (called on live reload)."
  []
  (swap! CACHE-EPOCH inc)
  (reset! LAYOUT-CACHE nil)
  (reset! FRAME-CACHE nil))

(defn- paint-context-menu-rows!
  "Fast incremental painter for ContextMenu interior rows (<1ms).
   Clears strictly inside the menu padding (clear of rounded corners/border/shadow)
   and repaints separators, hovered item highlight, labels, and shortcut hints."
  [fb-id w h menu th sc]
  (let [{:keys [rect rows]} (context-menu-layout menu w h sc)
        [mx my mw mh] rect
        pad     (sc-px 5 sc)
        bg      (theme/rgb->argb (get-in th [:surfaces :overlay]))
        hov-bg  (theme/rgb->argb (get-in th [:surfaces :hover]))
        hov-bd  (theme/rgb->argb (get-in th [:lines :normal]))
        sep-col (theme/rgb->argb (get-in th [:lines :subtle]))
        fg      (theme/rgb->argb (get-in th [:inks :text]))
        kbd-fg  (theme/rgb->argb (get-in th [:inks :text-3]))
        kbd-hov (theme/rgb->argb (get-in th [:inks :text-2]))
        lpx     (sc-px 13 sc)
        kpx     (sc-px 11 sc)
        l-fm    (ed/font-metrics "sans" lpx)
        k-fm    (ed/font-metrics "mono" kpx)
        hidx    (:hover-idx menu)]
    ;; Clear strictly inside the padded row region (zero corner/shadow bleed!)
    (ec.gfx/fill-rect fb-id (+ mx pad) (+ my pad)
                      (max 1 (- mw (* 2 pad))) (max 1 (- mh (* 2 pad))) bg)
    (doseq [r rows]
      (let [it (:item r)
            [rx ry rw rh] (:rect r)]
        (if (:sep? it)
          (ec.gfx/fill-rect fb-id (+ rx (sc-px 2 sc)) (+ ry (quot rh 2))
                            (max 1 (- rw (sc-px 4 sc))) (sc-px 1 sc) sep-col)
          (let [hov? (and (some? hidx) (= (:idx r) hidx))]
            (when hov?
              (ec.gfx/rounded-rect fb-id rx ry rw rh (sc-px 5 sc) hov-bg hov-bd (sc-px 1 sc) mx my mw mh))
            (let [ty (+ ry (quot (max 0 (- rh (or (:h l-fm) lpx))) 2))]
              (ec.gfx/draw-text-aa fb-id (+ rx (sc-px 9 sc)) ty (:label it) fg "sans" lpx mx my mw mh))
            (when-let [ks (:kbd it)]
              (let [kw (:w (try (ec.gfx/measure-text ks "mono" kpx) (catch _ {:w (* (count ks) (sc-px 6 sc))})))
                    ky (+ ry (quot (max 0 (- rh (or (:h k-fm) kpx))) 2))]
                (ec.gfx/draw-text-aa fb-id (- (+ rx rw) kw (sc-px 9 sc)) ky ks
                                     (if hov? kbd-hov kbd-fg) "mono" kpx mx my mw mh)))))))))

(defn- paint-context-menu! [fb-id w h menu th sc]
  (let [{:keys [rect]} (context-menu-layout menu w h sc)
        [mx my mw mh] rect
        light?  (= (:mode th) :light)
        rad     (sc-px 8 sc)
        bg      (theme/rgb->argb (get-in th [:surfaces :overlay]))
        bd      (theme/rgb->argb (get-in th [:lines :normal]))]
    ;; Soft shadcn popover drop shadow + crisp 1px bordered panel
    (ec.gfx/drop-shadow fb-id mx (+ my (sc-px 6 sc)) mw mh rad
                        (sc-px 18 sc) (if light? 38 135) 0 0 w h)
    (ec.gfx/rounded-rect fb-id mx my mw mh rad bg bd (sc-px 1 sc) 0 0 w h)
    (paint-context-menu-rows! fb-id w h menu th sc)))

(defn- run-context-menu-action! [session nodes act]
  (case act
    :ctx/cut         (tui/handle-input-event! session nodes {:type :key :key :char :ch "x" :ctrl? true})
    :ctx/copy        (tui/handle-input-event! session nodes {:type :key :key :char :ch "c" :ctrl? true})
    :ctx/paste       (tui/handle-input-event! session nodes {:type :key :key :char :ch "v" :ctrl? true})
    :ctx/select-all  (tui/handle-input-event! session nodes {:type :key :key :char :ch "a" :ctrl? true})
    :ctx/select-line (tui/handle-input-event! session nodes {:type :key :key :char :ch "l" :ctrl? true})
    :ctx/duplicate   (tui/handle-input-event! session nodes {:type :key :key :char :ch "d" :ctrl? true})
    :ctx/comment     (tui/handle-input-event! session nodes {:type :key :key :char :ch "/" :ctrl? true})
    :ctx/undo        (tui/handle-input-event! session nodes {:type :key :key :char :ch "z" :ctrl? true})
    :ctx/redo        (tui/handle-input-event! session nodes {:type :key :key :char :ch "y" :ctrl? true})
    :ctx/palette     (do (live/dispatch! session [:palette/toggle])
                         (swap! (:ui session) assoc :focus :palette-input))
    :ctx/save        (live/dispatch! session [:file/save])
    :ctx/theme       (live/dispatch! session [:theme/cycle])
    :ctx/mode        (live/dispatch! session [:mode/cycle])
    nil))

(defn paint-modern-to-fb!
  "Render laid-out nodes in the default shadcn/ui-inspired `:modern` style:
   crisp 1px borders, translucent focus rings, FreeType 2 TrueType fonts,
   soft drop shadows, floating modal scrims, GPUI `ShapedLine`/`DocLayout`
   soft-wrapped mixed-pitch Org editing + selection highlights, scaled cleanly
   to native HiDPI `scale`."
  ([fb-id w h nodes th ui-state gpu-ctx]
   (paint-modern-to-fb! fb-id w h nodes th ui-state gpu-ctx 1.0 nil))
  ([fb-id w h nodes th ui-state gpu-ctx scale]
   (paint-modern-to-fb! fb-id w h nodes th ui-state gpu-ctx scale nil))
  ([fb-id w h nodes th ui-state gpu-ctx scale editor-cache-a]
   (let [sc         (max 1.0 (double (or scale 1.0)))
         metrics    (layout/gui-metrics-for :modern sc)
         clear-argb (theme/rgb->argb (get-in th [:surfaces :base]))
         focus-k    (:focus ui-state)
         hover-k    (:hover ui-state)
         cursors    (or (:cursors ui-state) {})
         selections (or (:selections ui-state) {})
         follow-m   (or (:follow-caret? ui-state) {})
         caret-on?  (if (:live-blink? ui-state) (not= false (:caret-on? ui-state true)) true)
         light?     (= (:mode th) :light)
         sel-argb   (theme/rgb->argb (get-in th [:lines :focus]) (if light? 42 58))
         brk-fill   (theme/rgb->argb (get-in th [:lines :focus]) (if light? 26 36))
         brk-bdr    (theme/rgb->argb (get-in th [:lines :focus]) (if light? 110 130))
         thumb-argb (theme/rgb->argb (get-in th [:inks :text-3]) (if light? 95 115))
         gpu-res    {:gpu? (boolean (and gpu-ctx (:available gpu-ctx)))}
         texts-log  (atom [])]
     ;; Direct 2ms flat clear avoids a ~35ms empty-quad Vulkan readback round-trip
     (ec.gfx/fill-rect fb-id 0 0 w h clear-argb)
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

           ;; ── GPUI `ShapedLine` Single-Line Input (with selection + hscroll) ─
           (= kind :input)
           (let [val-s    (str (or (:value nd) ""))
                 ph       (str (or (:placeholder nd) ""))
                 empty-v? (empty? val-s)
                 shown    (if (and empty-v? (not focused?)) ph val-s)
                 t-argb   (if (and empty-v? (not focused?))
                            (theme/rgb->argb (get-in th [:inks :text-3]))
                            fg-u32)
                 [fk px _] (layout/font-spec-for metrics ir)
                 sh       (ed/shape-line (if (and empty-v? (not focused?)) shown val-s) fk px)
                 sel      (ed/normalize-sel val-s (or (get selections k) (get cursors k) (count val-s)))
                 head-x   (ed/x-for-index sh (:head sel))
                 hpx      (if (and focused? (> head-x (- iw (sc-px 12 sc))))
                            (- head-x (- iw (sc-px 20 sc)))
                            0)
                 y-off    (quot (max 0 (- ih (:height sh))) 2)]
             (when editor-cache-a
               (swap! editor-cache-a assoc k {:kind :input :shaped sh :ix ix :hpx hpx :font fk :px px}))
             (when (and focused? (ed/has-selection? sel))
               (let [[sa sb] (ed/sel-range sel)
                     x0 (- (+ ix (ed/x-for-index sh sa)) hpx)
                     x1 (- (+ ix (ed/x-for-index sh sb)) hpx)]
                 (ec.gfx/rounded-rect fb-id x0 (+ iy (sc-px 1 sc)) (max 2 (- x1 x0))
                                      (max (sc-px 14 sc) (- ih (sc-px 2 sc))) (sc-px 3 sc)
                                      sel-argb 0 0 icx icy icw ich)))
             (when (not (empty? shown))
               (ec.gfx/draw-text-aa fb-id (- ix hpx) (+ iy y-off) shown t-argb fk px icx icy icw ich)
               (swap! texts-log conj {:text shown}))
             (when (and focused? caret-on?)
               (let [cx-px (- (+ ix head-x) hpx)
                     cw-c  (max 2 (sc-px 2 sc))
                     caret (theme/rgb->argb (get-in th [:lines :focus]))]
                 (ec.gfx/rounded-rect fb-id cx-px (+ iy (sc-px 1 sc)) cw-c
                                      (max (sc-px 14 sc) (- ih (sc-px 2 sc))) 1 caret 0 0 icx icy icw ich))))

           ;; ── GPUI `DocLayout` Soft-Wrapped Org-Modern Mixed-Pitch Editor ─
           (= kind :textarea)
           (let [val-s     (str (or (:value nd) ""))
                 gutter-px (textarea-gutter-px sc)
                 text-x    (+ ix gutter-px)
                 text-w    (max (sc-px 40 sc) (- iw gutter-px))
                 dlay      (ed/build-doc-layout val-s {:text-w text-w
                                                       :scale sc
                                                       :syntax (:syntax attrs)
                                                       :wrap? true})
                 sel       (ed/normalize-sel val-s (or (get selections k) (get cursors k) (count val-s)))
                 pt        (ed/point-for-offset dlay (:head sel))
                 cur-ln    (:line pt)
                 prev-ec   (when editor-cache-a (get @editor-cache-a k))
                 follow?   (not= false (get follow-m k true))
                 base-sy   (or (:scroll-px prev-ec) 0)
                 scroll-px (if follow?
                             (ed/ensure-caret-visible base-sy (:y pt) (:h pt) ih (:total-h dlay))
                             (max 0 (min (max 0 (- (:total-h dlay) ih)) base-sy)))
                 vis-rows  (max 3 (quot ih (max 1 (sc-px 21 sc))))
                 tclip     (layout/intersect-rect iclip [text-x iy text-w ih])
                 [tcx tcy tcw tch] tclip
                 gpx-sm    (sc-px 12 sc)
                 g-fm      (ed/font-metrics "mono" gpx-sm)
                 ln-fg     (theme/rgb->argb (get-in th [:inks :text-3]))
                 act-fg    (theme/rgb->argb (get-in th [:inks :text]))
                 hl-bg     (theme/rgb->argb (get-in th [:surfaces :inset]))
                 code-bg   (theme/rgb->argb (get-in th [:surfaces :sunken]))
                 sep-col   (theme/rgb->argb (get-in th [:lines :subtle]))
                 qbar-col  (theme/rgb->argb (get-in th [:lines :strong]))
                 vrows     (:vrows dlay)]
             ;; Cache GPUI `last_layout` so mouse/keyboard use the EXACT same coordinates!
             (when editor-cache-a
               (swap! editor-cache-a assoc k {:kind :textarea
                                              :layout dlay
                                              :text-x text-x
                                              :iy iy
                                              :ih ih
                                              :scroll-px scroll-px
                                              :vis-rows vis-rows}))
             ;; Subtle vertical gutter hairline
             (ec.gfx/fill-rect fb-id (+ ix gutter-px (- (sc-px 7 sc))) iy (sc-px 1 sc) ih sep-col)
             ;; 1. Paint per-row backgrounds, code-block tints, quote bars, active line highlight & gutter
             (doseq [vr vrows]
               (let [ry (+ iy (- (:y vr) scroll-px))
                     rh (:h vr)]
                 (when (and (> (+ ry rh) iy) (< ry (+ iy ih)))
                   (let [li   (:line vr)
                         act? (and focused? (= li cur-ln))]
                     (when (and (:code-bg? vr) (not act?))
                       (ec.gfx/fill-rect fb-id (- text-x (sc-px 4 sc)) ry (+ text-w (sc-px 4 sc)) rh code-bg))
                     (when act?
                       (ec.gfx/rounded-rect fb-id ix ry iw rh (sc-px 4 sc) hl-bg 0 0 icx icy icw ich))
                     (when (:qbar? vr)
                       (ec.gfx/fill-rect fb-id (- text-x (sc-px 2 sc)) (+ ry (sc-px 2 sc))
                                         (sc-px 2 sc) (max 2 (- rh (sc-px 4 sc))) qbar-col))
                     (when (:first-v? vr)
                       (let [lnum  (str (inc li))
                             pad-l (str (apply str (repeat (max 0 (- 3 (count lnum))) " ")) lnum)
                             gy    (+ ry (quot (max 0 (- rh (or (:h g-fm) gpx-sm))) 2))]
                         (ec.gfx/draw-text-aa fb-id ix gy pad-l
                                              (if act? act-fg ln-fg) "mono" gpx-sm icx icy icw ich)))))))
             ;; 2. Paint translucent shadcn selection highlights across wrapped rows
             (when (and focused? (ed/has-selection? sel))
               (doseq [sr (ed/selection-rects dlay sel)]
                 (let [sy (+ iy (- (:y sr) scroll-px))
                       sh (:h sr)]
                   (when (and (> (+ sy sh) iy) (< sy (+ iy ih)))
                     (ec.gfx/rounded-rect fb-id (+ text-x (:x sr)) (+ sy (sc-px 1 sc))
                                          (:w sr) (max 2 (- sh (sc-px 2 sc))) (sc-px 3 sc)
                                          sel-argb 0 0 tcx tcy tcw tch)))))
             ;; 2b. GPUI/Zed matching bracket highlight boxes around adjacent () [] {}
             (when focused?
               (when-let [pair (ed/matching-bracket-offsets val-s (:head sel))]
                 (doseq [boff pair]
                   (let [bpt (ed/point-for-offset dlay boff)
                         bvr (:row bpt)
                         by  (+ iy (- (:y bpt) scroll-px))
                         bh  (:h bpt)]
                     (when (and bvr (> (+ by bh) iy) (< by (+ iy ih)))
                       (let [bx0 (+ text-x (:x bpt))
                             bx1 (+ text-x (:x-pad bvr) (ed/x-for-index (:shaped bvr) (inc (:local-col bpt))))
                             bw-b (max (sc-px 6 sc) (- bx1 bx0))]
                         (ec.gfx/rounded-rect fb-id bx0 (+ by (sc-px 1 sc)) bw-b
                                              (max 2 (- bh (sc-px 2 sc))) (sc-px 3 sc)
                                              brk-fill brk-bdr (sc-px 1 sc) tcx tcy tcw tch)))))))
             ;; 3. Paint mixed-pitch antialiased text for visible visual rows
             (doseq [vr vrows]
               (let [ry (+ iy (- (:y vr) scroll-px))
                     rh (:h vr)]
                 (when (and (> (+ ry rh) iy) (< ry (+ iy ih)))
                   (let [txt (:text vr)]
                     (when (not (empty? txt))
                       (let [sh     (:shaped vr)
                             ly-off (quot (max 0 (- rh (:height sh))) 2)
                             l-fg   (theme/rgb->argb (or (get-in th [:inks (:ink vr)]) (get-in th [:inks :text])))]
                         (ec.gfx/draw-text-aa fb-id (+ text-x (:x-pad vr)) (+ ry ly-off)
                                              txt l-fg (:font vr) (:px vr) tcx tcy tcw tch)
                         (swap! texts-log conj {:text txt})))))))
             ;; 4. Paint crisp blinking pixel-exact caret at GPUI `point-for-offset`
             (when (and focused? caret-on?)
               (let [cx-px (+ text-x (:x pt))
                     cy-px (+ iy (- (:y pt) scroll-px) (sc-px 2 sc))
                     ch-px (max (sc-px 14 sc) (- (:h pt) (sc-px 4 sc)))
                     cw-c  (max 2 (sc-px 2 sc))
                     caret (theme/rgb->argb (get-in th [:lines :focus]))]
                 (when (and (> (+ cy-px ch-px) iy) (< cy-px (+ iy ih)))
                   (ec.gfx/rounded-rect fb-id cx-px cy-px cw-c ch-px 1 caret 0 0 tcx tcy tcw tch))))
             ;; 5. Slim shadcn/GPUI vertical scrollbar thumb when content overflows
             (let [tot-h (:total-h dlay)]
               (when (> tot-h ih)
                 (let [sb-w  (sc-px 4 sc)
                       sb-r  (max 2 (quot sb-w 2))
                       sb-x  (- (+ rx rw) sb-w (sc-px 3 sc))
                       th-h  (max (sc-px 22 sc) (quot (* ih ih) (max 1 tot-h)))
                       max-s (max 1 (- tot-h ih))
                       th-y  (+ iy (quot (* scroll-px (max 0 (- ih th-h))) max-s))]
                   (ec.gfx/rounded-rect fb-id sb-x th-y sb-w th-h sb-r thumb-argb 0 0 cx cy cw ch)))))

           :else nil)))
     ;; Paint floating shadcn ContextMenu topmost when open
     (when-let [menu (:context-menu ui-state)]
       (paint-context-menu! fb-id w h menu th sc))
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
  "Render `session` into `fb-id` (sized `phys-w × phys-h`) at HiDPI `scale`.
   Caches Hiccup + Flexbox layout across pure UI chrome changes (hover, focus,
   selection, caret blink, context menu) and fast-paths ContextMenu hover
   repaints directly into the padded menu interior (~1-3ms)."
  ([session fb-id w h gpu-ctx] (render-frame! session fb-id w h gpu-ctx 1.0))
  ([session fb-id w h gpu-ctx scale]
   (let [sc         (max 1.0 (double (or scale 1.0)))
         st-kw      (active-style session)
         ui         @(:ui session)
         th-id      @(:theme session)
         th         (theme/get-theme th-id)
         hist       @(:history session)
         layout-sig {:state    @(:state session)
                     :theme    th-id
                     :style    st-kw
                     :scrolls  (:scrolls ui)
                     :target   (:target ui)
                     :hist-cur (:cursor hist)
                     :hist-cnt (count (:stack hist))
                     :w        w
                     :h        h
                     :scale    sc
                     :epoch    @CACHE-EPOCH}
         lc         @LAYOUT-CACHE
         nodes      (if (and lc (= (:sig lc) layout-sig))
                      (:nodes lc)
                      (let [metrics (layout/gui-metrics-for st-kw sc)
                            hiccup  (live/render-hiccup session :gui)
                            ns-out  (layout/layout-tree hiccup w h metrics (:scrolls ui))]
                        (reset! LAYOUT-CACHE {:sig layout-sig :nodes ns-out})
                        ns-out))]
     (if (= st-kw :retro)
       (let [scene (build-scene nodes th ui sc)
             gres  (paint-scene-to-fb! fb-id w h gpu-ctx scene)]
         (reset! FRAME-CACHE nil)
         {:nodes nodes :scene scene :gpu gres :style :retro :scale sc})
       (let [cm       (:context-menu ui)
             caret?   (if (:live-blink? ui) (not= false (:caret-on? ui true)) true)
             base-sig {:fb-id      fb-id
                       :layout-sig layout-sig
                       :focus      (:focus ui)
                       :hover      (:hover ui)
                       :cursors    (:cursors ui)
                       :selections (:selections ui)
                       :caret-on?  caret?
                       :cm-geom    (when cm [(:x cm) (:y cm) (:items cm)])}
             fc       @FRAME-CACHE]
         (if (and cm fc (= (:base-sig fc) base-sig))
           ;; Incremental ContextMenu hover fast-path (~1-2ms, 0 layout, 0 background redraw!)
           (do
             (paint-context-menu-rows! fb-id w h cm th sc)
             {:nodes nodes
              :scene (:scene fc)
              :gpu   (:gpu fc)
              :style :modern
              :scale sc
              :fast-path :context-menu-rows})
           (let [ec-a  (when-let [sf (when-let [sa (:surface session)] @sa)] (:editor-cache sf))
                 mres  (paint-modern-to-fb! fb-id w h nodes th ui gpu-ctx sc ec-a)
                 scene {:texts (:texts mres) :cpu-quads nodes}]
             (reset! FRAME-CACHE {:base-sig base-sig :scene scene :gpu (:gpu mres)})
             {:nodes nodes
              :scene scene
              :gpu   (:gpu mres)
              :style :modern
              :scale sc})))))))

;; ── Pixel-Space Mouse/Key Adapter (GPUI Click / Drag / Multi-Click) ─────────

(defn- resolve-textarea-cache [session nd sc]
  (let [k      (:key nd)
        val-s  (str (or (:value nd) ""))
        sf     (when-let [sa (:surface session)] @sa)
        ec-a   (:editor-cache sf)
        cached (when ec-a (get @ec-a k))]
    (if (and cached (= (:kind cached) :textarea) (= (:text (:layout cached)) val-s))
      cached
      (let [[ix iy iw ih] (:inner nd)
            gpx    (textarea-gutter-px sc)
            text-x (+ ix gpx)
            text-w (max (sc-px 40 sc) (- iw gpx))
            dlay   (ed/build-doc-layout val-s {:text-w text-w :scale sc
                                               :syntax (:syntax (:attrs nd)) :wrap? true})]
        {:kind :textarea :layout dlay :text-x text-x :iy iy :ih ih :scroll-px 0}))))

(defn sync-cursor!
  "Update native Wayland hover cursor shape cleanly (top-level defn so live REPL
   reloads take effect immediately!). Uses `:default` arrow over open context menus."
  [wlc nodes ui-state w h sc mx my]
  (when wlc
    (if (:context-menu ui-state)
      (wl/set-cursor-shape! wlc :default)
      (let [nd (layout/hit-test nodes mx my)
            sh (cond
                 (nil? nd) :default
                 (or (= (:kind nd) :textarea) (= (:kind nd) :input)) :text
                 (or (:interactive? nd) (= (:tag nd) :button)) :pointer
                 :else :default)]
        (wl/set-cursor-shape! wlc sh)))))

(defn- close-context-menu! [ui-atom wlc]
  (reset! wl/CURSOR-OVERRIDE nil)
  (swap! ui-atom dissoc :context-menu)
  (when wlc
    (swap! wlc assoc :cursor-shape nil)))

(defn handle-gui-event! [session nodes ev]
  (let [ui-atom (:ui session)
        sf      (when-let [sa (:surface session)] @sa)
        wlc     (or (:wlc sf) @wl/ACTIVE-CLIENT)]
    (cond
      (= (:type ev) :close) :quit

      (= (:type ev) :mouse)
      (let [act (:action ev)
            mx  (:x ev)
            my  (:y ev)
            sc  (if-let [sca (:scale-atom sf)] @sca 1.0)
            vw  (if-let [wa (:w-atom sf)] @wa 1080)
            vh  (if-let [ha (:h-atom sf)] @ha 720)
            cm  (:context-menu @ui-atom)]
        (cond
          ;; Right-click -> open floating shadcn ContextMenu at (mx, my) + switch cursor to :default
          (= act :right-down)
          (let [nd   (layout/hit-test nodes mx my)
                k    (when nd (:key nd))
                kind (when nd (:kind nd))]
            (when (or (= kind :textarea) (= kind :input))
              (swap! ui-atom assoc :focus k)
              ;; Keep existing selection if right-clicking inside it; else move caret to click point
              (let [val-s (str (or (:value nd) ""))
                    sel0  (ed/normalize-sel val-s (or (get-in @ui-atom [:selections k])
                                                      (get-in @ui-atom [:cursors k])
                                                      (count val-s)))
                    [sa sb] (ed/sel-range sel0)
                    off   (if (= kind :textarea)
                            (let [ec (resolve-textarea-cache session nd sc)]
                              (ed/offset-for-point (:layout ec)
                                                   (- mx (:text-x ec))
                                                   (+ (- my (:iy ec)) (:scroll-px ec))))
                            (let [ec (when-let [ca (:editor-cache sf)] (get @ca k))
                                  sh (or (:shaped ec)
                                         (let [m (layout/gui-metrics-for :modern sc)
                                               [f p _] (layout/font-spec-for m (:ir nd))]
                                           (ed/shape-line val-s f p)))]
                              (ed/closest-index-for-x sh (+ (- mx (or (:ix ec) (first (:inner nd)))) (or (:hpx ec) 0)))))]
                (when-not (and (ed/has-selection? sel0) (>= off sa) (<= off sb))
                  (swap! ui-atom
                         (fn [u]
                           (-> u
                               (assoc-in [:selections k] (ed/collapse-sel off))
                               (assoc-in [:cursors k] off)))))))
            (reset! wl/CURSOR-OVERRIDE :default)
            (when wlc (wl/set-cursor-shape! wlc :default))
            (swap! ui-atom assoc :context-menu
                   {:x mx :y my :target-key k :target-kind kind :hover-idx nil
                    :items (build-context-menu-items kind)}))

          (= act :right-up) nil

          (= act :move)
          (if cm
            (let [{:keys [rows]} (context-menu-layout cm vw vh sc)
                  hit-r (some (fn [r]
                                (when (and (not (:sep? (:item r)))
                                           (layout/point-in-rect? mx my (:rect r)))
                                  (:idx r)))
                              rows)]
              (when wlc (wl/set-cursor-shape! wlc :default))
              (when (not= hit-r (:hover-idx cm))
                (swap! ui-atom assoc-in [:context-menu :hover-idx] hit-r)))
            (let [fk  (:focus @ui-atom)
                  sel (when fk (get-in @ui-atom [:selections fk]))]
              ;; Live mouse-drag text selection across soft-wrapped lines!
              (if (and (:down? ev) fk (:selecting? sel))
                (when-let [fnd (tui/find-node-by-key nodes fk)]
                  (cond
                    (= (:kind fnd) :textarea)
                    (let [val-s (str (or (:value fnd) ""))
                          ec    (resolve-textarea-cache session fnd sc)
                          lx    (- mx (:text-x ec))
                          ly    (+ (- my (:iy ec)) (:scroll-px ec))
                          nsel  (ed/mouse-drag val-s sel (:layout ec) lx ly)]
                      (swap! ui-atom
                             (fn [u]
                               (-> u
                                   (assoc-in [:selections fk] nsel)
                                   (assoc-in [:cursors fk] (:head nsel))))))

                    (= (:kind fnd) :input)
                    (let [val-s (str (or (:value fnd) ""))
                          ec    (when-let [ca (:editor-cache sf)] (get @ca fk))
                          sh    (or (:shaped ec)
                                    (let [m (layout/gui-metrics-for :modern sc)
                                          [f p _] (layout/font-spec-for m (:ir fnd))]
                                      (ed/shape-line val-s f p)))
                          lx    (+ (- mx (or (:ix ec) (first (:inner fnd)))) (or (:hpx ec) 0))
                          off   (ed/closest-index-for-x sh lx)
                          nsel  (assoc sel :head off :goal-x nil)]
                      (swap! ui-atom
                             (fn [u]
                               (-> u
                                   (assoc-in [:selections fk] nsel)
                                   (assoc-in [:cursors fk] off)))))
                    :else nil))
                (let [nd (layout/hit-test nodes mx my)
                      hk (when nd (:key nd))]
                  (when (not= hk (:hover @ui-atom))
                    (swap! ui-atom assoc :hover hk))))))

          (= act :up)
          (when-let [fk (:focus @ui-atom)]
            (when-let [sel (get-in @ui-atom [:selections fk])]
              (when (:selecting? sel)
                (swap! ui-atom assoc-in [:selections fk :selecting?] false))))

          (= act :down)
          (if cm
            (let [{:keys [rows]} (context-menu-layout cm vw vh sc)
                  hit-item (some (fn [r]
                                   (when (and (not (:sep? (:item r)))
                                              (layout/point-in-rect? mx my (:rect r)))
                                     (:item r)))
                                 rows)]
              (close-context-menu! ui-atom wlc)
              (when hit-item
                (run-context-menu-action! session nodes (:action hit-item))))
            (when-let [nd (layout/hit-test nodes mx my)]
            (let [k (:key nd)
                  kind (:kind nd)
                  attrs (:attrs nd)
                  clicks (or (:clicks ev) 1)
                  shift? (boolean (:shift? ev))]
              (when k (swap! ui-atom assoc :focus k))
              (cond
                (= kind :textarea)
                (let [val-s (str (or (:value nd) ""))
                      sel0  (or (get-in @ui-atom [:selections k])
                                (get-in @ui-atom [:cursors k])
                                (count val-s))
                      nsel  (if (= (active-style session) :retro)
                              (let [[ix iy _ _] (:inner nd)
                                    cw (max 1 (:char-w nd))
                                    lh (max 1 (:line-h nd))
                                    sy (or (:scroll-y nd) 0)
                                    ln (+ sy (quot (max 0 (- my iy)) lh))
                                    col (quot (max 0 (- mx ix (* 4 cw))) cw)
                                    pos (layout/line-col->cursor val-s ln col)]
                                (ed/collapse-sel pos))
                              (let [ec (resolve-textarea-cache session nd sc)
                                    lx (- mx (:text-x ec))
                                    ly (+ (- my (:iy ec)) (:scroll-px ec))]
                                (ed/mouse-down val-s sel0 (:layout ec) lx ly shift? clicks)))]
                  (swap! ui-atom
                         (fn [u]
                           (-> u
                               (assoc-in [:selections k] nsel)
                               (assoc-in [:cursors k] (:head nsel))
                               (assoc-in [:follow-caret? k] true)))))

                (= kind :input)
                (let [[ix _ _ _] (:inner nd)
                      val-s (str (or (:value nd) ""))
                      sel0  (ed/normalize-sel val-s (or (get-in @ui-atom [:selections k])
                                                        (get-in @ui-atom [:cursors k])
                                                        (count val-s)))
                      off   (if (= (active-style session) :retro)
                              (let [cw (max 1 (:char-w nd))]
                                (layout/clamp-cursor val-s (quot (max 0 (- mx ix)) cw)))
                              (let [ec (when-let [ca (:editor-cache sf)] (get @ca k))
                                    sh (or (:shaped ec)
                                           (let [m (layout/gui-metrics-for :modern sc)
                                                 [f p _] (layout/font-spec-for m (:ir nd))]
                                             (ed/shape-line val-s f p)))
                                    lx (+ (- mx (or (:ix ec) ix)) (or (:hpx ec) 0))]
                                (ed/closest-index-for-x sh lx)))
                      nsel  (cond
                              (>= clicks 3) {:anchor 0 :head (count val-s) :goal-x nil :selecting? false}
                              (= clicks 2)  (let [[a b] (ed/word-range-at val-s off)]
                                              {:anchor a :head b :goal-x nil :selecting? false})
                              shift?        {:anchor (:anchor sel0) :head off :goal-x nil :selecting? true}
                              :else         {:anchor off :head off :goal-x nil :selecting? true})]
                  (swap! ui-atom
                         (fn [u]
                           (-> u
                               (assoc-in [:selections k] nsel)
                               (assoc-in [:cursors k] (:head nsel))))))

                (:on-click attrs)
                (live/dispatch! session (:on-click attrs))

                :else nil))))

          (or (= act :wheel-up) (= act :wheel-down))
          (do
            (when cm (close-context-menu! ui-atom wlc))
            (when-let [sn (layout/hit-scroll nodes mx my)]
              (let [k (:key sn)]
                (if (= (:kind sn) :textarea)
                  (let [step (sc-px (if (= act :wheel-up) -48 48) sc)]
                    (when-let [ca (:editor-cache sf)]
                      (swap! ca update-in [k :scroll-px]
                             (fn [v]
                               (let [ec   (get @ca k)
                                     maxs (max 0 (- (or (:total-h (:layout ec)) 0) (or (:ih ec) 1)))]
                                 (max 0 (min maxs (+ (or v 0) step)))))))
                    (swap! ui-atom assoc-in [:follow-caret? k] false)
                    (live/touch! session))
                  (let [d (if (= act :wheel-up) -3 3)]
                    (swap! ui-atom update-in [:scrolls k] (fn [v] (max 0 (+ (or v 0) d)))))))))

          :else nil)
        :ok)

      (= (:type ev) :key)
      (if-let [_cm (:context-menu @ui-atom)]
        (do
          (close-context-menu! ui-atom wlc)
          (if (= (:key ev) :esc)
            :ok
            (tui/handle-input-event! session nodes ev)))
        (tui/handle-input-event! session nodes ev))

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

;; ── Live Interactive Wayland Lifecycle (`attach!` + `run!`) ─────────────────

(defn attach!
  "Attach a live Wayland HiDPI GPU GUI surface to `session` (standalone via
   `gpu-gui/run!` or simultaneously alongside TUI + Web on one shared REPL port!).
   Returns a lifecycle handle `{:kind :gui :poll-fds :poll-wait-ms :step! :repaint! :close!}`."
  [session opts]
  (let [lw0      (or (:width opts) 1080)
        lh0      (or (:height opts) 720)
        sc0      (max 1.0 (double (or (:scale opts) 1.0)))
        wlc      (wl/connect! {:path (:wayland-socket opts)
                               :title (or (:title opts) (:title session) "Enchant")
                               :width lw0 :height lh0 :scale (:scale opts)})
        lw-a     (atom lw0)
        lh-a     (atom lh0)
        sc-a     (atom sc0)
        [pw0 ph0] (wl/phys-dims lw0 lh0 sc0 false)
        w-a      (atom pw0)
        h-a      (atom ph0)
        fb-id    (ec.gfx/create pw0 ph0)
        gpu-a    (atom (gpu-sh/create-gpu-ctx pw0 ph0))
        nodes-a  (atom [])
        ecache-a (atom {})
        last-rev (atom -1)
        caret-ts (atom (ec.time/monotonic))
        blink-on (atom true)
        closed?  (atom false)
        reset-blink! (fn []
                       (reset! caret-ts (ec.time/monotonic))
                       (when-not @blink-on
                         (reset! blink-on true)
                         (swap! (:ui session) assoc :caret-on? true)))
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
                   (when-not @closed?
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
                           (reset! last-rev rev))))))
        sf-map   {:kind :gui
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
                  :editor-cache ecache-a
                  :wlc wlc
                  :repaint! repaint!
                  :handle-event! (fn [ev]
                                   (let [res (handle-gui-event! session @nodes-a (assoc ev :source :gui))]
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
                                  :rev @(:rev session) :gpu (:available @gpu-a)})}]
    (live/register-surface! session :gui sf-map)
    (swap! (:ui session) assoc :live-blink? true :caret-on? true)
    (when-not (:quiet? opts)
      (println (str "[ec.ui.gpu-gui] connected to Wayland (" (:path @wlc) ")"
                    " | style=" (name (active-style session))
                    " | FreeType=" (:freetype? (ec.gfx/font-info))
                    " | GPU=" (:available @gpu-a)
                    (when (:repl-port opts) (str " | REPL tcp://127.0.0.1:" (:repl-port opts))))))
    {:kind :gui
     :wlc wlc
     :poll-fds (fn [] [(:fd @wlc)])
     :poll-wait-ms (fn [now-ms] (wl/next-repeat-wait-ms wlc now-ms))
     :repaint! repaint!
     :step! (fn [_poll-ev]
              (let [evs   (wl/poll-events! wlc)
                    quit? (reduce (fn [q? e]
                                    (cond
                                      q? true
                                      (= (:type e) :resize)
                                      (do (sync-fb! (:width e) (:height e) @sc-a) false)
                                      (= (:type e) :scale)
                                      (do (sync-fb! @lw-a @lh-a (:scale e)) false)
                                      :else
                                      (do
                                        (when (or (= (:type e) :key)
                                                  (and (= (:type e) :mouse) (= (:action e) :down)))
                                          (reset-blink!))
                                        (when (and (= (:type e) :mouse) (= (:action e) :move))
                                          (sync-cursor! wlc @nodes-a @(:ui session) @w-a @h-a @sc-a (:x e) (:y e)))
                                        (let [r (= :quit (handle-gui-event! session @nodes-a (assoc e :source :gui)))]
                                          (when (and (not r)
                                                     (or (= (:type e) :key)
                                                         (and (= (:type e) :mouse) (= (:action e) :down))))
                                            (repaint! false))
                                          r))))
                                  false
                                  evs)]
                ;; Crisp GPUI 530ms caret blink (always solid while typing/holding!)
                (let [t-now (ec.time/monotonic)
                      want? (zero? (mod (quot (max 0 (- t-now @caret-ts)) 530) 2))]
                  (when (not= want? @blink-on)
                    (reset! blink-on want?)
                    (swap! (:ui session) assoc :caret-on? want?)))
                (if (or quit? (:closed? @wlc))
                  :quit
                  (do
                    (repaint! false)
                    :ok))))
     :close! (fn []
               (when-not @closed?
                 (reset! closed? true)
                 (live/unregister-surface! session :gui)
                 (gpu-sh/free-gpu-ctx! @gpu-a)
                 (wl/disconnect! wlc)))}))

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
      (let [repl-srv (live/start-repl-server! {:port (:repl-port opts)
                                               :socket (:repl-socket opts)})
            h        (attach! session opts)]
        (try
          (loop []
            (let [now-ms   (ec.time/monotonic)
                  rep-wait ((:poll-wait-ms h) now-ms)
                  poll-ms  (if rep-wait (min 16 (max 1 rep-wait)) 16)
                  pfds     (into ((:poll-fds h)) (live/repl-poll-fds repl-srv))
                  ev       (ec.pty/poll [] pfds poll-ms)
                  _        (live/poll-repl-server! repl-srv session)
                  res      ((:step! h) ev)]
              (if (= res :quit)
                :ok
                (recur))))
          (finally
            ((:close! h))
            (live/stop-repl-server! repl-srv)))))))
