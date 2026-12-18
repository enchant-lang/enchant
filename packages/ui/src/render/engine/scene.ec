;; Unified Portable Display-List Compiler (`ui.render.engine.scene`).
;;
;; Projects laid-out Loom + portable Hiccup trees into ONE canonical 7-op
;; Display List IR shared across:
;;   - GLES3 (`gl_ec.rs` on Wayland EGL & Android ANativeWindow)
;;   - Vulkan SPIR-V compute (`ui.render.engine.shader` + `compute.shader`)
;;   - CPU framebuffer fallback (`ec.gfx/*`)
;;   - Headless visual tests & HD-2D gaming viewports (`[:canvas ...]`)
(ns ^:native ui.render.engine.scene
  "Unified portable 7-op UI display-list IR compiler for GLES3, Vulkan SPIR-V, CPU framebuffer, and HD-2D canvases."
  (:require [compute.shader :as cshader]
            [ui.render.engine.layout :as layout]
            [ui.render.engine.geometry :as geom]
            [ui.style.font :as font]
            [ui.style.motion :as motion]
            [ui.style.protocols :as proto]
            [ui.style.theme :as theme]
            [ui.input.text :as ed]
            [ui.style.material :as material]))

(defn- clamp-u32 [v]
  (max 0 (int v)))

(defn argb->rgba-f32
  "Convert a 32-bit ARGB int or `[r g b a]` vector into `[r g b a]` floats in `0.0..1.0`."
  [c]
  (cond
    (nil? c) [0.0 0.0 0.0 0.0]
    (vector? c) (if (>= (count c) 4)
                  [(double (nth c 0)) (double (nth c 1)) (double (nth c 2)) (double (nth c 3))]
                  [(/ (double (nth c 0 0)) 255.0) (/ (double (nth c 1 0)) 255.0) (/ (double (nth c 2 0)) 255.0) 1.0])
    (number? c)
    (let [u (if (< c 0) (+ c 4294967296) c)
          a (/ (mod (quot u 16777216) 256) 255.0)
          r (/ (mod (quot u 65536) 256) 255.0)
          g (/ (mod (quot u 256) 256) 255.0)
          b (/ (mod u 256) 255.0)]
      [r g b a])
    :else [0.0 0.0 0.0 0.0]))

(defn- rgba-f->argb [[r g b a]]
  (theme/rgb->argb [(int (+ 0.5 (* 255.0 (double r))))
                    (int (+ 0.5 (* 255.0 (double g))))
                    (int (+ 0.5 (* 255.0 (double b))))]
                   (int (+ 0.5 (* 255.0 (double (or a 1.0)))))))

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

(defn- packable? [q]
  ;; The legacy 8-word Vulkan ABI packs unclipped opaque rounded rects without
  ;; shaders, gradients, transforms, meshes, images, or backdrop blur.
  (and (:rect q) (nil? (:blur q)) (nil? (:material q))
       (nil? (:paint-layers q)) (nil? (:mesh q)) (nil? (:image q))
       (nil? (:transform q)) (nil? (:clip-path q))
       (= 1.0 (double (or (:opacity q) 1.0)))
       (number? (:bw q))
       (or (and (zero? (:radius q)) (zero? (:bw q)))
           (= (:rect q) (layout/intersect-rect (:rect q) (:clip q))))))

(defn- quad-words [quads]
  (let [words (atom [])]
    (doseq [q quads]
      (pack-quad! words (:rect q) (:clip q) (:fill q) (:border q) (:bw q) (:radius q)))
    @words))

(defn ring-quads [node radius ring scale]
  (let [[x y w h] (:rect node)
        clip (or (:parent-clip node) (:clip node))
        stroke (theme/scale-px (or (:width ring) 0) scale)]
    (if (zero? stroke) []
      (let [outset (+ stroke (theme/scale-px (:offset ring) scale))
            x (- x outset) y (- y outset) w (+ w (* 2 outset)) h (+ h (* 2 outset))
            rect [x y w h] radius (+ radius outset)
            quad {:rect rect :fill 0 :border (theme/rgba->argb (:color ring)) :bw stroke :radius radius
                  :border-style (if (:dashed? ring) :dashed :solid)}
            dash (* 3 stroke) side (max stroke (min radius (quot (min w h) 2)))
            slices (if (:dashed? ring)
                     (concat
                       (for [dx (range 0 w (* 2 dash)) py [y (- (+ y h) side)]]
                         [(+ x dx) py dash side])
                       (for [dy (range side (- h side) (* 2 dash)) px [x (- (+ x w) side)]]
                         [px (+ y dy) side dash]))
                     [rect])]
        (vec (keep (fn [slice]
                     (let [[_ _ cw ch :as area] (layout/intersect-rect clip slice)]
                       (when (and (pos? cw) (pos? ch)) (assoc quad :clip area)))) slices))))))

(defn- shadow-quad [node radius scale layer]
  (let [[x y w h :as rect] (:rect node) clip (:clip node)
        tint (theme/rgba->argb (:color layer))
        dy (theme/scale-px (:y layer) scale)]
    (if (:inset? layer)
      {:rect rect :clip (layout/intersect-rect clip [x y w (max 0 dy)])
       :fill 0 :border tint :bw dy :radius radius}
      (let [spread (theme/scale-px (:spread layer) scale)
            dx (theme/scale-px (:x layer) scale)]
        {:rect [(+ x dx (- spread)) (+ y dy (- spread)) (+ w (* 2 spread)) (+ h (* 2 spread))]
         :clip (or (:parent-clip node) clip) :fill tint :border 0 :bw 0
         :radius (max 0 (+ radius spread)) :blur (theme/scale-px (:blur layer) scale)}))))

(defn- side-line-color [theme colors spec]
  (cond
    (= spec :paint) (:border colors)
    (map? spec) (cond
                  (= :paint (:color spec)) (:border colors)
                  (= :current (:color spec)) (:fg colors)
                  (keyword? (:color spec)) (get-in theme [:lines (:color spec)])
                  :else (theme/resolve-color-rgb theme (:color spec)))
    (keyword? spec) (get-in theme [:lines spec])
    :else (theme/resolve-color-rgb theme spec)))

(defn- inset-rule-quad [node colors theme scale]
  (when-let [r (:inset-rule colors)]
    (let [[x y w h] (:rect node)
          sw (theme/scale-px (or (:w r) 2) scale)
          col (theme/resolve-color-rgb theme (or (:color r) [:ink :accent]))
          rect (case (:side r)
                 :bottom [x (- (+ y h) sw) w sw]
                 :top    [x y w sw]
                 :left   [x y sw h]
                 :right  [(- (+ x w) sw) y sw h]
                 [x y w sw])]
      (when col
        [{:rect rect :clip (:clip node) :fill (theme/rgb->argb col) :border 0 :bw 0 :radius 0}]))))

(defn surface-quads
  "The ordered surface around a node's content, including its ancestor-clipped effects."
  [node colors theme ui scale viewport]
  (let [ir (:ir node) rect (:rect node) clip (:clip node)
        radius (theme/scale-px (:radius colors) scale)
        bw-raw (:border-w colors)
        bw (if (vector? bw-raw)
             (mapv #(theme/scale-px % scale) bw-raw)
             (if (pos? (or bw-raw 0)) (theme/scale-px bw-raw scale) (:bw node)))
        opacity (double (or (:opacity colors) 1.0))
        fill-alpha (int (+ 0.5 (* 255.0 opacity)))
        fill (if (:bg colors) (theme/rgb->argb (:bg colors) fill-alpha) 0)
        border (if (:border colors) (theme/rgb->argb (:border colors) fill-alpha) 0)
        depth-v (:depth ir)
        layers (reverse (cond
                          (vector? depth-v)
                          (mapv (fn [l]
                                  {:x (double (or (:x l) 0)) :y (double (or (:y l) 0))
                                   :blur (double (or (:blur l) 0)) :spread (double (or (:spread l) 0))
                                   :color (let [[r g b a] (theme/resolve-color-rgba theme (:color l))]
                                            [[(int (+ 0.5 (* 255 r))) (int (+ 0.5 (* 255 g))) (int (+ 0.5 (* 255 b)))] a])
                                   :inset? (boolean (:inset? l))})
                                depth-v)
                          (number? depth-v) (get (:shadows theme) depth-v [])
                          :else []))
        shadow (fn [layer] (shadow-quad node radius scale layer))
        mat (when (and (:material ir) (get ui :glass? true)) (material/resolve-material (:material ir)))
        paint-layers (:paint-layers colors)
        has-bw? (if (vector? bw) (some pos? bw) (pos? (or bw 0)))
        sp (when (:motion ir) (motion/resolve-spring (:motion ir)))]
    (vec (concat
      (when (:scrim ir)
        [{:rect viewport :clip viewport :fill (theme/rgba->argb (:scrim theme)) :border 0 :bw 0 :radius 0}])
      (map shadow (remove :inset? layers))
      (when (or (pos? fill) paint-layers (and has-bw? (pos? border)))
        [(cond-> {:rect rect :clip clip :fill fill :border border :bw (if (vector? bw) (apply max bw) bw)
                  :border-widths (when (vector? bw) bw)
                  :border-style (:border-style colors)
                  :opacity opacity
                  :radius radius}
           paint-layers (assoc :paint-layers paint-layers)
           (:clip-path colors) (assoc :clip-path (:clip-path colors))
           (:transform colors) (assoc :transform (:transform colors))
           (:key node) (assoc :id (:key node))
           (and sp (pos? (:stiffness sp))) (assoc :stiffness (:stiffness sp) :damping (:damping sp))
           mat (assoc :material (cond-> mat (:blur ui) (assoc :blur (:blur ui)))))])
      (for [[bounds spec] (layout/side-lines node (theme/scale-px 1 scale))
            :let [color (side-line-color theme colors spec)]
            :when color]
        {:rect bounds :clip clip :fill (theme/rgb->argb color fill-alpha) :border 0 :bw 0 :radius 0
         :border-style (when (map? spec) (:style spec))})
      (inset-rule-quad node colors theme scale)
      (map shadow (filter :inset? layers))
      (when (:focus-ring? ir) (ring-quads node radius (:ring theme) scale))))))

(defn- path-mesh-items
  "Compile a `[:path ...]` node into pure-Enchant triangulated `:mesh` items."
  [nd colors theme sc]
  (let [[rx ry rw rh] (:rect nd)
        clip (:clip nd)
        cmds (:d nd)
        [vx vy vw vh] (or (:viewbox nd) [0 0 (max 1 rw) (max 1 rh)])
        sx (/ (double (max 1 rw)) (double (max 1 vw)))
        sy (/ (double (max 1 rh)) (double (max 1 vh)))
        map-pt (fn [[px py]] [(+ rx (* (- (double px) (double vx)) sx))
                              (+ ry (* (- (double py) (double vy)) sy))])
        contours (geom/flatten-path cmds)
        opacity (double (or (:opacity colors) 1.0))
        fill-rgba (when (and (:fill nd) (not= :none (:fill nd)))
                    (let [[r g b a] (theme/resolve-color-rgba theme (:fill nd))]
                      [r g b (* a opacity)]))
        stroke-rgba (when (and (:stroke nd) (not= :none (:stroke nd)))
                      (let [[r g b a] (theme/resolve-color-rgba theme (:stroke nd))]
                        [r g b (* a opacity)]))
        sw (* sc (double (or (:stroke-w nd) 1.5)))]
    (vec
      (mapcat
        (fn [{:keys [points closed?]}]
          (let [mapped (mapv map-pt points)]
            (concat
              (when (and fill-rgba (>= (count mapped) 3))
                (let [mesh (geom/triangulate mapped)]
                  (when (seq (:indices mesh))
                    [{:mesh mesh :color fill-rgba :clip clip :rect (:rect nd) :opacity opacity
                      :transform (:transform colors)}])))
              (when (and stroke-rgba (>= (count mapped) 2))
                (let [mesh (geom/stroke-polyline mapped sw closed?)]
                  (when (seq (:indices mesh))
                    [{:mesh mesh :color stroke-rgba :clip clip :rect (:rect nd) :opacity opacity
                      :transform (:transform colors)}]))))))
        contours))))

(defn- compile-scene
  "Compile laid-out Hiccup nodes into the unified portable Scene IR."
  [nodes th ui-state dpi-scale]
  (let [sc         (max 1.0 (double (or dpi-scale 1.0)))
        isc        (max 1 (int (+ 0.5 sc)))
        clear-argb (theme/rgb->argb (get-in th [:surfaces :base]))
        fonts      (theme/font-specs (:system th))
        focus-k    (:focus ui-state)
        hover-k    (:hover ui-state)
        items      (atom [])
        quad! (fn [rect clip fill border bw radius]
                (swap! items conj {:rect rect :clip clip :fill fill :border border :bw bw :radius radius}))
        viewport   (:rect (first nodes))]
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
            opacity  (double (or (:opacity c) 1.0))
            fg-u32   (theme/rgb->argb (:fg c) (int (+ 0.5 (* 255.0 opacity))))
            fspec    (get fonts (or (:type ir) :body) ["sans" 14 21])
            gl-size  (* sc (nth fspec 1))
            scale    (* isc (layout/text-scale layout/gui-retro-metrics ir))
            lh       (:line-h nd)
            cw       (:char-w nd)]
        (swap! items into (surface-quads nd c th ui-state sc viewport))
        (cond
          (= kind :hr)
          (let [[rx ry rw _] rect
                lcol (theme/rgb->argb (or (:border c) (get-in th [:lines :subtle])))
                hh   (theme/scale-px 1 sc)]
            (quad! [rx ry rw hh] clip lcol 0 0 0))

          (= kind :image)
          (let [gpu-src (proto/image-source->gpu (:src nd))
                fit-res (geom/fit-uv-rect inner [(:w gpu-src) (:h gpu-src)] (:fit nd))]
            (swap! items conj {:image gpu-src
                               :rect (:rect fit-res)
                               :uv (:uv fit-res)
                               :radius (theme/scale-px (:radius c) sc)
                               :opacity opacity
                               :clip clip
                               :transform (:transform c)
                               :alt (:alt nd)}))

          (= kind :path)
          (swap! items into (path-mesh-items nd c th sc))

          (= kind :canvas)
          (swap! items conj {:canvas true
                             :rect inner
                             :clip iclip
                             :ops (:ops nd)
                             :shader (:shader nd)
                             :uniforms (:uniforms nd)
                             :textures (:textures nd)
                             :render-target (:render-target nd)
                             :camera (:camera nd)
                             :opacity opacity
                             :transform (:transform c)})

          (or (= kind :text) (= kind :leaf))
          (let [lines (or (:lines nd) [])
                y-off (quot (max 0 (- lh (* 8 scale))) 2)
                trk-px (font/parse-tracking-px (:letter-spacing c) gl-size)]
            (loop [i 0]
              (when (< i (count lines))
                (let [ln (nth lines i)
                      ty (+ iy (* i lh) y-off)]
                  (when-not (empty? ln)
                    (swap! items conj (cond-> {:x ix :y ty :text ln
                                               :argb fg-u32 :size gl-size :scale scale :clip iclip
                                               :font (nth fspec 0)
                                               :weight (if (:bold? c) :bold :normal)
                                               :italic? (:italic? c)
                                               :letter-spacing trk-px
                                               :opacity opacity}
                                        (:transform c) (assoc :transform (:transform c))))
                    (when-let [drects (font/decoration-rects (:text-decoration c) ix ty
                                                             (* (count ln) (max 4 cw)) gl-size nil)]
                      (doseq [[dx dy dw dh] drects]
                        (quad! [(int dx) (int dy) (max 1 (int dw)) (max 1 (int dh))] iclip fg-u32 0 0 0)))))
                (recur (inc i)))))

          (= kind :input)
          (let [r (first (:rows (ed/cell-viewport nd ui-state cw lh)))
                caret (:caret r) [a b] (:selection r)
                placeholder? (and (empty? (:value nd)) (not focused?))
                shown (if placeholder? (:placeholder nd) (:text r))
                color (fn [role] (theme/rgb->argb (get-in th [:editor role])))
                y-off (quot (max 0 (- lh (* 8 isc))) 2)]
            (when (< a b)
              (quad! [(+ ix (* a cw)) iy (* (- b a) cw) lh] iclip (color :selection) 0 0 0))
            (when (seq shown)
              (swap! items conj {:x ix :y (+ iy y-off) :text shown
                                 :argb (if placeholder? (color :placeholder) fg-u32)
                                 :size gl-size :scale isc :clip iclip :font (nth fspec 0)}))
            (when (some? caret)
              (quad! [(+ ix (* caret cw)) iy (theme/scale-px 2 sc) lh] iclip (color :caret) 0 0 0)))

          (= kind :textarea)
          (let [{:keys [gutter rows]} (ed/cell-viewport nd ui-state cw lh)
                text-x (+ ix (* gutter cw)) y-off (quot (max 0 (- lh (* 8 isc))) 2)
                color (fn [role] (theme/rgb->argb (get-in th [:editor role])))]
            (doseq [[i r] (map-indexed vector rows)]
              (let [py (+ iy (* i lh)) caret (:caret r) [a b] (:selection r)]
                (when (some? caret)
                  (quad! [ix py iw lh] iclip (color :active-line) 0 0 0))
                (when (< a b)
                  (quad! [(+ text-x (* a cw)) py (* (- b a) cw) lh] iclip (color :selection) 0 0 0))
                (swap! items conj {:x ix :y (+ py y-off) :text (:number r)
                                   :argb (color (if (some? caret) :active-gutter :gutter)) :size gl-size :scale isc :clip iclip :font "mono"}
                                  {:x text-x :y (+ py y-off) :text (:text r) :argb fg-u32 :size gl-size :scale isc :clip iclip :font "mono"})
                (when (some? caret)
                  (quad! [(+ text-x (* caret cw)) py (theme/scale-px 2 sc) lh] iclip (color :caret) 0 0 0)))))

          :else nil)))
    {:clear-argb clear-argb
     :items @items
     :cpu-quads (filterv #(and (:rect %) (not (:mesh %)) (not (:image %)) (not (:canvas %))) @items)
     :texts (filterv :text @items)}))

(defn build-scene
  ([nodes th ui] (build-scene nodes th ui 1.0))
  ([nodes th ui scale]
   (let [scene (compile-scene nodes th ui scale)
         items (:items scene)
         cut (count (take-while packable? items))]
     (assoc scene :quad-words (quad-words (subvec items 0 cut)) :cpu-tail (subvec items cut)))))

;; ── CPU Framebuffer Fallback Painter ────────────────────────────────────────

(defn- paint-item! [fb item]
  (let [[cx cy cw ch] (:clip item) [x y w h] (or (:rect item) [0 0 0 0])]
    (cond
      (:text item) (ec.gfx/draw-text-clipped fb (:x item) (:y item) (:text item) (:argb item) (:scale item) cx cy cw ch)

      (:mesh item)
      ;; Fallback CPU rasterization: draw mesh bounding edges cleanly via AA strokes
      (let [vs (:vertices (:mesh item))
            idxs (:indices (:mesh item))
            col (rgba-f->argb (:color item))]
        (doseq [[i0 i1 i2] (partition 3 idxs)]
          (let [p0 [(nth vs (* 2 i0)) (nth vs (inc (* 2 i0)))]
                p1 [(nth vs (* 2 i1)) (nth vs (inc (* 2 i1)))]
                p2 [(nth vs (* 2 i2)) (nth vs (inc (* 2 i2)))]]
            (try
              (ec.gfx/draw-stroke fb (first p0) (second p0) (first p1) (second p1) 1.0 col)
              (ec.gfx/draw-stroke fb (first p1) (second p1) (first p2) (second p2) 1.0 col)
              (ec.gfx/draw-stroke fb (first p2) (second p2) (first p0) (second p0) 1.0 col)
              (catch _ nil)))))

      (:image item)
      (when (and (pos? w) (pos? h))
        (ec.gfx/rounded-rect fb (int x) (int y) (int w) (int h) (or (:radius item) 0)
                             0xff222836 0xff3b465e 1 cx cy cw ch))

      (:canvas item)
      (when (and (pos? w) (pos? h))
        (ec.gfx/rounded-rect fb (int x) (int y) (int w) (int h) 0 0xff10141f 0 0 cx cy cw ch))

      (pos? (or (:blur item) 0))
      (ec.gfx/drop-shadow fb x y w h (:radius item) (:blur item)
                          (bit-and 255 (bit-shift-right (:fill item) 24)) cx cy cw ch (:fill item))

      (and (:material item) (= (:clip item) (:rect item)))
      (ec.gfx/shader fb :frosted-glass x y w h
                     {:blur (int (:blur (:material item))) :radius (:radius item)
                      :bg (bit-or (bit-shift-left (int (* 255 (:glass (:material item)))) 24)
                                  (bit-and (:fill item) 0xffffff))
                      :border (:border item)})

      (:paint-layers item)
      ;; CPU fallback for linear gradients & paint stacks: sample horizontal/vertical bands
      (let [pl (:paint-layers item)
            first-grad (cond
                         (and (vector? pl) (= :linear (first pl))) pl
                         (and (vector? pl) (= :stack (first pl)))
                         (first (filter #(and (vector? %) (= :linear (first %))) (subvec pl 1)))
                         :else nil)]
        (if (and first-grad (>= (count (nth first-grad 2 [])) 2) (pos? h))
          (let [stops (nth first-grad 2)
                c0 (second (first stops))
                c1 (second (peek stops))
                bands (min 16 (max 2 (quot h 4)))
                bh (max 1 (quot h bands))]
            (dotimes [bi bands]
              (let [t (/ (double bi) (double (max 1 (dec bands))))
                    mix-c (mapv (fn [a b] (+ (* (- 1.0 t) a) (* t b))) c0 c1)]
                (ec.gfx/rounded-rect fb x (+ y (* bi bh)) w (if (= bi (dec bands)) (- h (* bi bh)) bh)
                                     0 (rgba-f->argb mix-c) 0 0 cx cy cw ch))))
          (let [fallback-c (or (when (pos? (:fill item)) (:fill item))
                               (when (and (vector? pl) (= :solid (first pl))) (rgba-f->argb (second pl)))
                               0)]
            (when (pos? fallback-c)
              (ec.gfx/rounded-rect fb x y w h (:radius item) fallback-c (:border item) (:bw item) cx cy cw ch)))))

      :else (ec.gfx/rounded-rect fb x y w h (:radius item) (:fill item) (:border item) (:bw item) cx cy cw ch))))

(defn paint-items! [fb items] (doseq [item items] (paint-item! fb item)))
(defn paint-quads! [fb scene] (paint-items! fb (:cpu-quads scene)))
(defn paint-text! [fb scene] (paint-items! fb (:texts scene)))

;; ── Canonical 7-Op GPU Display List Emitter (`gl_ec.rs` / Vulkan) ──────────

(defn- transform->mat [tr]
  (cond
    (nil? tr) nil
    (and (vector? tr) (= 6 (count tr)) (every? number? tr)) tr
    (vector? tr) (geom/transform tr)
    :else nil))

(defn- wrap-layer [item ops]
  (let [mat (transform->mat (:transform item))
        opac (double (or (:opacity item) 1.0))
        rt (:render-target item)]
    (if (or mat (< opac 0.999) rt)
      (concat [(cond-> {:op :push-layer :opacity opac}
                 mat (assoc :matrix mat)
                 rt  (assoc :render-target rt))]
              ops
              [{:op :pop-layer}])
      ops)))

(defn- gl-quad-ops [item]
  (let [[x y w h] (:rect item)
        rgba (argb->rgba-f32 (:fill item))
        mat (:material item)
        pl (:paint-layers item)
        base-quad (cond-> (merge (select-keys mat [:glass :specular])
                                 {:op :rrect :x x :y y :w w :h h :radius (:radius item)
                                  :bg (if mat (assoc rgba 3 (:glass mat)) rgba)
                                  :border (argb->rgba-f32 (:border item))
                                  :border-w (:bw item)
                                  :border-style (or (:border-style item) :solid)})
                    (:border-widths item) (assoc :border-widths (:border-widths item))
                    (:id item) (assoc :id (:id item))
                    (:stiffness item) (assoc :stiffness (:stiffness item) :damping (:damping item))
                    (pos? (or (:blur item) 0)) (assoc :shadow-blur (:blur item))
                    (:clip-path item) (assoc :clip-path (:clip-path item)))
        ;; If node has a structured chamfer/polygon clip-path, also attach triangulated mesh
        clip-mesh (when-let [cp (:clip-path item)]
                    (when-let [m (proto/shape-value->mesh cp w h)]
                      (let [vs (:vertices m)
                            shifted (vec (mapcat (fn [[vx vy]] [(+ x vx) (+ y vy)]) (partition 2 vs)))]
                        {:op :mesh :vertices shifted :indices (:indices m) :color (:bg base-quad)})))
        ;; If node has structured paint-layers/gradient, compile to cached GLSL ES 3.00 shader op
        paint-op (when pl
                   (let [sh (cshader/compile-paint-glsl pl)]
                     {:op :shader :glsl (:glsl sh) :hash (:hash sh)
                      :rect [x y w h] :radius (:radius item)
                      :uniforms [(double w) (double h) 0.0 0.0]}))]
    (cond
      clip-mesh [clip-mesh]
      paint-op  [paint-op (when (pos? (:bw item)) (assoc base-quad :bg [0.0 0.0 0.0 0.0]))]
      :else     [base-quad])))

(defn- canvas-ops [item]
  (let [[x y w h] (:rect item)
        cam (:camera item)
        cam-mat (when cam
                  (let [z (double (or (:zoom cam) 1.0))
                        cx (double (or (:x cam) 0.0))
                        cy (double (or (:y cam) 0.0))]
                    [z 0.0 0.0 z (- (+ x (* 0.5 w)) (* cx z)) (- (+ y (* 0.5 h)) (* cy z))]))
        sh-op (when-let [sh (:shader item)]
                (let [compiled (if (string? sh) {:glsl sh} (cshader/compile-glsl-es300 sh))]
                  (cond-> {:op :shader :glsl (:glsl compiled) :rect [x y w h]}
                    (:uniforms item) (assoc :uniforms (:uniforms item))
                    (:textures item) (assoc :textures (:textures item)))))
        inner (vec (concat (when sh-op [sh-op]) (or (:ops item) [])))]
    (if (or cam-mat (:render-target item))
      (vec (concat [(cond-> {:op :push-layer :opacity (double (or (:opacity item) 1.0))}
                      cam-mat (assoc :matrix cam-mat)
                      (:render-target item) (assoc :render-target (:render-target item)))]
                   inner
                   [{:op :pop-layer}]))
      inner)))

(defn gl-display-list
  "Compile a scene into the canonical 7-op GPU Display List (`:clip`/`:unclip`,
   `:push-layer`/`:pop-layer`, `:rrect`, `:mesh`, `:image`, `:text`, `:shader`)."
  [scene]
  (let [ops (mapcat (fn [item]
                      (let [[x y w h] (or (:clip item) [0 0 0 0])
                            primitives
                            (cond
                              (:text item)
                              [{:op :text :x (:x item)
                                :y (+ (:y item) (/ (- (* 8 (:scale item)) (:size item)) 2))
                                :size (:size item)
                                :font (or (:font item) "sans")
                                :weight (or (:weight item) :normal)
                                :italic? (boolean (:italic? item))
                                :letter-spacing (double (or (:letter-spacing item) 0.0))
                                :color (argb->rgba-f32 (:argb item))
                                :text (:text item)}]

                              (:mesh item)
                              [{:op :mesh
                                :vertices (:vertices (:mesh item))
                                :indices (:indices (:mesh item))
                                :color (:color item)}]

                              (:image item)
                              (let [[rx ry rw rh] (:rect item)]
                                [(cond-> {:op :image
                                          :x rx :y ry :w rw :h rh
                                          :uv (or (:uv item) [0.0 0.0 1.0 1.0])
                                          :radius (double (or (:radius item) 0.0))
                                          :opacity (double (or (:opacity item) 1.0))
                                          :source (:image item)}
                                   (:textures (:image item)) (assoc :textures (:textures (:image item))))])

                              (:canvas item)
                              (canvas-ops item)

                              :else
                              (remove nil? (gl-quad-ops item)))
                            layered (wrap-layer item primitives)]
                        (concat [{:op :clip :x x :y y :w w :h h}] layered [{:op :unclip}])))
                    (or (:items scene) (concat (:cpu-quads scene) (:texts scene))))]
    {:ops (vec ops) :hits (:hits scene)}))

(defn project
  ([tree rect theme-id ui] (project tree rect theme-id ui (layout/gui-metrics-for :retro 1 theme-id)))
  ([tree rect theme-id ui metrics]
   (let [nodes (layout/layout-in tree rect (assoc metrics :interaction ui) (:scrolls ui) (:document-scroll ui))
         hits (keep (fn [nd]
                      (let [attrs (:attrs nd) action (:on-click attrs)
                            input? (contains? #{:input :textarea} (:kind nd))
                            [x y w h] (layout/intersect-rect (:rect nd) (:clip nd))]
                        (when (and (or action input?) (pos? w) (pos? h))
                          (cond-> {:x x :y y :w w :h h :key (:key nd)}
                            action (assoc :action action :on-tap action)
                            input? (assoc :input? true :multiline? (= :textarea (layout/field-kind nd)) :value (:value nd) :on-change (:on-input attrs)
                                          :on-submit (:on-keydown.enter attrs)))))) nodes)]
     (cond-> (assoc (compile-scene nodes (theme/get-theme theme-id (:color-mode ui)) ui 1.0) :hits (vec hits) :bounds (:rect (first nodes)))
       (:inspect? ui) (assoc :nodes nodes)))))

(defn gl-frame
  "Project any portable Loom / Hiccup tree into a unified 7-op GPU Display List and hit table."
  [tree width height theme-id ui]
  (let [measure-fn (fn [s sz]
                     (try (double (ec.gl/measure-text (str (or s "")) (double (or sz 15.0))))
                          (catch _ (* (count (str (or s ""))) (double (or sz 15.0)) 0.58))))
        metrics (assoc (layout/gui-metrics-for :modern 1 theme-id) :measure-text measure-fn)
        scene (project tree [0 0 width height] theme-id ui metrics)]
    (cond-> (gl-display-list scene)
      (:inspect? ui) (assoc :nodes (:nodes scene)))))
