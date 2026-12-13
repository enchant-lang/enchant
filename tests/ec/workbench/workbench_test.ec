(ns ec.workbench.workbench-test
  (:require [dev.benchmark] [dev.test]))

(dev.test/clear-examples!)
(dev.test/defexample arithmetic-add (+ 20 22) 42)
(dev.test/defexample threading-pipe (-> 10 (+ 5) (* 2)) 30)

(let [res (dev.test/run-examples!)]
  (dev.test/assert-eq! :examples-ok (:ok res) true)
  (dev.test/assert-eq! :examples-passed (:passed res) 2)
  (dev.test/assert-eq! :examples-failed (:failed res) 0))

(let [b (dev.benchmark/bench-iters "add-loop" (fn [] (+ 1 2)) 200)]
  (assert (= (:iters b) 200))
  (assert (>= (:us-per-iter b) 0.0)))

:ok
