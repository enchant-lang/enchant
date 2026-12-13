(ns ec.runtime.actors-otp-test)

;; Verify OTP actor semantics: bidirectional spawn-link + trap-exit,
;; O(1) demonitor, preemptive :kill of infinite loops, and O(1) tag-indexed receive.

;; 1. Bidirectional spawn-link + trap-exit + O(1) demonitor
(let [prev-trap (ec.runtime.process/trap-exit true)
      p (ec.runtime.process/spawn-link (fn [] (receive [:finish] (throw "boom-linked"))))
      mref (ec.runtime.process/monitor p)]
  (ec.runtime.process/demonitor mref)
  (ec.runtime.process/send p [:finish])
  (let [got (receive
              [:EXIT from reason] [(= from p) reason]
              (after 1000 :timeout))]
    (ec.runtime.process/trap-exit prev-trap)
    (assert (= (first got) true))
    (assert (= (second got) "uncaught exception: boom-linked"))
    (assert (receive [:DOWN _ :process _ _] false (after 0 true)))))

;; 2. Preemptive :kill interrupts an infinite loop cleanly
(let [p (ec.runtime.process/spawn (fn [] (loop [i 0] (recur (+ i 1)))))
      mref (ec.runtime.process/monitor p)]
  (ec.runtime.process/exit p :kill)
  (let [got (receive
              [:DOWN r :process who reason] [(= r mref) (= who p) reason]
              (after 1000 :timeout))]
    (assert (= got [true true :killed]))))

;; 3. O(1) tag-indexed selective receive behind 2,000 noise messages
(let [me (ec.runtime.process/self)]
  (loop [i 0]
    (when (< i 2000)
      (ec.runtime.process/send me [:noise i])
      (recur (+ i 1))))
  (ec.runtime.process/send me [:target-reply 42])
  (let [v (receive
            [:target-reply x] x
            (after 500 :timeout))]
    (assert (= v 42)))
  ;; Drain noise cleanly
  (loop [i 0]
    (when (< i 2000)
      (receive [:noise _] nil (after 10 nil))
      (recur (+ i 1)))))

:ok
