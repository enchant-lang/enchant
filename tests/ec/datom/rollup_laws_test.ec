(ns datom.rollup-laws-test
  "Check arithmetic obligations independently of the runtime fixtures.
   Assume distinct owners and one valid transfer between visible groups."
  (:require [logic.proof :as proof] [logic.proof.certificate :as cert]
            [logic.proof.term :as t] [logic.proof.query :as q]))

(defn checked! [claim assumptions]
  (let [problem (q/prove claim {:assumptions assumptions})
        evidence (:certificate (proof/produce problem))]
    (assert (= :checked (:status (cert/check problem evidence))))
    evidence))

(let [a (t/variable "before-left" t/Int) b (t/variable "before-right" t/Int)
      old (t/variable "before-job" t/Int) new (t/variable "after-job" t/Int)
      initial (t/add a b) after (t/add (t/sub a old) (t/add b new))
      evidence (checked! (t/eq after (t/add initial (t/sub new old))) [])]
  ;; A move with a changed amount cannot reuse a conservation certificate.
  (assert (= :rejected (:status (cert/check (q/prove (t/eq after initial)) evidence))))
  (let [one (t/int 1) zero (t/int 0)
        left (t/sub a one) right (t/add b one)]
    (checked! (t/eq (t/add left right) initial) [])
    (checked! (t/ge left zero) [(t/ge a one)])
    (checked! (t/ge right one) [(t/ge b zero)])))

;; wide-cpu divides its budget by max(1, edit-count). Even an empty
;; update must leave the denominator strictly positive.
(let [n (t/variable "edit-count" t/Int) one (t/int 1)
      divisor (t/ite (t/lt n one) one n)]
  (checked! (t/gt divisor (t/int 0)) []))
