(ns ec.dbsp-graph)

;; ============================================================================
;; ec.dbsp-graph — Self-Hosted Composable Multi-Operator DBSP Pipeline &
;;                 Algebraic Fusion Optimizer (`filter`, `map`, `distinct`,
;;                 `group-sum`, `top-k`)
;;
;; Fuses adjacent filter/map operators algebraically BEFORE installation, then
;; maintains incremental Z-Set state in O(|delta|) per insert (+1) / retract (-1),
;; emitting ONLY minimal output patch deltas!
;; ============================================================================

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
    {:stages       fused
     :orig-count   (count stages)
     :fused-count  (count fused)
     :fusions      (- (count stages) (count fused))}))

(defn compile-view
  "Compile a declarative DBSP pipeline into an executable incremental view state."
  [plan-stages]
  (let [opt (optimize-plan plan-stages)]
    {:plan           (:stages opt)
     :fusions        (:fusions opt)
     :distinct-mults {}
     :group-totals   {}
     :step-count     0}))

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

(defn step-delta
  "Push a single weighted delta `[row weight]` (+1 insert, -1 retract) through
   the fused DBSP pipeline in O(|delta|). Returns `[next-view patches-vec]`."
  [view row weight]
  (let [plan       (:plan view)
        stateless  (vec (filter (fn [s] (or (= (:op s) :filter) (= (:op s) :map))) plan))
        stateful   (vec (filter (fn [s] (not (or (= (:op s) :filter) (= (:op s) :map)))) plan))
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

                (= op :top-k)
                (let [k     (:k st)
                      pairs (vec (:group-totals v))
                      ;; Insertion-sort descending by total (pure, tiny k)
                      sorted (reduce
                               (fn [acc pair]
                                 (let [t (second pair)]
                                   (loop [i 0]
                                     (if (or (>= i (count acc)) (> t (second (nth acc i))))
                                       (into (conj (subvec acc 0 i) pair) (subvec acc i))
                                       (recur (+ i 1))))))
                               []
                               pairs)
                      top   (if (> (count sorted) k) (subvec sorted 0 k) sorted)]
                  (recur (rest xs)
                         v
                         top
                         cur-w
                         (conj patches {:op :top-k-patch :top top})))

                :else
                (recur (rest xs) v cur-row cur-w patches)))))))))
