(ns datom.movable-test
  (:require [datom.change.dbsp.movable :as m] [datom.change.dbsp.totals :as t]))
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
