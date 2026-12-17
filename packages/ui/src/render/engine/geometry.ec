(ns ui.render.engine.geometry
  "Canonical 2D affine transforms, structured vector paths, chamfered polygons,
   pure-Enchant ear-clipping triangulation, and image UV fit math.

   Delegates core affine matrix and path validation to `scene.geometry` so UI,
   Scene, and HD-2D game renderers share one pure-Enchant geometry owner."
  (:require [clojure.string :as str]
            [scene.geometry :as sg]))

;; ── Affine 2D Transforms (shared with `scene.geometry`) ─────────────────────

(def identity sg/identity)
(def multiply sg/multiply)
(def point sg/point)
(def translate sg/translate)
(def rotate sg/rotate)
(def bounds sg/bounds)
(def union sg/union)
(def path-data sg/path-data)

(defn scale
  "2D scale matrix `[sx 0 0 sy 0 0]`."
  ([s] [s 0.0 0.0 s 0.0 0.0])
  ([sx sy] [sx 0.0 0.0 sy 0.0 0.0]))

(defn transform
  "Compose a sequence of `[:translate [x y]]`, `[:rotate deg]`, `[:scale sx sy]`
   (or `[:scale [sx sy]]` / `[:scale s]`) ops into a 2x3 affine matrix `[a b c d tx ty]`."
  [ops]
  (let [norm (mapv (fn [op]
                     (let [k (first op)]
                       (cond
                         (and (= k :translate) (= 3 (count op))) [:translate [(nth op 1) (nth op 2)]]
                         (and (= k :scale) (= 3 (count op))) [:scale [(nth op 1) (nth op 2)]]
                         (and (= k :scale) (number? (second op))) [:scale [(second op) (second op)]]
                         :else op)))
                   ops)]
    (sg/transform norm)))

(defn invert
  "Invert a 2x3 affine matrix `[a b c d tx ty]`, or return `nil` if singular.
   Used to map pointer coordinates into transformed node space for hit-testing."
  [[a b c d tx ty]]
  (let [det (- (* (double a) (double d)) (* (double b) (double c)))]
    (when (> (abs det) 1.0e-9)
      (let [inv (/ 1.0 det)
            ia (* d inv)
            ib (* (- b) inv)
            ic (* (- c) inv)
            id (* a inv)]
        [ia ib ic id
         (- (+ (* ia tx) (* ic ty)))
         (- (+ (* ib tx) (* id ty)))]))))

(defn css-transform
  "Compile a transform spec (op vector or 2x3 matrix) into a CSS `transform` value."
  [spec]
  (cond
    (nil? spec) nil
    (string? spec) spec
    (and (vector? spec) (= 6 (count spec)) (every? number? spec))
    (sg/svg-transform spec)
    (vector? spec)
    (str/join " "
      (map (fn [op]
             (let [k (first op)]
               (case k
                 :translate (let [[x y] (if (vector? (second op)) (second op) [(nth op 1 0) (nth op 2 0)])]
                              (str "translate(" x "px," y "px)"))
                 :translate-x (str "translateX(" (second op) "px)")
                 :translate-y (str "translateY(" (second op) "px)")
                 :scale (let [[sx sy] (cond (vector? (second op)) (second op)
                                            (= 3 (count op)) [(nth op 1) (nth op 2)]
                                            :else [(second op) (second op)])]
                          (if (= sx sy) (str "scale(" sx ")") (str "scale(" sx "," sy ")")))
                 :rotate (str "rotate(" (second op) "deg)")
                 "")))
           spec))
    :else nil))

;; ── Chamfered Octagons & Polygons ───────────────────────────────────────────

(defn chamfer-polygon
  "Return the 8 vertices of a chamfered rectangle `[w h]` with corner bevel `cut`
   (e.g. `:reactor` instrument-panel buttons)."
  [w h cut]
  (let [w (double w) h (double h)
        c (max 0.0 (min (double cut) (* 0.5 (min w h))))]
    [[c 0.0] [(- w c) 0.0] [w c] [w (- h c)]
     [(- w c) h] [c h] [0.0 (- h c)] [0.0 c]]))

(defn chamfer-css-clip
  "CSS `clip-path: polygon(...)` matching `chamfer-polygon`."
  [cut]
  (let [c (str cut "px")]
    (str "polygon(" c " 0,100% 0,100% calc(100% - " c "),calc(100% - " c ") 100%,0 100%,0 " c ")")))

(defn polygon-css-clip
  "Compile normalized or pixel polygon points `[[x y] ...]` to CSS `polygon(...)`."
  [pts]
  (str "polygon("
       (str/join ","
         (map (fn [[x y]]
                (let [fmt (fn [v] (if (string? v) v (str v "px")))]
                  (str (fmt x) " " (fmt y))))
              pts))
       ")"))

;; ── Curve Flattening (Quadratic & Cubic Beziers) ────────────────────────────

(defn- eval-quad [[x0 y0] [x1 y1] [x2 y2] t]
  (let [u (- 1.0 t)]
    [(+ (* u u x0) (* 2.0 u t x1) (* t t x2))
     (+ (* u u y0) (* 2.0 u t y1) (* t t y2))]))

(defn- eval-cubic [[x0 y0] [x1 y1] [x2 y2] [x3 y3] t]
  (let [u (- 1.0 t) u2 (* u u) t2 (* t t)]
    [(+ (* u2 u x0) (* 3.0 u2 t x1) (* 3.0 u t2 x2) (* t2 t x3))
     (+ (* u2 u y0) (* 3.0 u2 t y1) (* 3.0 u t2 y2) (* t2 t y3))]))

(defn flatten-path
  "Flatten structured path commands (`[[\"M\" x y] [\"L\" x y] [\"Q\" ...] [\"C\" ...] [\"Z\"]]`)
   into a vector of contours `{:points [[x y] ...] :closed? bool}`."
  ([commands] (flatten-path commands 10))
  ([commands steps]
   (let [steps (max 2 (int steps))]
     (loop [cmds commands cur [0.0 0.0] start [0.0 0.0] pts [] out []]
       (if (empty? cmds)
         (if (seq pts) (conj out {:points pts :closed? false}) out)
         (let [cmd (first cmds)
               op  (first cmd)
               op-s (if (keyword? op) (str/upper-case (name op)) (str op))
               rest-cmds (rest cmds)]
           (case op-s
             "M"
             (let [p [(double (nth cmd 1)) (double (nth cmd 2))]
                   out' (if (seq pts) (conj out {:points pts :closed? false}) out)]
               (recur rest-cmds p p [p] out'))

             "L"
             (let [p [(double (nth cmd 1)) (double (nth cmd 2))]]
               (recur rest-cmds p start (conj pts p) out))

             "Q"
             (let [cp [(double (nth cmd 1)) (double (nth cmd 2))]
                   ep [(double (nth cmd 3)) (double (nth cmd 4))]
                   seg (mapv #(eval-quad cur cp ep (/ (double %) (double steps))) (range 1 (inc steps)))]
               (recur rest-cmds ep start (into pts seg) out))

             "C"
             (let [c1 [(double (nth cmd 1)) (double (nth cmd 2))]
                   c2 [(double (nth cmd 3)) (double (nth cmd 4))]
                   ep [(double (nth cmd 5)) (double (nth cmd 6))]
                   seg (mapv #(eval-cubic cur c1 c2 ep (/ (double %) (double steps))) (range 1 (inc steps)))]
               (recur rest-cmds ep start (into pts seg) out))

             "Z"
             (recur rest-cmds start start []
                    (if (seq pts) (conj out {:points pts :closed? true}) out))

             (recur rest-cmds cur start pts out))))))))

;; ── Pure-Enchant Ear-Clipping Polygon Triangulation ─────────────────────────

(defn- cross2 [[ax ay] [bx by] [cx cy]]
  (- (* (- bx ax) (- cy ay)) (* (- by ay) (- cx ax))))

(defn- signed-area [pts]
  (let [n (count pts)]
    (if (< n 3) 0.0
      (* 0.5 (reduce (fn [acc i]
                       (let [[x0 y0] (nth pts i)
                             [x1 y1] (nth pts (mod (inc i) n))]
                         (+ acc (- (* x0 y1) (* x1 y0)))))
                     0.0 (range n))))))

(defn- point-in-tri? [p a b c]
  (let [c1 (cross2 a b p)
        c2 (cross2 b c p)
        c3 (cross2 c a p)]
    (and (>= c1 -1.0e-6) (>= c2 -1.0e-6) (>= c3 -1.0e-6))))

(defn triangulate
  "Triangulate a simple 2D polygon `[[x y] ...]` via pure-Enchant ear clipping.
   Returns `{:vertices [x0 y0 ...] :indices [i0 i1 i2 ...]}` ready for `GlOp::Mesh`."
  [raw-pts]
  (let [pts0 (vec (reduce (fn [acc p]
                            (if (and (seq acc)
                                     (< (abs (- (first (peek acc)) (first p))) 1.0e-5)
                                     (< (abs (- (second (peek acc)) (second p))) 1.0e-5))
                              acc
                              (conj acc [(double (first p)) (double (second p))])))
                          [] raw-pts))
        pts (if (and (> (count pts0) 2)
                     (< (abs (- (first (first pts0)) (first (peek pts0)))) 1.0e-5)
                     (< (abs (- (second (first pts0)) (second (peek pts0)))) 1.0e-5))
              (pop pts0)
              pts0)
        ;; Ensure CCW winding so positive cross product = convex ear
        pts (if (neg? (signed-area pts)) (vec (reverse pts)) pts)
        n   (count pts)
        flat-verts (vec (mapcat (fn [p] p) pts))]
    (if (< n 3)
      {:vertices flat-verts :indices []}
      (loop [idxs (vec (range n)) tris [] guard (* n n)]
        (let [m (count idxs)]
          (cond
            (< m 3) {:vertices flat-verts :indices tris}
            (= m 3) {:vertices flat-verts :indices (into tris idxs)}
            (<= guard 0) {:vertices flat-verts :indices tris}
            :else
            (let [ear-pos
                  (loop [k 0]
                    (if (>= k m)
                      nil
                      (let [pi (nth idxs (mod (dec (+ k m)) m))
                            ci (nth idxs k)
                            ni (nth idxs (mod (inc k) m))
                            a (nth pts pi) b (nth pts ci) c (nth pts ni)]
                        (if (and (> (cross2 a b c) 1.0e-7)
                                 (not (some (fn [j]
                                              (let [oi (nth idxs j)]
                                                (and (not= oi pi) (not= oi ci) (not= oi ni)
                                                     (point-in-tri? (nth pts oi) a b c))))
                                            (range m))))
                          k
                          (recur (inc k))))))]
              (if (nil? ear-pos)
                ;; Degenerate fallback: clip first triangle to guarantee termination
                (let [pi (nth idxs 0) ci (nth idxs 1) ni (nth idxs 2)]
                  (recur (into [pi] (subvec idxs 2)) (into tris [pi ci ni]) (dec guard)))
                (let [pi (nth idxs (mod (dec (+ ear-pos m)) m))
                      ci (nth idxs ear-pos)
                      ni (nth idxs (mod (inc ear-pos) m))
                      next-idxs (into (subvec idxs 0 ear-pos) (subvec idxs (inc ear-pos)))]
                  (recur next-idxs (into tris [pi ci ni]) (dec guard)))))))))))

(defn stroke-polyline
  "Expand a polyline `[[x y] ...]` with stroke width `width` into an indexed 2D triangle mesh."
  [pts width closed?]
  (let [n (count pts)
        hw (* 0.5 (max 0.5 (double width)))]
    (if (< n 2)
      {:vertices [] :indices []}
      (let [segs (concat (map (fn [i] [(nth pts i) (nth pts (inc i))]) (range (dec n)))
                         (when closed? [[(peek pts) (first pts)]]))]
        (reduce (fn [{:keys [vertices indices]} [[x0 y0] [x1 y1]]]
                  (let [dx (- (double x1) (double x0))
                        dy (- (double y1) (double y0))
                        len (ec.math/sqrt (+ (* dx dx) (* dy dy)))]
                    (if (< len 1.0e-6)
                      {:vertices vertices :indices indices}
                      (let [nx (* (- (/ dy len)) hw)
                            ny (* (/ dx len) hw)
                            base (quot (count vertices) 2)]
                        {:vertices (into vertices [(+ x0 nx) (+ y0 ny)
                                                   (- x0 nx) (- y0 ny)
                                                   (- x1 nx) (- y1 ny)
                                                   (+ x1 nx) (+ y1 ny)])
                         :indices (into indices [base (+ base 1) (+ base 2)
                                                 base (+ base 2) (+ base 3)])}))))
                {:vertices [] :indices []}
                segs)))))

;; ── Image UV Fit Calculation (`:cover`, `:contain`, `:fill`) ────────────────

(defn fit-uv-rect
  "Compute `{:rect [dx dy dw dh] :uv [u0 v0 u1 v1]}` for fitting an image of
   intrinsic size `[img-w img-h]` into box `[bx by bw bh]` using `:cover`,
   `:contain`, or `:fill`."
  [[bx by bw bh] [img-w img-h] fit]
  (let [bx (double bx) by (double by) bw (max 1.0 (double bw)) bh (max 1.0 (double bh))
        iw (max 1.0 (double (or img-w bw))) ih (max 1.0 (double (or img-h bh)))
        box-ar (/ bw bh)
        img-ar (/ iw ih)]
    (case (or fit :cover)
      :fill
      {:rect [bx by bw bh] :uv [0.0 0.0 1.0 1.0]}

      :contain
      (if (> img-ar box-ar)
        (let [nh (/ bw img-ar)
              ny (+ by (* 0.5 (- bh nh)))]
          {:rect [bx ny bw nh] :uv [0.0 0.0 1.0 1.0]})
        (let [nw (* bh img-ar)
              nx (+ bx (* 0.5 (- bw nw)))]
          {:rect [nx by nw bh] :uv [0.0 0.0 1.0 1.0]}))

      ;; :cover (default)
      (if (> img-ar box-ar)
        (let [vis-u (/ box-ar img-ar)
              pad-u (* 0.5 (- 1.0 vis-u))]
          {:rect [bx by bw bh] :uv [pad-u 0.0 (- 1.0 pad-u) 1.0]})
        (let [vis-v (/ img-ar box-ar)
              pad-v (* 0.5 (- 1.0 vis-v))]
          {:rect [bx by bw bh] :uv [0.0 pad-v 1.0 (- 1.0 pad-v)]})))))
