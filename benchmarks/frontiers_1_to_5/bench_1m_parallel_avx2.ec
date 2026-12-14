(ns bench.parallel-avx2-1m
  "Track B: 1,000,000-row Multi-Threaded Parallel AVX2 Fused x86_64 Query Benchmark."
  (:require [datom.store.columnar :as col]))

(defn now-ms [] (/ (ec.core.time/monotonic-time :microsecond) 1000.0))

(defn build-entities [n]
  (loop [i 0 r3 0 r5 0 r7 0 r2 0 r20 0 acc []]
    (if (< i n)
      (let [m (-> {}
                  (assoc :id i)
                  (assoc :status (if (= r3 0) :open (if (= r3 1) :review :done)))
                  (assoc :priority r5)
                  (assoc :score (* (+ r7 1) 10))
                  (assoc :active (= r2 0))
                  (assoc :owner-id r20))]
        (recur (inc i)
               (if (= r3 2) 0 (inc r3))
               (if (= r5 4) 0 (inc r5))
               (if (= r7 6) 0 (inc r7))
               (if (= r2 1) 0 1)
               (if (= r20 19) 0 (inc r20))
               (conj acc m)))
      acc)))

(dotimes [_ 6] (build-entities 10))
(def entities-1m (build-entities 1000000))

(let [proj (col/project [:benchmarks/avx2-1m 1] [:status :priority :score :active :owner-id] :id (fn [] entities-1m))
      cq (col/compile-query proj :score [[:status := :open] [:priority :>= 3] [:active := true]])
      info (col/query-info cq)
      ans (col/run-compiled-query cq)
      iters 50
      t0 (now-ms)
      _ (dotimes [_ iters] (col/run-compiled-query cq))
      per-scan (/ (- (now-ms) t0) iters)]
  (println (str "[Enchant Parallel AVX2 1M rows] avx2?=" (:avx2? info)
                " | per-scan = " per-scan " ms | sum = " ans)))
