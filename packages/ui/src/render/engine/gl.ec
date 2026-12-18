;; packages/ui/src/render/engine/gl.ec — Unified Pure-Enchant OpenGL ES 3.0 Layout, Hit-Test & Display-List Compiler.
;;
;; Compiles pure-Enchant UI trees (`ui.components`, `ec.phone.parts`, `ecwm.shell`)
;; directly into `ec.gl/submit!` GPU display lists (Backdrop Shader -> Dual-Kawase
;; Frosted Glass Blur -> SDF Rounded Rectangles -> Native-DPI Text)
;; and returns pure-Enchant hit-test rectangles (`find-hit`, unified with `ecwm/shell.ec`).
;;
;; Runs IDENTICALLY on:
;;   • Android (`ANativeWindow` + `libenchant_android.so` `gl_ec.rs` — zero Jetpack Compose!)
;;   • Wayland / Linux `ecwm` (`wl_egl_window` / DRM GBM + `gl_ec.rs`)

(ns ui.render.engine.gl
  "OpenGL ES 3.0 UI layout, hit-test, and GPU display-list compiler (backdrop shader,
   Dual-Kawase frosted glass blur, SDF rounded rectangles, and native-DPI text)."
  (:require [clojure.string :as str]
            [ui.render.engine.scene :as scene]
            [ui.style.color :as paint]
            [ui.style.motion :as motion]
            [ui.style.material :as material]))

;; ── Color & Text Measurement Helpers ────────────────────────────────────────

(defn argb->rgba-f32
  "Convert a signed 32-bit ARGB int, `#RRGGBB`/`#AARRGGBB` hex string, or `[r g b a]`
   into `[r g b a]` floats in `0.0..1.0` for `ec.gl/submit!`."
  [c]
  (cond
    (nil? c) nil
    (vector? c) (if (>= (count c) 4)
                  [(double (nth c 0)) (double (nth c 1)) (double (nth c 2)) (double (nth c 3))]
                  nil)
    (string? c) (paint/hex->rgba-f32 c)
    (number? c)
    (let [u (if (< c 0) (+ c 4294967296) c)
          a (/ (mod (quot u 16777216) 256) 255.0)
          r (/ (mod (quot u 65536) 256) 255.0)
          g (/ (mod (quot u 256) 256) 255.0)
          b (/ (mod u 256) 255.0)]
      [r g b a])
    :else nil))

(defn measure-text [s size]
  (let [txt (str (or s ""))
        sz (double (or size 15.0))]
    (if (= txt "")
      0.0
      (try
        (double (ec.gl/measure-text txt sz))
        (catch _ (* (count txt) sz 0.58))))))

(defn- text-block-height [n-lines sz lh]
  (let [n (max 1 n-lines)
        single (* sz 1.18)]
    (if (= n 1)
      single
      (+ (* (dec n) sz lh) single))))

(defn wrap-lines
  "Word-wrap `text` to fit within `max-w` dp, honoring `max-lines` and explicit newlines."
  [text size max-w max-lines]
  (let [raw (str (or text ""))
        lim (or max-lines 99)
        mw (max 32.0 (double (or max-w 300.0)))]
    (if (or (= raw "") (<= lim 0))
      []
      (let [paras (str/split raw "\n")
            lines
            (reduce
              (fn [acc para]
                (if (>= (count acc) lim)
                  acc
                  (let [words (vec (remove #(= % "") (str/split (str/trim para) " ")))]
                    (if (empty? words)
                      (conj acc "")
                      (let [plines
                            (reduce
                              (fn [pacc w]
                                (if (empty? pacc)
                                  [w]
                                  (let [cur (peek pacc)
                                        cand (str cur " " w)]
                                    (if (<= (measure-text cand size) mw)
                                      (conj (pop pacc) cand)
                                      (conj pacc w)))))
                              []
                              words)]
                        (into acc plines))))))
              []
              paras)]
        (vec (take lim lines))))))

;; ── Intrinsic Sizing Pass (Pure Enchant) ────────────────────────────────────

(defn- p-num [p k def]
  (let [v (get p k)]
    (if (number? v) (double v) (double def))))

(defn- p-opt-num [p k]
  (let [v (get p k)]
    (when (number? v) (double v))))

(defn- pad-box [p]
  (let [u (p-num p :padding 0)]
    [(p-num p :padding_top u)
     (p-num p :padding_right u)
     (p-num p :padding_bottom u)
     (p-num p :padding_left u)]))

(defn- node-type [n]
  (let [t (:type n)]
    (if (keyword? t) (name t) (str (or t "column")))))

(defn- clamp-dim [val explicit-v min-v]
  (let [v1 (if explicit-v explicit-v val)]
    (if min-v (max v1 min-v) v1)))

(defn measure-node
  "Compute intrinsic `[w h]` in dp for `node` constrained to `avail-w`."
  [node avail-w]
  (if-not (map? node)
    [0.0 0.0]
    (let [t (node-type node)
          p (or (:props node) {})
          kids (vec (or (:children node) []))
          [pt pr pb pl] (pad-box p)
          exp-w (p-opt-num p :width)
          exp-h (p-opt-num p :height)
          min-w (p-opt-num p :min_width)
          min-h (p-opt-num p :min_height)
          box-avail-w (if exp-w (min avail-w exp-w) avail-w)
          inner-w (max 16.0 (- box-avail-w pl pr))
          gap (p-num p :gap (p-num p :spacing 0))]
      (cond
        (= t "gpu_view") [avail-w 0.0]

        (= t "spacer")
        (let [h (p-num p :height (p-num p :size 0))
              w (p-num p :width (p-num p :size 0))]
          [w h])

        (= t "divider") [box-avail-w (or exp-h 1.0)]

        (= t "text")
        (let [sz (p-num p :text_size 15)
              lh (p-num p :line_height 1.36)
              ml (get p :max_lines)
              txt (str (or (get p :text) ""))
              lines (wrap-lines txt sz inner-w ml)
              w (reduce max 0.0 (map #(measure-text % sz) lines))
              h (text-block-height (count lines) sz lh)]
          [(clamp-dim (min box-avail-w (+ w pl pr)) exp-w min-w)
           (clamp-dim (+ h pt pb) exp-h min-h)])

        (= t "text_field")
        [(clamp-dim box-avail-w exp-w min-w)
         (clamp-dim (+ 46.0 pt pb) exp-h min-h)]

        (= t "column")
        (let [ms (mapv #(measure-node % inner-w) kids)
              w-raw (if (get p :fill_width)
                      box-avail-w
                      (min box-avail-w (+ pl pr (reduce max 0.0 (map first ms)))))
              h-kids (reduce + 0.0 (map second ms))
              h-gaps (if (> (count kids) 1) (* gap (dec (count kids))) 0.0)]
          [(clamp-dim w-raw exp-w min-w)
           (clamp-dim (+ pt pb h-kids h-gaps) exp-h min-h)])

        (= t "row")
        (let [ms (mapv (fn [k]
                         (let [wt (p-num (:props k) :weight 0)]
                           (if (> wt 0.0) [0.0 (second (measure-node k inner-w))] (measure-node k inner-w))))
                       kids)
              w-kids (reduce + 0.0 (map first ms))
              w-gaps (if (> (count kids) 1) (* gap (dec (count kids))) 0.0)
              w-raw (if (get p :fill_width) box-avail-w (min box-avail-w (+ pl pr w-kids w-gaps)))
              h-raw (+ pt pb (reduce max 0.0 (map second ms)))]
          [(clamp-dim w-raw exp-w min-w)
           (clamp-dim h-raw exp-h min-h)])

        (= t "box")
        (let [ms (mapv #(measure-node % inner-w) kids)
              fw (and (nil? exp-w) (not= false (get p :fill_width)))
              w-raw (if fw box-avail-w (min box-avail-w (+ pl pr (reduce max 0.0 (map first ms)))))
              h-raw (+ pt pb (reduce max 0.0 (map second ms)))]
          [(clamp-dim w-raw exp-w min-w)
           (clamp-dim h-raw exp-h min-h)])

        (= t "scroll")
        [box-avail-w (or exp-h 200.0)]

        :else [box-avail-w 0.0]))))

;; ── Layout + Display-List Emitter ───────────────────────────────────────────

(defn- emit-bg-and-hits! [ops-atom hits-atom p x y w h]
  (let [mat (material/resolve-material (get p :material))
        sp  (motion/resolve-spring (or (get p :motion) (get p :spring)))
        id  (get p :id)
        bg  (argb->rgba-f32 (get p :background))
        bc  (argb->rgba-f32 (get p :border_color))
        bw  (p-num p :border_width (if mat (or (:border_width mat) 0.0) 0.0))
        cr  (p-num p :corner_radius (if mat (or (:corner_radius mat) 0.0) 0.0))]
    (when (or bg (and bc (> bw 0.0)))
      (let [bg-v (or bg [0.0 0.0 0.0 0.0])
            a (nth bg-v 3)
            glass? (and (> a 0.15) (< a 0.94))
            glass-v (if (contains? p :glass)
                      (p-num p :glass 0.0)
                      (if mat (double (or (:glass mat) 0.0)) (if glass? 0.85 0.0)))
            spec-v  (if (contains? p :specular)
                      (p-num p :specular 0.0)
                      (if mat (double (or (:specular mat) 0.0)) (if glass? 0.22 0.0)))]
        (swap! ops-atom conj
               (cond-> {:op :rrect :x x :y y :w w :h h :radius cr
                        :bg bg-v
                        :border (or bc [0.0 0.0 0.0 0.0])
                        :border-w bw
                        :glass glass-v
                        :specular spec-v}
                 id (assoc :id id
                           :stiffness (double (:stiffness sp))
                           :damping   (double (:damping sp))))))))
  (when (or (get p :on_tap) (get p :on_long_press))
    (swap! hits-atom conj
           {:x x :y y :w w :h h
            :on-tap (get p :on_tap)
            :on-long-press (get p :on_long_press)})))

(defn- emit-node! [ops-atom hits-atom scroll-y node x y w h]
  (when (map? node)
    (let [t (node-type node)
          p (or (:props node) {})
          kids (vec (or (:children node) []))
          [pt pr pb pl] (pad-box p)
          ix (+ x pl)
          iy (+ y pt)
          iw (max 0.0 (- w pl pr))
          ih (max 0.0 (- h pt pb))
          gap (p-num p :gap (p-num p :spacing 0))]
      (cond
        (= t "gpu_view")
        (do
          (swap! ops-atom conj {:op :shader :glsl (str (or (get p :shader) "")) :uniforms (get p :uniforms)})
          (swap! ops-atom conj {:op :blur :radius 2.8}))

        (= t "divider")
        (swap! ops-atom conj {:op :rrect :x x :y y :w w :h (max 0.5 (p-num p :height 0.75)) :radius 0.0
                              :bg (or (argb->rgba-f32 (get p :color)) [1.0 1.0 1.0 0.10])
                              :border [0.0 0.0 0.0 0.0] :border-w 0.0 :glass 0.0 :specular 0.0})

        (= t "text")
        (let [sz (p-num p :text_size 15)
              lh (p-num p :line_height 1.36)
              col (or (argb->rgba-f32 (get p :text_color)) [0.97 0.98 1.0 1.0])
              t-align (get p :text_align)
              lines (wrap-lines (get p :text) sz iw (get p :max_lines))
              step (* sz lh)]
          (emit-bg-and-hits! ops-atom hits-atom p x y w h)
          (let [sp (motion/resolve-spring (or (get p :motion) (get p :spring)))
                id (get p :id)]
            (doseq [[i ln] (map-indexed vector lines)]
              (let [lw (measure-text ln sz)
                    lx (cond
                         (= t-align :center) (+ ix (max 0.0 (/ (- iw lw) 2.0)))
                         (= t-align :right)  (+ ix (max 0.0 (- iw lw)))
                         :else ix)]
                (swap! ops-atom conj
                       (cond-> {:op :text :x lx :y (+ iy (* i step)) :size sz :weight (or (get p :font_weight) :normal) :color col :text ln}
                         id (assoc :id (str id ":" i)
                                   :stiffness (double (:stiffness sp))
                                   :damping   (double (:damping sp)))))))))

        (= t "text_field")
        (let [val-s (str (or (get p :value) ""))
              ph (str (or (get p :placeholder) ""))
              shown (if (= val-s "") ph val-s)
              sz (p-num p :text_size 15)
              col (or (argb->rgba-f32 (get p :text_color)) [0.97 0.98 1.0 1.0])
              tcol (if (= val-s "") [(nth col 0) (nth col 1) (nth col 2) 0.50] col)
              ty (+ iy (max 0.0 (/ (- ih (* sz 1.18)) 2.0)))]
          (emit-bg-and-hits! ops-atom hits-atom p x y w h)
          (swap! hits-atom conj {:x x :y y :w w :h h :input? true :value val-s :on-change (get p :on_change) :on-submit (get p :on_submit)})
          (swap! ops-atom conj {:op :text :x ix :y ty :size sz :weight :normal :color tcol :text shown}))

        (= t "box")
        (let [al (get p :align)
              center? (= al :center)
              vcenter? (or center? (= al :vcenter) (= false (get p :fill_width)))]
          (emit-bg-and-hits! ops-atom hits-atom p x y w h)
          (doseq [k kids]
            (if (or center? vcenter?)
              (let [[cw ch] (measure-node k iw)
                    use-w (if center? (min iw cw) iw)
                    use-h (min ih ch)
                    kx (if center? (+ ix (max 0.0 (/ (- iw use-w) 2.0))) ix)
                    ky (+ iy (max 0.0 (/ (- ih use-h) 2.0)))]
                (emit-node! ops-atom hits-atom scroll-y k kx ky use-w use-h))
              (emit-node! ops-atom hits-atom scroll-y k ix iy iw ih))))

        (= t "column")
        (do
          (emit-bg-and-hits! ops-atom hits-atom p x y w h)
          (let [n (count kids)
                total-gap (if (> n 1) (* gap (dec n)) 0.0)
                weights (mapv #(p-num (:props %) :weight 0) kids)
                sum-w (reduce + 0.0 weights)
                fixed-ms (mapv (fn [k wt] (if (> wt 0.0) [iw 0.0] (measure-node k iw))) kids weights)
                fixed-hs (mapv second fixed-ms)
                used-h (+ total-gap (reduce + 0.0 fixed-hs))
                rem-h (max 0.0 (- ih used-h))
                h-align (get p :align)]
            (loop [i 0 cy iy]
              (when (< i n)
                (let [k (nth kids i)
                      wt (nth weights i)
                      ch (if (> wt 0.0) (* rem-h (/ wt sum-w)) (nth fixed-hs i))
                      cw (if (or (= h-align :center) (= h-align :end))
                           (min iw (first (nth fixed-ms i)))
                           iw)
                      cx (cond
                           (= h-align :center) (+ ix (max 0.0 (/ (- iw cw) 2.0)))
                           (= h-align :end)    (+ ix (max 0.0 (- iw cw)))
                           :else ix)]
                  (emit-node! ops-atom hits-atom scroll-y k cx cy cw ch)
                  (recur (inc i) (+ cy ch gap)))))))

        (= t "row")
        (do
          (emit-bg-and-hits! ops-atom hits-atom p x y w h)
          (let [n (count kids)
                total-gap (if (> n 1) (* gap (dec n)) 0.0)
                weights (mapv #(p-num (:props %) :weight 0) kids)
                sum-w (reduce + 0.0 weights)
                fixed-ms (mapv (fn [k wt] (if (> wt 0.0) [0.0 0.0] (measure-node k iw))) kids weights)
                used-w (+ total-gap (reduce + 0.0 (map first fixed-ms)))
                rem-w (max 0.0 (- iw used-w))
                v-align (get p :align)
                justify (get p :justify)
                extra-gap (if (and (= justify :space-between) (= sum-w 0.0) (> n 1))
                            (/ rem-w (dec n))
                            0.0)
                start-x (cond
                          (and (= justify :center) (= sum-w 0.0)) (+ ix (/ rem-w 2.0))
                          (and (= justify :end) (= sum-w 0.0))    (+ ix rem-w)
                          :else ix)]
            (loop [i 0 cx start-x]
              (when (< i n)
                (let [k (nth kids i)
                      wt (nth weights i)
                      cw (if (> wt 0.0) (* rem-w (/ wt sum-w)) (first (nth fixed-ms i)))
                      ch (second (measure-node k cw))
                      use-h (min ih (max ch 1.0))
                      cy (cond
                           (= v-align :center) (+ iy (max 0.0 (/ (- ih use-h) 2.0)))
                           (= v-align :bottom) (+ iy (max 0.0 (- ih use-h)))
                           :else iy)]
                  (emit-node! ops-atom hits-atom scroll-y k cx cy cw use-h)
                  (recur (inc i) (+ cx cw gap extra-gap)))))))

        (= t "scroll")
        (do
          (swap! ops-atom conj {:op :clip :x x :y y :w w :h h})
          (let [sy (double (or scroll-y 0.0))]
            (loop [i 0 cy (- iy sy)]
              (when (< i (count kids))
                (let [k (nth kids i)
                      ch (second (measure-node k iw))]
                  (emit-node! ops-atom hits-atom 0.0 k ix cy iw ch)
                  (recur (inc i) (+ cy ch gap))))))
          (swap! ops-atom conj {:op :unclip}))

        :else nil))))

(defn legacy-node->hiccup
  "Adapt a legacy `{:type :column :props ... :children [...]}` Android/GL tree
   into canonical portable Hiccup so both paths share one layout + Display List IR."
  [node]
  (if-not (map? node)
    node
    (let [t (node-type node)
          p (or (:props node) {})
          kids (mapv legacy-node->hiccup (or (:children node) []))
          base-attrs (cond-> {}
                       (:id p) (assoc :key (:id p))
                       (:width p) (assoc :w (:width p))
                       (:height p) (assoc :h (:height p))
                       (:padding p) (assoc :pad (:padding p))
                       (or (:gap p) (:spacing p)) (assoc :gap (or (:gap p) (:spacing p)))
                       (:background p) (assoc :surface (argb->rgba-f32 (:background p)))
                       (:border_color p) (assoc :border (argb->rgba-f32 (:border_color p)))
                       (:border_width p) (assoc :border-w (:border_width p))
                       (:corner_radius p) (assoc :radius (:corner_radius p))
                       (:material p) (assoc :material (:material p))
                       (or (:motion p) (:spring p)) (assoc :motion (or (:motion p) (:spring p)))
                       (:opacity p) (assoc :opacity (:opacity p))
                       (:transform p) (assoc :transform (:transform p))
                       (:on_tap p) (assoc :on-click (:on_tap p)))]
      (case t
        "column" (into [:stack base-attrs] kids)
        "row"    (into [:row base-attrs] kids)
        "box"    (into [:box base-attrs] kids)
        "scroll" (into [:scroll base-attrs] kids)
        "divider" [:hr base-attrs]
        "text"   [:text (cond-> base-attrs
                          (:text_color p) (assoc :ink (argb->rgba-f32 (:text_color p))))
                  (str (or (:text p) ""))]
        "text_field" [:input (assoc base-attrs :value (str (or (:value p) "")) :placeholder (str (or (:placeholder p) "")))]
        "gpu_view" [:canvas (assoc base-attrs :shader (str (or (:shader p) "")) :uniforms (:uniforms p))]
        (into [:box base-attrs] kids)))))

;; ── Public API: compile, find-hit, render! ──────────────────────────────────

(defn compile-tree
  "Lay out `tree` (either portable Hiccup vector or legacy `{:type ...}` map) into
   viewport `[vw vh]` (dp) with optional `scroll-y`. Returns `{:ops [...] :hits [...]}`."
  ([tree vw vh] (compile-tree tree vw vh 0.0))
  ([tree vw vh scroll-y]
   (if (vector? tree)
     (scene/gl-frame tree (int vw) (int vh) :loom {:document-scroll (int (or scroll-y 0))})
     (let [ops (atom [])
           hits (atom [])]
       (emit-node! ops hits scroll-y tree 0.0 0.0 (double vw) (double vh))
       {:ops @ops :hits @hits}))))

(defn find-hit
  "Pure-Enchant hit-test (unified with `ecwm/shell.ec`): topmost hit at `(px, py)`."
  [hits px py]
  (first
    (filter (fn [r]
              (and (>= px (:x r)) (< px (+ (:x r) (:w r)))
                   (>= py (:y r)) (< py (+ (:y r) (:h r)))))
            (reverse hits))))

(defn submit!
  "Submit a compiled display list. Compilation and submission are separately observable."
  [scene]
  (assoc scene :submitted (ec.gl/submit! (:ops scene))))

(defn render!
  "Compile `tree` for `[vw vh]` and submit the display list straight to `gl_ec.rs`."
  ([tree vw vh] (render! tree vw vh 0.0))
  ([tree vw vh scroll-y]
   (submit! (compile-tree tree vw vh scroll-y))))
