(ns ec.workbench.workbench-test
  (:require [ec.workbench :as wb]))

(wb/clear-examples!)
(wb/defexample arithmetic-add (+ 20 22) 42)
(wb/defexample threading-pipe (-> 10 (+ 5) (* 2)) 30)

(let [res (wb/run-examples!)]
  (wb/assert-eq! :examples-ok (:ok res) true)
  (wb/assert-eq! :examples-passed (:passed res) 2)
  (wb/assert-eq! :examples-failed (:failed res) 0))

(let [b (wb/bench-iters "add-loop" (fn [] (+ 1 2)) 200)]
  (assert (= (:iters b) 200))
  (assert (>= (:us-per-iter b) 0.0)))

:ok
