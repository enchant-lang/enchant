(ns example.move-query
  (:require [datom.change.dbsp.movable :as m] [datom.change.dbsp.totals :as t]))

;; Each task on the left meets every available slot on the right.
(def initial {:join (m/start "appointments" 1) :totals (t/start [1 2])})
(def first-cut (m/advance-view initial
                 (m/batch (:join initial) [[1 101 2] [2 102 1]] [[1 8 1] [2 9 1]]) :cpu))
(def saved (m/freeze first-cut))
(def tail (m/batch (:join first-cut) [[1 101 -1]] [[1 8 -1] [1 10 1]]))
(def active (m/advance-view first-cut tail :cpu))
(def slot (atom active))
(def shadow (m/advance-view (m/thaw (:frame saved) (:pin saved) 3) tail (if (= "1" (ec.sys/env "DATOM_MOVE_GPU")) :gpu :auto)))
(println "Checkpoint bytes" (:bytes saved) "Before" (t/values (:totals first-cut)))
(println "Signed tail" (:delta (:join active)))
(when (= "1" (ec.sys/env "DATOM_MOVE_GPU"))
  (assert (= :gpu (:target (:totals shadow)))))
(m/switch! slot active shadow)
(println "After switch" (t/values (:totals @slot)) "workers" (:workers (:join @slot)) "target" (:target (:totals @slot)))
(assert (= {1 1 2 1} (t/values (:totals @slot))))
(assert (empty? (:delta (:join (m/advance-view @slot tail :cpu)))))

;; A slot moves again. Identical counts make an old result look plausible.
(def move (m/batch (:join @slot) [] [[2 9 -1] [2 11 1]]))
(def current (m/advance-view @slot move :cpu))
(def stale (assoc current :totals (:totals @slot)))
(assert (= (t/values (:totals current)) (t/values (:totals stale))))
(reset! slot current)
(assert (= :unsealed (try (m/switch! slot current stale) nil (catch e (:kind (ex-data e))))))
(assert (= current @slot))
(def later (m/advance-view @slot (m/batch (:join @slot) [[2 103 1]] []) :cpu))
(assert (= {1 1 2 2} (t/values (:totals later))))
(println "Rejected an old answer with identical counts. Next update" (t/values (:totals later)))
