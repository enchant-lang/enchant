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
