(ns ec.data.views)

;; ============================================================================
;; ec.data.views — Unified Pure-Enchant DBSP Incremental Z-Set Engine
;;
;; 100% pure Enchant (0 lines of Rust). Runs identically on Native Servers AND
;; inside `enchant-browser.wasm`! Consolidates algebraic operator fusion
;; (`:filter`, `:map`, `:distinct`, `:group-sum`, `:count`, `:top-k`, `:join`)
;; with signed Z-set weights (+1 insert, -1 retract) and O(|delta|) patches.
;; ============================================================================

(defn zset-add
  "Add `weight` to key `k` in Z-Set map `z`, pruning zero weights automatically."
  [z k weight]
  (let [nv (+ (get z k 0) weight)]
    (if (= nv 0) (dissoc z k) (assoc z k nv))))

;; ── 1. Algebraic Plan Fusion Optimizer ──────────────────────────────────────

(defn optimize-plan
  "Algebraically fuse adjacent `:filter`+`:filter` and `:map`+`:map` stages
   into single zero-overhead composite operators."
  [stages]
  (let [fused (reduce
                (fn [acc st]
                  (if (empty? acc)
                    [st]
                    (let [prev (nth acc (- (count acc) 1))]
                      (cond
                        (and (= (:op prev) :filter) (= (:op st) :filter))
                        (let [p1 (:pred prev)
                              p2 (:pred st)]
                          (conj (subvec acc 0 (- (count acc) 1))
                                {:op :filter :fused? true :pred (fn [row] (and (p1 row) (p2 row)))}))

                        (and (= (:op prev) :map) (= (:op st) :map))
                        (let [f1 (:fn prev)
                              f2 (:fn st)]
                          (conj (subvec acc 0 (- (count acc) 1))
                                {:op :map :fused? true :fn (fn [row] (f2 (f1 row)))}))

                        :else
                        (conj acc st)))))
                []
                stages)]
    {:stages      fused
     :orig-count  (count stages)
     :fused-count (count fused)
     :fusions     (- (count stages) (count fused))}))

(defn compile-view
  "Compile a declarative DBSP pipeline into an executable incremental view state."
  [plan-stages]
  (let [opt (optimize-plan plan-stages)]
    {:__dbsp-view?   true
     :plan           (:stages opt)
     :fusions        (:fusions opt)
     :distinct-mults {}
     :group-totals   {}
     :group-counts   {}
     :join-right     {}
     :step-count     0}))

(defn set-join-right
  "Update a right-side lookup key->val in an incremental bilinear `:join` view."
  [view k v]
  (assoc-in view [:join-right k] v))

(defn- apply-stateless-stages [stages row weight]
  (loop [xs  stages
         cur row]
    (if (empty? xs)
      [cur weight]
      (let [st (first xs)]
        (cond
          (= (:op st) :filter)
          (if ((:pred st) cur)
            (recur (rest xs) cur)
            nil)

          (= (:op st) :map)
          (recur (rest xs) ((:fn st) cur))

          :else
          [cur weight])))))

(defn step-pipeline
  "Push a single weighted delta `[row weight]` (+1 insert, -1 retract) through
   the fused DBSP pipeline in O(|delta|). Returns `[next-view patches-vec]`."
  [view row weight]
  (let [plan        (:plan view)
        stateless   (vec (filter (fn [s] (or (= (:op s) :filter) (= (:op s) :map))) plan))
        stateful    (vec (filter (fn [s] (not (or (= (:op s) :filter) (= (:op s) :map)))) plan))
        transformed (apply-stateless-stages stateless row weight)]
    (if (nil? transformed)
      [(assoc view :step-count (+ (:step-count view) 1)) []]
      (let [trow (first transformed)
            tw   (second transformed)]
        (loop [xs      stateful
               v       (assoc view :step-count (+ (:step-count view) 1))
               cur-row trow
               cur-w   tw
               patches []]
          (if (or (empty? xs) (= cur-w 0))
            [v patches]
            (let [st (first xs)
                  op (:op st)]
              (cond
                (= op :join)
                (let [jk    ((:key-fn st) cur-row)
                      rval  (get (:join-right v) jk)]
                  (if (nil? rval)
                    [v patches]
                    (let [merged ((:merge-fn st) cur-row rval)]
                      (recur (rest xs) v merged cur-w patches))))

                (= op :distinct)
                (let [k      (if (:key-fn st) ((:key-fn st) cur-row) cur-row)
                      old-m  (or (get (:distinct-mults v) k) 0)
                      new-m  (+ old-m cur-w)
                      out-w  (cond
                               (and (<= old-m 0) (> new-m 0))  1
                               (and (> old-m 0)  (<= new-m 0)) -1
                               :else 0)
                      m2     (if (= new-m 0)
                               (dissoc (:distinct-mults v) k)
                               (assoc (:distinct-mults v) k new-m))]
                  (recur (rest xs)
                         (assoc v :distinct-mults m2)
                         cur-row
                         out-w
                         (if (= out-w 0)
                           patches
                           (conj patches {:op :distinct-delta :key k :weight out-w}))))

                (= op :group-sum)
                (let [gk     ((:group-fn st) cur-row)
                      val    ((:val-fn st) cur-row)
                      delta  (* val cur-w)
                      old-t  (or (get (:group-totals v) gk) 0)
                      new-t  (+ old-t delta)
                      totals (if (= new-t 0)
                               (dissoc (:group-totals v) gk)
                               (assoc (:group-totals v) gk new-t))]
                  (recur (rest xs)
                         (assoc v :group-totals totals)
                         {:group gk :total new-t}
                         cur-w
                         (conj patches {:op :group-sum-patch :group gk :delta delta :total new-t})))

                (= op :count)
                (let [gk     ((:group-fn st) cur-row)
                      old-c  (or (get (:group-counts v) gk) 0)
                      new-c  (+ old-c cur-w)
                      counts (if (= new-c 0)
                               (dissoc (:group-counts v) gk)
                               (assoc (:group-counts v) gk new-c))]
                  (recur (rest xs)
                         (assoc v :group-counts counts)
                         {:group gk :count new-c}
                         cur-w
                         (conj patches {:op :count-patch :group gk :count new-c})))

                (= op :top-k)
                (let [k      (:k st)
                      pairs  (vec (:group-totals v))
                      sorted (reduce
                               (fn [acc pair]
                                 (let [t (second pair)]
                                   (loop [i 0]
                                     (if (or (>= i (count acc)) (> t (second (nth acc i))))
                                       (into (conj (subvec acc 0 i) pair) (subvec acc i))
                                       (recur (+ i 1))))))
                               []
                               pairs)
                      top    (if (> (count sorted) k) (subvec sorted 0 k) sorted)]
                  (recur (rest xs)
                         v
                         top
                         cur-w
                         (conj patches {:op :top-k-patch :top top})))

                :else
                (recur (rest xs) v cur-row cur-w patches)))))))))

(defn step-batch
  "Apply a sequence of `[row weight]` pairs through `view`, returning `[next-view all-patches]`."
  [view deltas]
  (reduce (fn [[v acc] [row w]]
            (let [[v2 ps] (step-pipeline v row w)]
              [v2 (into acc ps)]))
          [view []]
          deltas))

;; ── 2. Legacy Simple Group-Sum Helpers (100% Backwards Compatible) ──────────

(defn init-group-sum
  "Build an initial joined group-sum view from `rows` (`[row-id join-key val]`)
   and `key->group` map."
  [rows key->group]
  (let [totals (reduce (fn [acc [_ k v]]
                         (let [g (get key->group k)]
                           (if (nil? g)
                             acc
                             (assoc acc g (+ (get acc g 0) v)))))
                       {}
                       rows)]
    {:key->group key->group :totals totals}))

(defn step-delta
  "Unified `step-delta`:
     - When `state` is a compiled DBSP pipeline (`:__dbsp-view?`), runs `step-pipeline`
       with `(step-delta view row weight)` -> `[next-view patches]`.
     - Otherwise runs legacy `(step-delta state delta render-fn)`."
  [state arg2 arg3]
  (if (:__dbsp-view? state)
    (step-pipeline state arg2 arg3)
    (let [g       (get (:key->group state) (:key arg2))
          old-t   (get (:totals state) g 0)
          new-t   (+ old-t (* (:val arg2) (:weight arg2)))
          next-st (assoc-in state [:totals g] new-t)]
      {:state next-st
       :group g
       :total new-t
       :patch (when arg3 (arg3 g new-t))})))

(defn dbsp-patch
  "Build a minimal `live.app`-ready DOM patch frame from a native `ec.data.views/delta!`
   result, tagged with view & provenance metadata for O(|delta|) WebSocket push."
  [view-name delta-result provenance]
  (when delta-result
    {:op         :dbsp/patch
     :view       view-name
     :group      (:group delta-result)
     :delta      (:delta delta-result)
     :total      (:total delta-result)
     :provenance provenance}))
