;; A hot reload returns callers to the interpreter. The conditional threading
;; macro uses partition, whose recursive step must not pin a new atom per row.
(ns ec.compat.reload-retention-test)

(defn mark-row [row]
  (cond-> row (:active row) (assoc :unread true)))

(def generation 0)
(dotimes [_ 16] (mark-row {:active true}))
(def generation 1)
(let [before (ec.atom/live-count)]
  (dotimes [_ 100]
    (assert (:unread (mark-row {:active true})))
    (assert (= [[1 2] [3 4]] (vec (partition 2 [1 2 3 4])))))
  (assert (= before (ec.atom/live-count))))

;; A single local recursive function must still work after it escapes.
(let [factorial (letfn [(f [n] (if (zero? n) 1 (* n (f (dec n)))))] f)]
  (assert (= 120 (factorial 5))))
