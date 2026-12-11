;; A measured Loom tree and its hit targets can be projected without a window.
(ns ^:native ec.ui.scene
  (:require [ec.ui.layout :as layout]
            [ec.ui.theme :as theme]
            [ec.ui.editor :as ed]
            [loom.gl :as gl]
            [loom.material :as material]))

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
  (and (nil? (:material q))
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

(defn- compile-scene
  "Compile laid-out Hiccup nodes into a Retro GPU quad + text scene."
  [nodes th ui-state dpi-scale]
   (let [sc         (max 1.0 (double (or dpi-scale 1.0)))
         isc        (max 1 (int (+ 0.5 sc)))
         clear-argb (theme/rgb->argb (get-in th [:surfaces :base]))
         fonts      (theme/font-specs (:id th))
         focus-k    (:focus ui-state)
         hover-k    (:hover ui-state)
         cpu-quads  (atom [])
         quad! (fn [rect clip fill border bw radius]
                 (swap! cpu-quads conj {:rect rect :clip clip :fill fill :border border :bw bw :radius radius}))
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
             bw         (:bw nd)
             rad        (theme/scale-px (:radius c) sc)
             fg-u32     (theme/rgb->argb (:fg c))
             gl-size    (* sc (nth (get fonts (or (:type ir) :body) ["sans" 14]) 1))
             scale      (* isc (layout/text-scale layout/gui-retro-metrics ir))
             lh         (:line-h nd)
             cw         (:char-w nd)]
         (when (or (pos? fill-u32) (and (pos? bw) (pos? border-u32)))
           (let [mat (when (and (:material ir) (get ui-state :glass? true))
                       (material/resolve-material (:material ir)))]
             (swap! cpu-quads conj
                    (cond-> {:rect rect :clip clip :fill fill-u32 :border border-u32 :bw bw :radius rad}
                      mat (assoc :material (cond-> mat (:blur ui-state) (assoc :blur (:blur ui-state))))))))
         (when (:focus-ring? ir)
           (swap! cpu-quads into (ring-quads nd rad (:ring th) sc)))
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
                   (when (not (empty? ln))
                     (swap! texts conj {:x ix :y (+ iy (* i lh) y-off) :text ln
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
               (swap! texts conj {:x ix :y (+ iy y-off) :text shown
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
                 (swap! texts conj {:x ix :y (+ py y-off) :text (:number r)
                                    :argb (color (if (some? caret) :active-gutter :gutter)) :size gl-size :scale isc :clip iclip}
                                   {:x text-x :y (+ py y-off) :text (:text r) :argb fg-u32 :size gl-size :scale isc :clip iclip})
                 (when (some? caret)
                   (quad! [(+ text-x (* caret cw)) py (theme/scale-px 2 sc) lh] iclip (color :caret) 0 0 0)))))

           :else nil)))
     {:clear-argb clear-argb
      :cpu-quads  @cpu-quads
      :texts      @texts}))

(defn build-scene
  ([nodes th ui] (build-scene nodes th ui 1.0))
  ([nodes th ui scale]
   (let [scene (compile-scene nodes th ui scale)
         quads (:cpu-quads scene)
         cut (count (take-while packable? quads))]
     (assoc scene :quad-words (quad-words (subvec quads 0 cut)) :cpu-tail (subvec quads cut)))))

(defn paint-quads! [fb scene]
  (doseq [q (:cpu-quads scene)]
    (let [[x y w h] (:rect q) [cx cy cw ch] (:clip q)]
      (if (and (:material q) (= (:clip q) (:rect q)))
        (ec.gfx/shader fb :frosted-glass x y w h
                       {:blur (int (:blur (:material q))) :radius (:radius q)
                        :bg (bit-or (bit-shift-left (int (* 255 (:glass (:material q)))) 24)
                                    (bit-and (:fill q) 0xffffff))
                        :border (:border q)})
        (ec.gfx/rounded-rect fb x y w h (:radius q) (:fill q) (:border q) (:bw q) cx cy cw ch)))))

(defn paint-text! [fb scene]
  (doseq [t (:texts scene)]
    (let [[cx cy cw ch] (:clip t)]
      (ec.gfx/draw-text-clipped fb (:x t) (:y t) (:text t) (:argb t) (:scale t) cx cy cw ch))))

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
     (cond-> (assoc (compile-scene nodes (theme/get-theme theme-id) ui 1.0) :hits (vec hits) :bounds (:rect (first nodes)))
       (:inspect? ui) (assoc :nodes nodes)))))

(defn gl-display-list [scene]
  (let [clipped (fn [item op]
                  (let [[x y w h] (:clip item)]
                    [{:op :clip :x x :y y :w w :h h} op {:op :unclip}]))
        quads (mapcat (fn [q]
                        (let [[x y w h] (:rect q)]
                          (clipped q (merge (select-keys (:material q) [:glass :specular]) {:op :rrect :x x :y y :w w :h h :radius (:radius q)
                                      :bg (let [rgba (gl/argb->rgba-f32 (:fill q))]
                                            (if-let [mat (:material q)] (assoc rgba 3 (:glass mat)) rgba))
                                      :border (gl/argb->rgba-f32 (:border q)) :border-w (:bw q)}))))
                      (:cpu-quads scene))
        texts (mapcat (fn [t]
                        (clipped t {:op :text :x (:x t) :y (+ (:y t) (/ (- (* 8 (:scale t)) (:size t)) 2)) :size (:size t)
                                    :color (gl/argb->rgba-f32 (:argb t)) :text (:text t)}))
                      (:texts scene))]
    {:ops (into (vec quads) texts) :hits (:hits scene)}))

(defn gl-frame [tree width height theme-id ui]
  (let [metrics (assoc (layout/gui-metrics-for :modern 1 theme-id) :measure-text gl/measure-text)
        scene (project tree [0 0 width height] theme-id ui metrics)]
    (cond-> (gl-display-list scene)
      (:inspect? ui) (assoc :nodes (:nodes scene)))))
