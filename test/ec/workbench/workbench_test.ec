(ns ec.workbench.workbench-test
  (:require [ec.dev.benchmark] [ec.dev.test]))

(ec.dev.test/clear-examples!)
(ec.dev.test/defexample arithmetic-add (+ 20 22) 42)
(ec.dev.test/defexample threading-pipe (-> 10 (+ 5) (* 2)) 30)

(let [res (ec.dev.test/run-examples!)]
  (ec.dev.test/assert-eq! :examples-ok (:ok res) true)
  (ec.dev.test/assert-eq! :examples-passed (:passed res) 2)
  (ec.dev.test/assert-eq! :examples-failed (:failed res) 0))

(let [b (ec.dev.benchmark/bench-iters "add-loop" (fn [] (+ 1 2)) 200)]
  (assert (= (:iters b) 200))
  (assert (>= (:us-per-iter b) 0.0)))

:ok
