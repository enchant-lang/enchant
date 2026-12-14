(ns datom.movable-test
  (:require [datom.change.dbsp.movable :as m] [datom.change.dbsp.totals :as t]
            [dev.verify.model :as model]))
(def s (m/start "join" 3))
(def b (m/batch s [[1 10 2] [2 1 1]] [[1 11 3]]))
(def one (m/advance s b))
(assert (= {[1 10 11] 6} (:delta one)))
(assert (empty? (:delta (m/advance one b))))
(defn rejects [f] (try (f) false (catch _ true)))
(assert (rejects #(m/advance s (assoc b 1 2))))
(assert (rejects #(m/advance s (m/batch s [[1 0 -1]] []))))
(assert (rejects #(m/advance s (m/batch s [] [[1 0 10001]]))))
(assert (rejects #(m/restore (:frame (m/checkpoint s)) "bad" 2)))
(assert (rejects #(m/promote one s)))
(let [v {:join one :totals (m/aggregate (t/start [1 2]) one :cpu)}
      slot (atom v)]
  (m/switch! slot v v)
  (assert (rejects #(m/switch! slot v v))))
(let [execute t/execute]
  (with-redefs [t/execute (fn [p target] (if (= :gpu target) (throw (ex-info "lost" {})) (execute p target)))]
    (let [res (m/aggregate (t/start [1 2]) one :gpu)]
      (assert (and (:fallback res) (= [6 0] (:totals res)))))))
;; Generate full bags independently. Diff fresh joins against published weights.
(defn bag [n k]
  (into {} (for [v (range 6) :let [w (mod (+ n (* v k)) 4)] :when (pos? w)] [v w])))
(defn edits [a b]
  (mapv (fn [v] [1 v (- (get b v 0) (get a v 0))]) (range 6)))
(loop [i 0 cur s l {} r {} prev {}]
  (when (< i 40)
    (let [nl (bag i 1) nr (bag (* i 3) 3)
          expected (into {} (for [[x w] nl [y u] nr] [[1 x y] (* w u)]))
          next (m/advance cur (m/batch cur (edits l nl) (edits r nr)))
          integrated (into {} (filter #(not (zero? (second %))) (merge-with + prev (:delta next))))
          c (m/checkpoint next)]
      (assert (= expected integrated (m/rows next)))
      (recur (inc i) (m/restore (:frame c) (:pin c) (inc (mod i 4))) nl nr expected))))

(let [ms (fn [] (ec.core.time/monotonic-time :millisecond))
      side (mapv (fn [i] [1 i 1]) (range 32))
      start (ms) hot (m/advance s (m/batch s side side))
      init (ms) after (m/advance hot (m/batch hot [[1 0 -1]] []))
      updated (ms) rebuilt (m/rows after) end (ms)]
  (assert (= [1024 32 992] (mapv count [(:delta hot) (:delta after) rebuilt])))
  (println "Skew, 1024 pairs / 32 removals, ms initial, delta, rebuild"
           (- init start) (- updated init) (- end updated)))

;; Limit the union, including overlap and keys unique to either input.
(let [side (fn [start n] (mapv (fn [i] [i 0 1]) (range start (+ start n))))
      left (side 0 24) right (side 8 24)
      result (m/advance s (m/batch s left right))]
  (assert (= 32 (:touched result)))
  (assert (= 16 (count (:delta result))))
  (doseq [[l r] [[left (side 9 24)] [(side 0 33) []] [[] (side 0 33)]]]
    (assert (= :fanout (try (m/advance s (m/batch s l r)) nil
                            (catch e (:kind (ex-data e))))))))

;; Equal counts can come from different appointments. A stale device
;; answer must not take ownership and break the next incremental batch.
(let [initial {:join (m/start "slots" 1) :totals (t/start [1 2])}
      v (m/advance-view initial (m/batch (:join initial) [[1 3 2]] [[1 5 3]]) :cpu)
      tail (m/batch (:join v) [] [[1 5 -3] [1 6 3]])
      active (m/advance-view v tail :cpu)
      checkpoint (m/freeze active)
      shadow (m/thaw (:frame checkpoint) (:pin checkpoint) 2)
      slot (atom active)
      stale (assoc shadow :totals (:totals v))]
  (assert (= [6 0] (get-in v [:totals :totals]) (get-in shadow [:totals :totals])))
  (doseq [bad [stale
               (assoc-in shadow [:totals :basis] 1)
               (assoc-in shadow [:totals :origin] ["other" :join])
               (assoc-in shadow [:totals :query] :other)
               (assoc-in shadow [:totals :receipt] "old")
               (assoc-in shadow [:totals :groups] [1 1])
               (assoc-in shadow [:totals :totals] [6 0 0])
               (assoc-in shadow [:totals :totals] [6 1])
               (assoc-in shadow [:join :workers] 33)
               (assoc-in shadow [:join :workers] 1)]]
    (assert (rejects #(m/switch! slot active bad)))
    (assert (= active @slot))
    (assert (rejects #(m/freeze bad))))
  (assert (rejects #(m/advance-view stale tail :cpu)))
  ;; Even agreement by two caches is insufficient if both are wrong.
  (let [wrong (assoc-in active [:totals :totals] [5 0])]
    (assert (rejects #(m/switch! (atom wrong) wrong wrong))))
  (with-redefs [m/product (fn [& _] (throw (ex-info "Unexpected full join" {})))]
    (m/switch! slot active shadow))
  (let [result (m/advance-view @slot (m/batch (:join @slot) [[1 4 1]] []) :cpu)]
    (assert (= [9 0] (get-in result [:totals :totals])))))

;; Automatic placement never pays for both a speculative dispatch and
;; the full reference replay required for movable results.
(let [run t/execute calls (atom [])]
  (with-redefs [t/execute (fn [p target] (swap! calls conj target) (run p target))]
    (assert (= [6 0] (:totals (m/aggregate (t/start [1 2]) one :auto))))
    (assert (= [:cpu] @calls))))

;; Exhaust all 81 one-key transitions, including simultaneous removals.
(doseq [l [0 1 2]]
  (let [start {:join (m/start "finite" 1) :totals (t/start [1])}
        domain (vec (for [r (range 3) x (range 3) y (range 3)] [r x y]))
        check (fn [[r x y]]
                (let [before (m/advance-counts start (m/batch (:join start) [[1 0 l]] [[1 1 r]]) :cpu)
                      b (m/batch (:join before) [[1 0 (- x l)]] [[1 1 (- y r)]])
                      after (m/advance-counts before b :cpu)]
                  (and (= [(* l r)] (get-in before [:totals :totals]))
                       (= [(* x y)] (get-in after [:totals :totals])))))
        proof (model/forall (model/gen-elements domain) check {})]
    (assert (= [:proven-bounded 27] [(:modality proof) (:tried proof)]))))

;; Count-only and pair-producing replicas consume identical batches.
;; Repartition the count replica during catch-up and then exchange roles.
(let [initial {:join (m/start "count" 1) :totals (t/start [1])}]
  (loop [i 0 full initial compact initial left {} right {}]
    (if (< i 16)
      (let [l (bag i 1) r (bag (* i 3) 3)
            batch (m/batch (:join full) (edits left l) (edits right r))
            a (m/advance-view full batch :cpu)
            c (m/advance-counts compact batch :auto)
            saved (m/freeze c)]
        (assert (= (:totals a) (:totals c)))
        (assert (= (m/cells (:join a)) (m/cells (:join c))))
        (assert (= (:totals c) (:totals (m/advance-counts c batch :cpu))))
        (assert (empty? (:delta (:join c))))
        (recur (inc i) a (m/thaw (:frame saved) (:pin saved) (inc (mod i 3))) l r))
      (let [slot (atom full)
            b (m/batch (:join compact) [[1 99 1]] [[1 100 1]])]
        (m/switch! slot full compact)
        (assert (= (:delta (:join (m/advance-view full b :cpu)))
                   (:delta (:join (m/advance-view @slot b :cpu)))))))))

(let [initial {:join (m/start "heavy" 1) :totals (t/start [1])}
      side (fn [n] (mapv (fn [x] [1 x n]) (range 8)))
      add (m/batch (:join initial) (side 10000) (side 10000))]
  (with-redefs [m/product (fn [& _] (throw (ex-info "Unexpected pair expansion" {})))]
    (let [v (m/advance-counts initial add :gpu)
          drop (m/batch (:join v) (side -10000) [])
          empty (m/advance-counts v drop :cpu)]
      (assert (= [6400000000] (get-in v [:totals :totals])))
      (assert (get-in v [:totals :fallback]))
      (assert (= [0] (get-in empty [:totals :totals])))
      (assert (rejects #(m/aggregate (:totals initial) (:join v) :cpu)))
      (assert (rejects #(m/advance-counts initial drop :cpu)))
      (assert (rejects #(m/advance-counts initial (m/batch (:join initial) [[2 0 1]] []) :cpu)))
      (assert (rejects #(m/advance-counts v (m/batch (:join v) [[1 0 1]] []) :cpu))))))
