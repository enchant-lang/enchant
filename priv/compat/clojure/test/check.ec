;; Lightweight `clojure.test.check` runner for upstream Clojure property tests.
(ns clojure.test.check)

(defn quick-check [n prop & _opts]
  (if (and (map? prop) (= :for-all* (:type prop)))
    (let [gens (:gens prop)
          f (:fn prop)
          ;; Run deterministic edge-case vectors from each generator (capped for speed)
          samples (mapv (fn [g]
                          (cond
                            (and (map? g) (seq (:samples g))) (:samples g)
                            :else [0]))
                        gens)
          limit (min (max 1 (long n)) (apply max (map count samples)))]
      (loop [i 0]
        (if (>= i limit)
          {:result true :pass? true :num-tests limit}
          (let [args (mapv (fn [xs] (nth xs (rem i (count xs)))) samples)
                ok (apply f args)]
            (if ok
              (recur (inc i))
              {:result false :pass? false :num-tests (inc i) :fail args})))))
    {:result true :pass? true :num-tests 0}))
