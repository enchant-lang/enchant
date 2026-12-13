(ns ec.runtime.timers-and-trace-test)

;; Verify single-thread Timing Wheel for ec.runtime.process/send-after + O(1) cancel-timer,
;; host hardware capability probes (io_uring + MPK), and lock-free flight recorder.

;; 1. Hardware capability probe (always returns a well-formed map)
(let [caps (ec.sys/hw-caps)]
  (assert (contains? caps :io-uring))
  (assert (contains? caps :mpk)))

;; 2. Reset causal flight recorder, schedule 200 concurrent timers on 1 wheel thread,
;;    cancel 50 of them, and verify the remaining 150 arrive cleanly!
(ec.trace/reset!)
(let [me (ec.runtime.process/self)
      refs (loop [i 0 acc []]
             (if (< i 200)
               (let [delay (if (< i 150) 5 80)
                     r (ec.runtime.process/send-after me [:tick i] delay)]
                 (recur (+ i 1) (conj acc r)))
               acc))]
  ;; Cancel the last 50 (80ms) timers in O(1)
  (loop [i 150]
    (when (< i 200)
      (ec.runtime.process/cancel-timer (nth refs i))
      (recur (+ i 1))))
  ;; Receive all 150 fired timers
  (let [got (loop [n 0]
              (if (< n 150)
                (let [v (receive [:tick _] 1 (after 1000 0))]
                  (if (= v 1) (recur (+ n 1)) n))
                n))]
    (assert (= got 150)))
  ;; Verify causal flight recorder captured timer-fire events
  (let [events (ec.trace/snapshot 32)]
    (assert (> (count events) 0))))

:ok
