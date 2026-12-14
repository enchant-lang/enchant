(ns example.placement (:require [datom.change.dbsp.totals :as t]))
;; Hold the plan constant and alternate execution order. Include validation,
;; transfer and readback. Check every answer against an independent fold.
(defn now [] (ec.core.time/monotonic-time :microsecond))
(defn median [xs] (nth (vec (sort xs)) (quot (count xs) 2)))
(def device (compute.gpu/info))
(def gpu? (:available device))
(defn sample [n width active]
  (let [rows (mapv (fn [i] [i (mod i active) (- (mod i 13) 6)]) (range n))
        state (t/start (vec (range width)))
        view {:basis 1 :view ["demo" :hours] :query :hours :added rows :removed []}
        start (now) plan (t/split state view 1) prepared (now)
        expected (reduce (fn [s [_ k v]] (update s k + v)) (:totals state) rows)
        timed (fn [target]
                (let [begin (now) result (t/execute plan target) elapsed (- (now) begin)]
                  (assert (or (= target :auto) (= target (:target result))))
                  (assert (= expected (:totals result)))
                  [elapsed (:target result)]))
        rounds (mapv (fn [i]
                       (if (and gpu? (= 1 (mod i 2)))
                         (let [device (timed :gpu)] [(timed :cpu) device])
                         [(timed :cpu) (when gpu? (timed :gpu))])) (range 3))
        [auto-us selected] (timed :auto)]
    {:rows n :groups width :active active :plan-us (- prepared start)
     :cpu-us (median (map ffirst rounds))
     :vulkan-us (when gpu? (median (map #(first (second %)) rounds)))
     :auto selected :auto-us auto-us}))

(println "Vulkan devices" (:gpus device))
(sample 32 32 32)
(if (= "wide" (ec.sys/env "DATOM_PLACEMENT"))
  (doseq [[n width active] [[16385 32 32] [32768 32 32] [4096 8192 4096]
                            [8192 8192 8192] [8192 8192 32] [6144 6144 6144]
                            [6144 6144 64] [6144 6144 128]]]
    (println (sample n width active)))
  (doseq [n [256 1024 4096 16384]] (println (sample n 32 32))))
