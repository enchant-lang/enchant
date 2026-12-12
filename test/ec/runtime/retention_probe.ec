;; ec task memory. Exercise both the RC path and a closure cycle.
(ns ec.runtime.retention-probe)

(defn left-right []
  (letfn [(left [n] (if (zero? n) 0 (right (dec n))))
          (right [n] (if (zero? n) 1 (left (dec n))))]
    left))

(fn []
  (let [cell (atom [1 2 1]) f (left-right)]
    (assert (= [1 2] (vec (distinct @cell))))
    (assert (= 1 (f 3)))))
