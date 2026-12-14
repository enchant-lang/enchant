(ns example.placement (:require [datom.dbsp.totals :as t]))
;; Include validation, transfer and readback in dispatch. Build the plan
;; once per cut and verify every result against an independent fold.
(defn now [] (ec.lang.time/monotonic-time :microsecond))
(defn median [xs] (nth (vec (sort xs)) (quot (count xs) 2)))
(def groups (vec (range 32)))
(def gpu? (:available (ec.compute.gpu/info)))
(defn sample [n]
  (let [rows (mapv (fn [i] [i (mod i 32) (- (mod i 13) 6)]) (range n))
        expected (reduce (fn [s [_ k v]] (update s k + v)) (vec (repeat 32 0)) rows)
        state (t/start groups)
        view {:basis 1 :view ["demo" :hours] :query :hours :added rows :removed []}
        start (now) plan (t/split state view 1) prepared (now)
        timed (fn [target]
                (let [begin (now) result (t/execute plan target) elapsed (- (now) begin)]
                  (assert (= target (:target result)))
                  (assert (= expected (:totals result)))
                  elapsed))
        rounds (mapv (fn [i]
                       (if (and gpu? (= 1 (mod i 2)))
                         (let [device (timed :gpu)] [(timed :cpu) device])
                         [(timed :cpu) (when gpu? (timed :gpu))])) (range 3))]
    {:rows n :plan-us (- prepared start) :cpu-us (median (map first rounds))
     :vulkan-us (when gpu? (median (map second rounds)))}))
(sample 32)
(doseq [n [256 1024 4096 16384]] (println (sample n)))
