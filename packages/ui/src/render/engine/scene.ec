;; A measured Loom tree and its hit targets can be projected without a window.
(ns ^:native ui.render.engine.scene
  (:require [ui.render.engine.layout :as layout]
            [ui.style.theme :as theme]
            [ui.input.text :as ed]
            [ui.render.engine.gl :as gl]
            [ui.style.material :as material]))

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

(defn- packable? [q]
  ;; The packed Vulkan ABI has one rectangle. A clipped stroke or corner
  ;; needs its original shape and its scissor. Materials also sample the frame.
  (and (:rect q) (nil? (:blur q)) (nil? (:material q))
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
            quad {:rect rect :fill 0 :border (theme/rgba->argb (:color ring)) :bw stroke :radius radius}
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

(defn surface-quads
  "The ordered surface around a node's content, including its ancestor-clipped effects."
  [node colors theme ui scale viewport]
  (let [ir (:ir node) rect (:rect node) clip (:clip node)
        radius (theme/scale-px (:radius colors) scale) bw (:bw node)
        fill (theme/rgb->argb (:bg colors)) border (theme/rgb->argb (:border colors))
        layers (reverse (get (:shadows theme) (or (:depth ir) 0) []))
        shadow (fn [layer] (shadow-quad node radius scale layer))
        mat (when (and (:material ir) (get ui :glass? true)) (material/resolve-material (:material ir)))]
    (vec (concat
      (when (:scrim ir)
        [{:rect viewport :clip viewport :fill (theme/rgba->argb (:scrim theme)) :border 0 :bw 0 :radius 0}])
      (map shadow (remove :inset? layers))
      (when (or (pos? fill) (and (pos? bw) (pos? border)))
        [(cond-> {:rect rect :clip clip :fill fill :border border :bw bw :radius radius}
           mat (assoc :material (cond-> mat (:blur ui) (assoc :blur (:blur ui)))))])
      (for [[bounds role] (layout/side-lines node (theme/scale-px 1 scale))
            :let [color (if (= role :paint) (:border colors) (get-in theme [:lines role]))]
            :when color]
        {:rect bounds :clip clip :fill (theme/rgb->argb color) :border 0 :bw 0 :radius 0})
      (map shadow (filter :inset? layers))
      (when (:focus-ring? ir) (ring-quads node radius (:ring theme) scale))))))

(defn- compile-scene
  "Compile laid-out Hiccup nodes into a Retro GPU quad + text scene."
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
             fg-u32     (theme/rgb->argb (:fg c))
             gl-size    (* sc (nth (get fonts (or (:type ir) :body) ["sans" 14]) 1))
             scale      (* isc (layout/text-scale layout/gui-retro-metrics ir))
             lh         (:line-h nd)
             cw         (:char-w nd)]
         (swap! items into (surface-quads nd c th ui-state sc viewport))
         (cond
           (= kind :hr)
           (let [[rx ry rw _] rect
                 lcol (theme/rgb->argb (or (:border c) (get-in th [:lines :subtle])))
                 hh   (theme/scale-px 1 sc)]
             (quad! [rx ry rw hh] clip lcol 0 0 0))

           (or (= kind :text) (= kind :leaf))
           (let [lines (or (:lines nd) [])
                 y-off (quot (max 0 (- lh (* 8 scale))) 2)]
             (loop [i 0]
               (when (< i (count lines))
                 (let [ln (nth lines i)]
                   (when-not (empty? ln)
                     (swap! items conj {:x ix :y (+ iy (* i lh) y-off) :text ln
                                        :argb fg-u32 :size gl-size :scale scale :clip iclip})))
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
                                  :size gl-size :scale isc :clip iclip}))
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
                                    :argb (color (if (some? caret) :active-gutter :gutter)) :size gl-size :scale isc :clip iclip}
                                   {:x text-x :y (+ py y-off) :text (:text r) :argb fg-u32 :size gl-size :scale isc :clip iclip})
                 (when (some? caret)
                   (quad! [(+ text-x (* caret cw)) py (theme/scale-px 2 sc) lh] iclip (color :caret) 0 0 0)))))

           :else nil)))
     {:clear-argb clear-argb
      :items @items
      :cpu-quads (filterv :rect @items)
      :texts (filterv :text @items)}))

(defn build-scene
  ([nodes th ui] (build-scene nodes th ui 1.0))
  ([nodes th ui scale]
   (let [scene (compile-scene nodes th ui scale)
         items (:items scene)
         cut (count (take-while packable? items))]
     (assoc scene :quad-words (quad-words (subvec items 0 cut)) :cpu-tail (subvec items cut)))))

(defn- paint-item! [fb item]
  (let [[cx cy cw ch] (:clip item) [x y w h] (:rect item)]
    (cond
      (:text item) (ec.gfx/draw-text-clipped fb (:x item) (:y item) (:text item) (:argb item) (:scale item) cx cy cw ch)
      (pos? (or (:blur item) 0))
      (ec.gfx/drop-shadow fb x y w h (:radius item) (:blur item)
                          (bit-and 255 (bit-shift-right (:fill item) 24)) cx cy cw ch (:fill item))
      (and (:material item) (= (:clip item) (:rect item)))
      (ec.gfx/shader fb :frosted-glass x y w h
                     {:blur (int (:blur (:material item))) :radius (:radius item)
                      :bg (bit-or (bit-shift-left (int (* 255 (:glass (:material item)))) 24)
                                  (bit-and (:fill item) 0xffffff))
                      :border (:border item)})
      :else (ec.gfx/rounded-rect fb x y w h (:radius item) (:fill item) (:border item) (:bw item) cx cy cw ch))))

(defn paint-items! [fb items] (doseq [item items] (paint-item! fb item)))
(defn paint-quads! [fb scene] (paint-items! fb (:cpu-quads scene)))
(defn paint-text! [fb scene] (paint-items! fb (:texts scene)))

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

(defn- gl-quads [item]
  (let [[x y w h] (:rect item) rgba (gl/argb->rgba-f32 (:fill item)) mat (:material item)
        quad (merge (select-keys mat [:glass :specular])
               {:op :rrect :x x :y y :w w :h h :radius (:radius item)
                :bg (if mat (assoc rgba 3 (:glass mat)) rgba)
                :border (gl/argb->rgba-f32 (:border item)) :border-w (:bw item)})
        blur (:blur item)]
    (if (pos? (or blur 0))
      ;; Sample a soft edge with the rounded fills provided by the GL display list.
      (let [steps (min 8 (max 1 (int blur)))
            opacity (- 1 (ec.math/pow (- 1 (nth rgba 3)) (/ 1.0 steps)))]
        (mapv (fn [i]
                (let [r (* blur (- (/ (+ i 0.5) steps) 0.5))]
                  (assoc quad :x (- x r) :y (- y r) :w (+ w (* 2 r)) :h (+ h (* 2 r))
                              :radius (max 0 (+ (:radius item) r)) :bg (assoc rgba 3 opacity))))
              (reverse (range steps))))
      [quad])))

(defn gl-display-list [scene]
  (let [ops (mapcat (fn [item]
                      (let [[x y w h] (:clip item)
                            primitives (if (:text item)
                                         [{:op :text :x (:x item)
                                           :y (+ (:y item) (/ (- (* 8 (:scale item)) (:size item)) 2))
                                           :size (:size item) :color (gl/argb->rgba-f32 (:argb item)) :text (:text item)}]
                                         (gl-quads item))]
                        (concat [{:op :clip :x x :y y :w w :h h}] primitives [{:op :unclip}])))
                    (or (:items scene) (concat (:cpu-quads scene) (:texts scene))))]
    {:ops (vec ops) :hits (:hits scene)}))

(defn gl-frame [tree width height theme-id ui]
  (let [metrics (assoc (layout/gui-metrics-for :modern 1 theme-id) :measure-text gl/measure-text)
        scene (project tree [0 0 width height] theme-id ui metrics)]
    (cond-> (gl-display-list scene)
      (:inspect? ui) (assoc :nodes (:nodes scene)))))
