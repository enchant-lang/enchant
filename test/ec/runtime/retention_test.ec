(ns ec.runtime.retention-test
  (:require [ec.runtime.memory.scope :as scope]
            [ec.dev.source.logic.evidence :as evidence]
            [ec.dev.source.logic.version-space :as space]))

(let [before (:live-atoms (ec.mem/stats))
      fact (letfn [(f [n] (if (zero? n) 1 (* n (f (dec n)))))] f)]
  (assert (= 120 (fact 5)))
  (assert (= [1 nil 2 false] (vec (distinct [1 nil 1 2 nil false]))))
  (assert (= [0 1 2] (vec (take 3 (distinct (range))))))
  (assert (= 42 (scope/with-cell 41 (fn [a] (swap! a inc)))))
  (assert (try (scope/with-cell 0 (fn [_] (throw "boom"))) false (catch _ true)))
  (assert (= before (:live-atoms (ec.mem/stats)))))

(let [a (evidence/observe evidence/empty-bank :a [1 1] 0)
      b (evidence/observe a :b [1] 0)
      bad (evidence/observe b :c [1] 1)]
  (assert (= a (evidence/observe a :a [1] 0)))
  (assert (= :insufficient (:reason (evidence/explain a 1 2))))
  (assert (= :contradiction (:reason (evidence/explain bad 1 2))))
  (assert (= :abstain (:decision (evidence/consult bad [1] 2))))
  (assert (= 0 (:label (evidence/consult b [2 1] 2))))
  (assert (= [1 1] (space/restrictions bad 0)))
  (assert (= b (evidence/withdraw bad :c)))
  (assert (= b (evidence/withdraw b :missing)))
  (assert (= a (evidence/withdraw (evidence/observe b :b [2] 1) :b)))
  (assert (= evidence/empty-bank (evidence/withdraw a :a))))

(let [any (space/certificate [0 1] 1 0 0)
      yes (space/certificate [0 1] 1 1 0)
      no (space/certificate [0 1] 1 0 1)
      bad (space/certificate [0 1] 1 1 1)]
  (assert (= :contradiction (:reason (space/classify {0 bad 1 yes} 1))))
  (assert (= :underdetermined (:reason (space/classify {0 any 1 no} 1))))
  (assert (= 0 (:label (space/classify {0 yes 1 no} 1)))))

(assert (= 5 (scope/with-cell 0
               (fn [a]
                 (scope/turn-loop
                   (if (< (swap! a inc) 5) (recur) @a))))))

;; Keep the only handle to one cycle outside the hub through the returned
;; closure. Collecting its companion cycle must preserve the shared path.
(defn make-cycle []
  (let [a (atom nil) b (atom [a]) f (fn [] (first @b))]
    (reset! a {:callback f})
    f))

(defn use-cycle []
  (let [f (make-cycle)]
    (make-cycle)
    (ec.mem/collect!)
    (assert (= f (:callback @(f))))))

(defn recursive-pair []
  (letfn [(even-step [n] (if (= 0 n) true (odd-step (dec n))))
          (odd-step [n] (if (= 0 n) false (even-step (dec n))))]
    even-step))

(defn watch-cycle []
  (let [cell (atom 1)]
    (add-watch cell :sample (fn [_ _ _ _] @cell))
    nil))

(defn stress []
  (loop [n 2100]
    (when (> n 0)
      (let [a (atom nil)] (reset! a a))
      (recur (dec n)))))

(ec.mem/collect!)
(let [baseline (ec.mem/stats)]
  (use-cycle)
  (watch-cycle)
  (let [f (recursive-pair)]
    (ec.mem/collect!)
    (assert (f 10))
    (assert (not (f 9))))
  (stress)
  (assert (> (:atom-collections (ec.mem/stats)) (+ 2 (:atom-collections baseline))))
  (ec.mem/collect!)
  (assert (= (:live-atoms baseline) (:live-atoms (ec.mem/stats))))
  (assert (>= (- (:atom-cycle-reclaimed (ec.mem/stats)) (:atom-cycle-reclaimed baseline)) 2106)))

;; Dropping an old alias after slot reuse cannot release a new generation.
(let [old (atom nil)]
  (assert (ec.atom/dispose! old))
  (let [current (atom 7)]
    (assert (try (do @old false) (catch _ true)))
    (ec.mem/collect!)
    (assert (= 7 @current))))
