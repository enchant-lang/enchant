(ns ec.workbench.workbench-test
  (:require [ec.dev.check.benchmark] [ec.dev.check.test]))

(ec.dev.check.test/clear-examples!)
(ec.dev.check.test/defexample arithmetic-add (+ 20 22) 42)
(ec.dev.check.test/defexample threading-pipe (-> 10 (+ 5) (* 2)) 30)

(let [res (ec.dev.check.test/run-examples!)]
  (ec.dev.check.test/assert-eq! :examples-ok (:ok res) true)
  (ec.dev.check.test/assert-eq! :examples-passed (:passed res) 2)
  (ec.dev.check.test/assert-eq! :examples-failed (:failed res) 0))

(let [b (ec.dev.check.benchmark/bench-iters "add-loop" (fn [] (+ 1 2)) 200)]
  (assert (= (:iters b) 200))
  (assert (>= (:us-per-iter b) 0.0)))

:ok
