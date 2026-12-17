;; Wayland framebuffer targets for laid-out Loom parts. Modern uses FreeType
;; and clipped drawing primitives. Retro submits quads and bitmap text.
(ns ^:native ui.render.desktop.gpu
  (:require [ui.patterns :as motif]
            [ui.style :as look]
            [clojure.string       :as str]
            [ui.input.text         :as ed]
            [ui.render.input :as km]
            [ui.render.engine.scene :as scene]
            [ui.render.engine.shader     :as gpu-sh]
            [ui.render.engine.layout         :as layout]
            [ui.render.session           :as live]
            [ui.render.appearance        :as appearance]
            [ui.style.font               :as font]
            [ui.style.protocols          :as proto]
            [ui.style.theme          :as theme]
            [ui.render.terminal            :as tui]
            [ui.render.desktop.wayland :as wl]))

(defn active-style [session]
  (or (:style @(:state session))
      (:style @(:ui session))
      :modern))

;; ── Retro Scene Packing (Vulkan SPIR-V Quad Buffer + 8x8 Text List) ─────────

(defn build-scene
  ([nodes theme ui] (scene/build-scene nodes theme ui))
  ([nodes theme ui scale] (scene/build-scene nodes theme ui scale)))

;; ── Antialiased TrueType and vector framebuffer painter ───────────────

(defn classify-org-lines [lines] (ed/classify-org-lines lines))

(defn- draw-text-modern! [fb-id x y text argb metrics ir [cx cy cw ch]]
  (when-not (empty? (str (or text "")))
    (let [[fk px _] (layout/font-spec-for metrics ir)]
      (ec.gfx/draw-text-aa fb-id x y (str text) argb fk px cx cy cw ch))))

(defn- textarea-gutter-px [sc]
  (let [gpx-sm (theme/scale-px 12 sc)
        mcw    (max 6 (:w (try (ec.gfx/measure-text "0" "mono" gpx-sm)
                               (catch _ {:w (theme/scale-px 7 sc)}))))]
    (+ (* 3 mcw) (theme/scale-px 14 sc))))

;; ── Command menu ──────────────────────

(defn build-context-menu-items [kind]
  (let [contexts (case kind :textarea [:editor :global] :input [:input :global] [:global])]
    (mapv (fn [item]
            (if-let [action (:action item)]
              (assoc item :keys (km/hint-for contexts action)) item))
          (motif/editor-menu-items kind))))
(defonce MENU-CACHE (ec.system/ephemeral-atom nil))

(defn context-menu-layout [menu w h sc]
  (let [items (:items menu)
        sig [(:x menu) (:y menu) items (:hover-idx menu) (:theme menu) w h sc (look/revision)]
        cached @MENU-CACHE]
    (if (= sig (:sig cached)) (:layout cached)
      (let [metrics (assoc (layout/gui-metrics-for :modern sc (:theme menu))
                           :interaction {:hover (:id (get items (:hover-idx menu)))})
            nodes (layout/layout-popover (motif/context-menu items) [(:x menu) (:y menu)] w h metrics)
            rows (vec (keep (fn [node]
                              (when-let [i (:data-menu-index (:attrs node))]
                                {:idx i :item (nth items i) :rect (:rect node)}))
                            nodes))
            result {:rect (:rect (first nodes)) :rows rows :nodes nodes}]
        (reset! MENU-CACHE {:sig sig :layout result})
        result))))

(defonce LAYOUT-CACHE (ec.system/ephemeral-atom nil))
(defonce FRAME-CACHE (ec.system/ephemeral-atom nil))
(defonce CACHE-EPOCH (ec.system/ephemeral-atom 0))

(defn invalidate-caches!
  "Clear cached Hiccup/layout and incremental overlay frame state (called on live reload)."
  []
  (swap! CACHE-EPOCH (fn [n] (inc (or n 0))))
  (reset! MENU-CACHE nil)
  (reset! LAYOUT-CACHE nil)
  (reset! FRAME-CACHE nil))

(defn paint-modern-to-fb!
  "Paint measured Loom parts, shaped text, and editor selections at the physical display scale."
  ([fb-id w h nodes th ui-state gpu-ctx]
   (paint-modern-to-fb! fb-id w h nodes th ui-state gpu-ctx 1.0 nil))
  ([fb-id w h nodes th ui-state gpu-ctx scale]
   (paint-modern-to-fb! fb-id w h nodes th ui-state gpu-ctx scale nil))
  ([fb-id w h nodes th ui-state gpu-ctx scale editor-cache-a]
   (let [sc         (max 1.0 (double (or scale 1.0)))
         metrics    (layout/gui-metrics-for :modern sc (:system th))
         clear-argb (theme/rgb->argb (get-in th [:surfaces :base]))
         focus-k    (:focus ui-state)
         hover-k    (:hover ui-state)
         cursors    (or (:cursors ui-state) {})
         selections (or (:selections ui-state) {})
         follow-m   (or (:follow-caret? ui-state) {})
         caret-on?  (if (:live-blink? ui-state) (not= false (:caret-on? ui-state true)) true)
         sel-argb   (theme/rgb->argb (get-in th [:editor :selection]))
         brk-fill   (theme/rgb->argb (get-in th [:editor :match-fill]))
         brk-bdr    (theme/rgb->argb (get-in th [:editor :match-line]))
         thumb-argb (theme/rgb->argb (get-in th [:editor :scroll-thumb]))
         gpu-res    {:gpu? (boolean (and gpu-ctx (:available gpu-ctx)))}
         texts-log  (atom [])]
     ;; An incremental overlay pass keeps the underlying framebuffer.
     (when-not (:overlay? ui-state) (ec.gfx/fill-rect fb-id 0 0 w h clear-argb))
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
             fg-u32     (theme/rgb->argb (:fg c) (int (+ 0.5 (* 255.0 (double (or (:opacity c) 1.0))))))
             lh         (:line-h nd)]

         (scene/paint-items! fb-id (scene/surface-quads nd c th ui-state sc [0 0 w h]))

         (cond
           (= kind :hr)
           (let [lcol (theme/rgb->argb (or (:border c) (get-in th [:lines :subtle])))]
             (ec.gfx/fill-rect fb-id rx ry rw (theme/scale-px 1 sc) lcol))

           (= kind :image)
           (scene/paint-items! fb-id [{:image (proto/image-source->gpu (:src nd))
                                       :rect inner :clip clip
                                       :radius (theme/scale-px (:radius c) sc)
                                       :opacity (or (:opacity c) 1.0)}])

           (= kind :path)
           (let [items (filter :mesh (:items (scene/build-scene [nd] th ui-state sc)))]
             (scene/paint-items! fb-id items))

           (= kind :canvas)
           (scene/paint-items! fb-id [{:canvas true :rect inner :clip iclip}])

           ;; A program-styled code surface: rows of [text ink fill bold?] runs
           (= kind :code)
           (let [[fk px _] (layout/font-spec-for metrics (assoc ir :type :mono))
                 cw-px (max 1 (or (:w (try (ec.gfx/measure-text "MMMMMMMMMM" fk px) (catch _ nil))) (* 10 (:char-w nd))))
                 cw-px (/ (double cw-px) 10.0)
                 tm (try (ec.gfx/measure-text "Ag" fk px) (catch _ {:h px}))
                 y-off (quot (max 0 (- lh (or (:h tm) px))) 2)
                 g (or (:gutter nd) 0)
                 x0 (+ ix (int (* g cw-px)))
                 clipped (fn [x y w hh] (let [x1 (max x icx) y1 (max y icy)
                                              x2 (min (+ x w) (+ icx icw)) y2 (min (+ y hh) (+ icy ich))]
                                          (when (and (< x1 x2) (< y1 y2)) [x1 y1 (- x2 x1) (- y2 y1)])))
                 rows (or (:rows nd) [])]
             (loop [i 0]
               (when (and (< i (count rows)) (< (* i lh) ih))
                 (let [r (nth rows i) y (+ iy (* i lh))]
                   (when-let [rb (theme/code-fill th (:fill r))]
                     (when-let [[a b c2 d] (clipped ix y iw lh)] (ec.gfx/fill-rect fb-id a b c2 d (theme/rgb->argb rb))))
                   (when (pos? g)
                     (let [num (str (or (:n r) "")) nx (+ ix (int (* (- g 1 (count num)) cw-px)))]
                       (ec.gfx/draw-text-aa fb-id nx (+ y y-off) num
                                            (theme/rgb->argb (theme/code-ink th (if (:cur? r) :gutter-cur :gutter)))
                                            fk px icx icy icw ich)))
                   (loop [runs (:runs r) col 0]
                     (when (seq runs)
                       (let [[txt ink fill _] (first runs) txt (str txt) n (count txt)
                             x (+ x0 (int (* col cw-px)))]
                         (when-let [fb (theme/code-fill th fill)]
                           (when-let [[a b c2 d] (clipped x y (int (+ 0.999 (* n cw-px))) lh)]
                             (ec.gfx/fill-rect fb-id a b c2 d (theme/rgb->argb fb))))
                         (ec.gfx/draw-text-aa fb-id x (+ y y-off) txt (theme/rgb->argb (theme/code-ink th ink))
                                              fk px icx icy icw ich)
                         (recur (rest runs) (+ col n)))))
                   (recur (inc i))))))

           (or (= kind :text) (= kind :leaf))
           (let [lines (or (:lines nd) [])
                 [fk px _] (layout/font-spec-for metrics ir)
                 tm    (try (ec.gfx/measure-text "Ag" fk px) (catch _ {:h px}))
                 th-px (or (:h tm) px)
                 y-off (quot (max 0 (- lh th-px)) 2)]
             (loop [i 0]
               (when (< i (count lines))
                 (let [ln (nth lines i)]
                   (when-not (empty? ln)
                     (let [ty (+ iy (* i lh) y-off)]
                       (ec.gfx/draw-text-aa fb-id ix ty ln fg-u32 fk px icx icy icw ich)
                       (when-let [drects (font/decoration-rects (:text-decoration c) ix ty
                                                                (or (:w (try (ec.gfx/measure-text ln fk px) (catch _ nil)))
                                                                    (* (count ln) (max 4 (:char-w nd))))
                                                                px nil)]
                         (doseq [[dx dy dw dh] drects]
                           (ec.gfx/fill-rect fb-id (int dx) (int dy) (max 1 (int dw)) (max 1 (int dh)) fg-u32)))
                       (swap! texts-log conj {:text ln}))))
                 (recur (inc i)))))

           ;; ── GPUI `ShapedLine` Single-Line Input (with selection + hscroll) ─
           (= kind :input)
           (let [val-s    (str (or (:value nd) ""))
                 ph       (str (or (:placeholder nd) ""))
                 empty-v? (empty? val-s)
                 shown    (if (and empty-v? (not focused?)) ph val-s)
                 t-argb   (if (and empty-v? (not focused?))
                            (theme/rgb->argb (get-in th [:editor :placeholder]))
                            fg-u32)
                 [fk px _] (layout/font-spec-for metrics ir)
                 sh       (ed/shape-line (if (and empty-v? (not focused?)) shown val-s) fk px)
                 sel      (ed/normalize-sel val-s (or (get selections k) (get cursors k) (count val-s)))
                 head-x   (ed/x-for-index sh (:head sel))
                 hpx      (if (and focused? (> head-x (- iw (theme/scale-px 12 sc))))
                            (- head-x (- iw (theme/scale-px 20 sc)))
                            0)
                 y-off    (quot (max 0 (- ih (:height sh))) 2)]
             (when editor-cache-a
               (swap! editor-cache-a assoc k {:kind :input :shaped sh :ix ix :hpx hpx :font fk :px px}))
             (when (and focused? (ed/has-selection? sel))
               (let [[sa sb] (ed/sel-range sel)
                     x0 (- (+ ix (ed/x-for-index sh sa)) hpx)
                     x1 (- (+ ix (ed/x-for-index sh sb)) hpx)]
                 (ec.gfx/rounded-rect fb-id x0 (+ iy (theme/scale-px 1 sc)) (max 2 (- x1 x0))
                                      (max (theme/scale-px 14 sc) (- ih (theme/scale-px 2 sc))) (theme/scale-px 3 sc)
                                      sel-argb 0 0 icx icy icw ich)))
             (when-not (empty? shown)
               (ec.gfx/draw-text-aa fb-id (- ix hpx) (+ iy y-off) shown t-argb fk px icx icy icw ich)
               (swap! texts-log conj {:text shown}))
             (when (and focused? caret-on?)
               (let [cx-px (- (+ ix head-x) hpx)
                     cw-c  (max 2 (theme/scale-px 2 sc))
                     caret (theme/rgb->argb (get-in th [:editor :caret]))]
                 (ec.gfx/rounded-rect fb-id cx-px (+ iy (theme/scale-px 1 sc)) cw-c
                                      (max (theme/scale-px 14 sc) (- ih (theme/scale-px 2 sc))) 1 caret 0 0 icx icy icw ich))))

           ;; ── GPUI `DocLayout` Soft-Wrapped Org-Modern Mixed-Pitch Editor ─
           (= kind :textarea)
           (let [val-s     (str (or (:value nd) ""))
                 gutter-px (if (:region-mode attrs) 0 (textarea-gutter-px sc))
                 text-x    (+ ix gutter-px)
                 text-w    (max (theme/scale-px 40 sc) (- iw gutter-px))
                 dlay      (or (:field-layout nd) (ed/build-doc-layout val-s {:text-w text-w
                                                       :scale sc
                                                       :theme-id (:system th)
                                                       :syntax (:syntax attrs)
                                                       :wrap? true}))
                 sel       (ed/normalize-sel val-s (or (get selections k) (get cursors k) (count val-s)))
                 pt        (ed/point-for-offset dlay (:head sel))
                 cur-ln    (:line pt)
                 prev-ec   (when editor-cache-a (get @editor-cache-a k))
                 follow?   (and focused? (not= false (get follow-m k true)))
                 base-sy   (or (:scroll-px prev-ec) 0)
                 scroll-px (if follow?
                             (ed/ensure-caret-visible base-sy (:y pt) (:h pt) ih (:total-h dlay))
                             (max 0 (min (max 0 (- (:total-h dlay) ih)) base-sy)))
                 vis-rows  (max 3 (quot ih (max 1 (theme/scale-px 21 sc))))
                 tclip     (layout/intersect-rect iclip [text-x iy text-w ih])
                 [tcx tcy tcw tch] tclip
                 gpx-sm    (theme/scale-px 12 sc)
                 g-fm      (ed/font-metrics "mono" gpx-sm)
                 ln-fg     (theme/rgb->argb (get-in th [:editor :gutter]))
                 act-fg    (theme/rgb->argb (get-in th [:editor :active-gutter]))
                 hl-bg     (theme/rgb->argb (get-in th [:editor :active-line]))
                 sep-col   (theme/rgb->argb (get-in th [:editor :separator]))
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
             (when (pos? gutter-px) (ec.gfx/fill-rect fb-id (+ ix gutter-px (- (theme/scale-px 7 sc))) iy (theme/scale-px 1 sc) ih sep-col))
             ;; 1. Paint per-row backgrounds, code-block tints, quote bars, active line highlight & gutter
             (doseq [vr vrows]
               (let [ry (+ iy (- (:y vr) scroll-px))
                     rh (:h vr)]
                 (when (and (> (+ ry rh) iy) (< ry (+ iy ih)))
                   (let [li   (:line vr)
                         act? (and focused? (= li cur-ln))]
                     (when (and (:code-bg? vr) (not act?))
                       (ec.gfx/fill-rect fb-id (- text-x (theme/scale-px 4 sc)) ry (+ text-w (theme/scale-px 4 sc)) rh (theme/rgb->argb (get-in th [:surfaces (:surface vr)]))))
                     (when act?
                       (ec.gfx/rounded-rect fb-id ix ry iw rh (theme/scale-px 4 sc) hl-bg 0 0 icx icy icw ich))
                     (when (:qbar? vr)
                       (ec.gfx/fill-rect fb-id (- text-x (theme/scale-px 2 sc)) (+ ry (theme/scale-px 2 sc))
                                         (theme/scale-px 2 sc) (max 2 (- rh (theme/scale-px 4 sc))) (theme/rgb->argb (get-in th [:lines (:line-l vr)]))))
                     (when (and (pos? gutter-px) (:first-v? vr))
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
                     (ec.gfx/rounded-rect fb-id (+ text-x (:x sr)) (+ sy (theme/scale-px 1 sc))
                                          (:w sr) (max 2 (- sh (theme/scale-px 2 sc))) (theme/scale-px 3 sc)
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
                             bw-b (max (theme/scale-px 6 sc) (- bx1 bx0))]
                         (ec.gfx/rounded-rect fb-id bx0 (+ by (theme/scale-px 1 sc)) bw-b
                                              (max 2 (- bh (theme/scale-px 2 sc))) (theme/scale-px 3 sc)
                                              brk-fill brk-bdr (theme/scale-px 1 sc) tcx tcy tcw tch)))))))
             ;; 3. Paint mixed-pitch antialiased text for visible visual rows
             (doseq [vr vrows]
               (let [ry (+ iy (- (:y vr) scroll-px))
                     rh (:h vr)]
                 (when (and (> (+ ry rh) iy) (< ry (+ iy ih)))
                   (let [txt (:text vr)]
                     (when-not (empty? txt)
                       (let [sh     (:shaped vr)
                             ly-off (quot (max 0 (- rh (:height sh))) 2)
                             l-fg   (theme/rgb->argb (or (get-in th [:inks (:ink vr)]) (get-in th [:inks :text])))]
                         (ec.gfx/draw-text-aa fb-id (+ text-x (:x-pad vr)) (+ ry ly-off)
                                              txt l-fg (:font vr) (:px vr) tcx tcy tcw tch)
                         (swap! texts-log conj {:text txt})))))))
             ;; 4. Paint crisp blinking pixel-exact caret at GPUI `point-for-offset`
             (when (and focused? caret-on?)
               (let [cx-px (+ text-x (:x pt))
                     cy-px (+ iy (- (:y pt) scroll-px) (theme/scale-px 2 sc))
                     ch-px (max (theme/scale-px 14 sc) (- (:h pt) (theme/scale-px 4 sc)))
                     cw-c  (max 2 (theme/scale-px 2 sc))
                     caret (theme/rgb->argb (get-in th [:editor :caret]))]
                 (when (and (> (+ cy-px ch-px) iy) (< cy-px (+ iy ih)))
                   (ec.gfx/rounded-rect fb-id cx-px cy-px cw-c ch-px 1 caret 0 0 tcx tcy tcw tch))))
             ;; 5. Slim shadcn/GPUI vertical scrollbar thumb when content overflows
             (let [tot-h (:total-h dlay)]
               (when (> tot-h ih)
                 (let [sb-w  (theme/scale-px 4 sc)
                       sb-r  (max 2 (quot sb-w 2))
                       sb-x  (- (+ rx rw) sb-w (theme/scale-px 3 sc))
                       th-h  (max (theme/scale-px 22 sc) (quot (* ih ih) (max 1 tot-h)))
                       max-s (max 1 (- tot-h ih))
                       th-y  (+ iy (quot (* scroll-px (max 0 (- ih th-h))) max-s))]
                   (ec.gfx/rounded-rect fb-id sb-x th-y sb-w th-h sb-r thumb-argb 0 0 cx cy cw ch)))))

           :else nil)))
     {:gpu (assoc gpu-res :style :modern :scale sc :quads (count nodes))
      :texts @texts-log})))

;; ── Retro Frame Rasterizer (Vulkan SPIR-V Primary + CPU SDF Fallback) ───────

(defn paint-scene-to-fb!
  [fb-id w h gpu-ctx scene]
  (let [gpu-res (if (and gpu-ctx (:available gpu-ctx) (seq (:quad-words scene))
                         (<= (count (:quad-words scene)) (* 8 (:cap-quads gpu-ctx)))
                         (= (:w gpu-ctx) w) (= (:h gpu-ctx) h))
                  (try
                    (gpu-sh/render-quads-to-fb! gpu-ctx fb-id w h (:clear-argb scene) (:quad-words scene))
                    (catch _ {:gpu? false}))
                  {:gpu? false})]
    (when-not (:gpu? gpu-res) (ec.gfx/fill-rect fb-id 0 0 w h (:clear-argb scene)))
    (scene/paint-items! fb-id (if (:gpu? gpu-res) (:cpu-tail scene) (:items scene)))
    (assoc gpu-res :style :retro)))

(defn render-frame!
  "Render `session` into `fb-id` (sized `phys-w × phys-h`) at HiDPI `scale`.
   Reuses the measured tree across caret and selection changes. Focus, hover,
   skin and view changes can alter Loom layout and are part of the cache key."
  ([session fb-id w h gpu-ctx] (render-frame! session fb-id w h gpu-ctx 1.0))
  ([session fb-id w h gpu-ctx scale]
   (let [sc         (max 1.0 (double (or scale 1.0)))
         st-kw      (active-style session)
         ui         @(:ui session)
         th-id      @(:theme session)
         th         (theme/get-theme th-id (appearance/native-mode session))
         hist       @(:history session)
         view-sig {:session (:view session) :view @(:view session)
                   :view-rev (:view-revision ui) :state @(:state session) :drafts (:drafts ui)
                   :theme th-id :color-mode (:mode th) :target (:target ui) :hist-cur (:cursor hist) :hist-cnt (count (:stack hist))
                   :epoch @CACHE-EPOCH :looks (look/revision)}
         offset (get-in ui [:page-offset :gui] 0)
         layout-sig [view-sig st-kw w h sc offset (:scrolls ui) (:focus ui) (:hover ui)]
         lc         @LAYOUT-CACHE
         nodes      (if (and lc (= (:sig lc) layout-sig))
                      (:nodes lc)
                      (let [metrics (layout/gui-metrics-for st-kw sc th-id)
                            hiccup  (if (= view-sig (:view-sig lc)) (:tree lc) (live/render-hiccup session :gui))
                            ns-out  (layout/layout-in hiccup [0 0 w h] (assoc metrics :interaction ui) (:scrolls ui) offset)]
                        (reset! LAYOUT-CACHE {:sig layout-sig :nodes ns-out :view-sig view-sig :tree hiccup})
                        ns-out))]
     (let [menu (:context-menu ui)
           menu-nodes (when menu (:nodes (context-menu-layout menu w h sc)))
           hover-id (:id (get (:items menu) (:hover-idx menu)))
           overlay-ui {:overlay? true :hover hover-id}]
       (if (= st-kw :retro)
         (let [all-nodes (into nodes menu-nodes)
               scene (build-scene all-nodes th (if menu (assoc ui :hover hover-id) ui) sc)
               gpu (paint-scene-to-fb! fb-id w h gpu-ctx scene)]
           (reset! FRAME-CACHE nil)
           {:nodes nodes :scene scene :gpu gpu :style :retro :scale sc})
         (let [sig [fb-id layout-sig (dissoc ui :context-menu) (dissoc menu :hover-idx)]
               cached @FRAME-CACHE
               reuse? (and menu (= sig (:sig cached)))
               base (if reuse? (:base cached)
                      (let [sf (when-let [sa (:surface session)] @sa)]
                        (paint-modern-to-fb! fb-id w h nodes th ui gpu-ctx sc (:editor-cache sf))))]
           (when menu
             (paint-modern-to-fb! fb-id w h menu-nodes th overlay-ui gpu-ctx sc nil))
           (reset! FRAME-CACHE {:sig sig :base base})
           {:nodes nodes :scene {:texts (:texts base) :cpu-quads nodes}
            :gpu (:gpu base) :style :modern :scale sc}))))))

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
            gpx    (if (get-in nd [:attrs :region-mode]) 0 (textarea-gutter-px sc))
            text-x (+ ix gpx)
            text-w (max (theme/scale-px 40 sc) (- iw gpx))
            dlay   (or (:field-layout nd) (ed/build-doc-layout val-s {:text-w text-w :scale sc
                                               :theme-id @(:theme session) :syntax (:syntax (:attrs nd)) :wrap? true}))]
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
              (live/focus! session k)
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
                                         (let [m (layout/gui-metrics-for :modern sc @(:theme session))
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
                   {:x mx :y my :theme @(:theme session) :target-key k :target-kind kind :hover-idx nil
                    :items (build-context-menu-items (layout/field-kind nd))}))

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
                                    (let [m (layout/gui-metrics-for :modern sc @(:theme session))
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
                (tui/handle-input-event! session nodes {:type :command :action (:action hit-item)})))
            (when-let [nd (layout/hit-test nodes mx my)]
            (let [k (:key nd)
                  kind (:kind nd)
                  attrs (:attrs nd)
                  clicks (or (:clicks ev) 1)
                  shift? (boolean (:shift? ev))]
              (when k (live/focus! session k))
              (cond
                (= kind :textarea)
                (let [val-s (str (or (:value nd) ""))
                      sel0  (or (get-in @ui-atom [:selections k])
                                (get-in @ui-atom [:cursors k])
                                (count val-s))
                      nsel  (if (= (active-style session) :retro)
                              (ed/collapse-sel (ed/cell-offset nd @ui-atom (:char-w nd) (:line-h nd) mx my))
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
                              (ed/cell-offset nd @ui-atom (:char-w nd) (:line-h nd) mx my)
                              (let [ec (when-let [ca (:editor-cache sf)] (get @ca k))
                                    sh (or (:shaped ec)
                                           (let [m (layout/gui-metrics-for :modern sc @(:theme session))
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
            (if-let [sn (layout/hit-scroll nodes mx my)]
              (let [k (:key sn)]
                (if (= (:kind sn) :textarea)
                  (let [step (theme/scale-px (if (= act :wheel-up) -48 48) sc)]
                    (when-let [ca (:editor-cache sf)]
                      (swap! ca update-in [k :scroll-px]
                             (fn [v]
                               (let [ec   (get @ca k)
                                     maxs (max 0 (- (or (:total-h (:layout ec)) 0) (or (:ih ec) 1)))]
                                 (max 0 (min maxs (+ (or v 0) step)))))))
                    (swap! ui-atom assoc-in [:follow-caret? k] false)
                    (live/touch! session))
                  (let [d (if (= act :wheel-up) -3 3)]
                    (swap! ui-atom update-in [:scrolls k] (fn [v] (max 0 (+ (or v 0) d)))))))
              (tui/scroll-page! session nodes :gui act)))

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
        caret-ts (atom (ec.core.time/monotonic))
        blink-on (atom true)
        closed?  (atom false)
        reset-blink! (fn []
                       (reset! caret-ts (ec.core.time/monotonic))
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
      (println (str "[ui.render.desktop.gpu] connected to Wayland (" (:path @wlc) ")"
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
              (appearance/poll! session)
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
                (let [t-now (ec.core.time/monotonic)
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
        (println (str "[ui.render.desktop.gpu] rendered headless " (:w r) "x" (:h r)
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
            (let [now-ms   (ec.core.time/monotonic)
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
