(ns example.move-query
  (:require [datom.dbsp.movable :as m] [datom.dbsp.totals :as t]))

;; Each task on the left meets every available slot on the right.
(def initial {:join (m/start "appointments" 1) :totals (t/start [1 2])})
(def first-cut (m/advance-view initial
                 (m/batch (:join initial) [[1 101 2] [2 102 1]] [[1 8 1] [2 9 1]]) :cpu))
(def saved (m/freeze first-cut))
(def tail (m/batch (:join first-cut) [[1 101 -1]] [[1 8 -1] [1 10 1]]))
(def active (m/advance-view first-cut tail :cpu))
(def slot (atom active))
(def shadow (m/advance-view (m/thaw (:frame saved) (:pin saved) 3) tail :auto))
(println "Checkpoint bytes" (:bytes saved) "Before" (t/values (:totals first-cut)))
(println "Signed tail" (:delta (:join active)))
(m/switch! slot active shadow)
(println "After switch" (t/values (:totals @slot)) "workers" (:workers (:join @slot)))
(assert (= {1 1 2 1} (t/values (:totals @slot))))
(assert (empty? (:delta (:join (m/advance-view @slot tail :cpu)))))
