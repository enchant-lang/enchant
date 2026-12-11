;; A measured Loom tree and its hit targets can be projected without a window.
(ns ec.ui.scene
  (:require [ec.ui.layout :as layout]
            [ec.ui.theme :as theme]
            [ec.ui.editor :as ed]
            [loom.gl :as gl]))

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

(defn- quad-words [quads]
  (let [words (atom [])]
    (doseq [q quads]
      (pack-quad! words (:rect q) (:clip q) (:fill q) (:border q) (:bw q) (:radius q)))
    @words))

(defn- sc-px [v sc]
  (if (zero? v) 0 (max 1 (int (+ 0.5 (* (double v) sc))))))

(defn- compile-scene
  "Compile laid-out Hiccup nodes into a Retro GPU quad + text scene."
  [nodes th ui-state dpi-scale]
   (let [sc         (max 1.0 (double (or dpi-scale 1.0)))
         isc        (max 1 (int (+ 0.5 sc)))
         clear-argb (theme/rgb->argb (get-in th [:surfaces :base]))
         focus-k    (:focus ui-state)
         hover-k    (:hover ui-state)
         cursors    (or (:cursors ui-state) {})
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
             bw         (if (or (pos? (:bw nd)) focused?) (sc-px (max 1 (:border-w c)) sc) 0)
             rad        (sc-px (:radius c) sc)
             fg-u32     (theme/rgb->argb (:fg c))
             scale      (* isc (layout/text-scale layout/gui-retro-metrics ir))
             lh         (:line-h nd)
             cw         (:char-w nd)]
         (when (or (pos? fill-u32) (and (pos? bw) (pos? border-u32)))
           (quad! rect clip fill-u32 border-u32 bw rad))
         (cond
           (= kind :hr)
           (let [[rx ry rw _] rect
                 lcol (theme/rgb->argb (or (:border c) (get-in th [:lines :subtle])))
                 hh   (sc-px 1 sc)]
             (quad! [rx ry rw hh] clip lcol 0 0 0))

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
                            (theme/rgb->argb (get-in th [:editor :placeholder]))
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
                     caret (theme/rgb->argb (get-in th [:editor :caret]))]
                 (quad! [cx-px iy cw-c lh] iclip caret 0 0 0))))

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
                                    :argb (color (if (some? caret) :active-gutter :gutter)) :scale isc :clip iclip}
                                   {:x text-x :y (+ py y-off) :text (:text r) :argb fg-u32 :scale isc :clip iclip})
                 (when (some? caret)
                   (quad! [(+ text-x (* caret cw)) py (sc-px 2 sc) lh] iclip (color :caret) 0 0 0)))))

           :else nil)))
     {:clear-argb clear-argb
      :cpu-quads  @cpu-quads
      :texts      @texts}))

(defn build-scene
  ([nodes th ui] (build-scene nodes th ui 1.0))
  ([nodes th ui scale]
   (let [scene (compile-scene nodes th ui scale)]
     (assoc scene :quad-words (quad-words (:cpu-quads scene))))))

(defn paint-quads! [fb scene]
  (doseq [q (:cpu-quads scene)]
    (let [[x y w h] (:rect q) [cx cy cw ch] (:clip q)]
      (ec.gfx/rounded-rect fb x y w h (:radius q) (:fill q) (:border q) (:bw q) cx cy cw ch))))

(defn paint-text! [fb scene]
  (doseq [t (:texts scene)]
    (let [[cx cy cw ch] (:clip t)]
      (ec.gfx/draw-text-clipped fb (:x t) (:y t) (:text t) (:argb t) (:scale t) cx cy cw ch))))

(defn project [tree rect theme-id ui]
  (let [nodes (layout/layout-in tree rect (layout/gui-metrics-for :retro 1 theme-id) (:scrolls ui) (:document-scroll ui))
        hits (keep (fn [nd]
                     (let [attrs (:attrs nd) action (:on-click attrs)
                           input? (contains? #{:input :textarea} (:kind nd))
                           [x y w h] (layout/intersect-rect (:rect nd) (:clip nd))]
                       (when (and (or action input?) (pos? w) (pos? h))
                         (cond-> {:x x :y y :w w :h h :key (:key nd)}
                           action (assoc :action action :on-tap action)
                           input? (assoc :input? true :value (:value nd) :on-change (:on-input attrs)
                                         :on-submit (:on-keydown.enter attrs)))))) nodes)]
    (assoc (compile-scene nodes (theme/get-theme theme-id) ui 1.0) :hits (vec hits) :bounds (:rect (first nodes)))))

(defn gl-display-list [scene]
  (let [clipped (fn [item op]
                  (let [[x y w h] (:clip item)]
                    [{:op :clip :x x :y y :w w :h h} op {:op :unclip}]))
        quads (mapcat (fn [q]
                        (let [[x y w h] (:rect q)]
                          (clipped q {:op :rrect :x x :y y :w w :h h :radius (:radius q)
                                      :bg (gl/argb->rgba-f32 (:fill q))
                                      :border (gl/argb->rgba-f32 (:border q)) :border-w (:bw q)})))
                      (:cpu-quads scene))
        texts (mapcat (fn [t]
                        (clipped t {:op :text :x (:x t) :y (:y t) :size (* 8 (:scale t))
                                    :color (gl/argb->rgba-f32 (:argb t)) :text (:text t)}))
                      (:texts scene))]
    {:ops (into (vec quads) texts) :hits (:hits scene)}))

(defn gl-frame [tree width height theme-id ui]
  (gl-display-list (project tree [0 0 width height] theme-id ui)))
