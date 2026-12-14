(ns datom.totals-test (:require [datom.dbsp.totals :as totals]))
(defn refused [f]
  (try (f) false (catch e (= :invalid-totals (:reason (ex-data e))))))
(let [initial (totals/start [:one])
      tick {:basis 2 :query :test :view [:db-1 nil] :added [[1 :one 2147483647] [2 :one 3]]}
      plan (totals/split initial tick 1)
      v (totals/execute plan :auto)
      reply (totals/work (first (:jobs plan)))]
  (assert (= {:one 2147483650} (totals/values v)))
  (assert (refused #(totals/execute plan :gpu)))
  (assert (refused #(totals/execute (assoc-in plan [:jobs 0 :edits] [[0 1 1]]) :auto)))
  (assert (refused #(totals/finish plan [(assoc reply :sums {-1 1})])))
  (assert (refused #(totals/split v (assoc tick :basis 3 :previous 2 :view [:db-2 nil]) 1)))
  (assert (refused #(totals/split v tick 1)))
  (assert (refused #(totals/split initial (assoc tick :added [[1 :missing 3]]) 2))))

;; A modified job must be refused before GPU probing or CPU work.
(let [state (totals/start [:a :b])
      tick {:basis 1 :added [[0 :a 1] [1 :b 2] [2 :a -1]]}
      plan (totals/split state tick 3)
      wrong (assoc-in plan [:jobs 2 :edits] [[2 2 -1]])]
  (assert (= {:a 0 :b 2} (totals/values (totals/execute plan :cpu))))
  (doseq [target [:cpu :auto :gpu]]
    (assert (refused #(totals/execute wrong target)))
    (assert (refused #(totals/execute (assoc-in plan [:jobs 1 :edits] nil) target)))))
(defn safe? [prior portions]
  (totals/safe-sum? prior (mapv (fn [xs] {:edits xs}) portions)))
(assert (safe? [-7 2] [[[0 1 2147483640]] []]))
(assert (not (safe? [-7 2] [[[0 1 2147483640]] [[1 0 -1]]])))
(assert (not (safe? [0] [[[0 0 -2147483647]] [[0 0 2147483647]]])))
;; Once the first partition exceeds the bound the reducer must stop.
;; The second partition would throw if its magnitude were evaluated.
(assert (not (totals/safe-sum? [1] [{:edits [[0 0 2147483647]]} {:edits [nil]}])))
(totals/with-lookup {0 "a" 1 "b" 2 "a"} :cpu
  (fn [step]
    (assert (= {"a" 7 "b" 5} (step nil [[1 0 3] [2 1 5] [3 2 4]])))))
