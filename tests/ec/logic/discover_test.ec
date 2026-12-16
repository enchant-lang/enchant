(ns test.ec.logic.discover-test
  (:require [logic.discover :as d]
            [dev.test]))

;; 1. Quotient + global-compression feature refinement (prefers :xor over :b1)
(let [obs [[[0 0] 0] [[0 1] 1] [[1 0] 1] [[1 1] 0]]
      v0 [[:b0 (fn [[a _]] a)]]
      cands [[:b1 (fn [[_ b]] b)]
             [:and (fn [[a b]] (* a b))]
             [:xor (fn [[a b]] (if (= a b) 0 1))]]
      cs (d/conflicts v0 obs)
      ref (d/refine-vocabulary v0 cands obs)]
  (dev.test/assert-eq! "v0 is not exact on XOR" (d/exact? v0 obs) false)
  (dev.test/assert-eq! "v0 has 2 conflict classes" (count cs) 2)
  (dev.test/assert-eq! "refinement picks compressing abstraction :xor" (:added ref) :xor)
  (dev.test/assert-eq! "single :xor replaces [:b0] to hit min quotient size 2" (:replaced? ref) true)
  (dev.test/assert-eq! "refined vocab is exact" (d/exact? (:vocab ref) obs) true)
  (dev.test/assert-eq! "refined quotient size is minimal (2)" (d/quotient-size (:vocab ref) obs) 2))

;; 2. Constructive separating conjunction
(let [atoms [[:b0 #(nth % 0)] [:b1 #(nth % 1)] [:b2 #(nth % 2)] [:b3 #(nth % 3)]]
      atoms-map (into {} atoms)
      target [1 0 1 1]
      negs [[0 0 1 1] [1 1 1 1] [1 0 0 1] [1 0 1 0] [0 1 0 0] [0 1 1 0] [0 0 0 1]]
      res (d/separating-conjunction target negs atoms)]
  (dev.test/assert-eq! "separates target from all 7 conflicts" (:status res) :separated)
  (dev.test/assert-eq! "target satisfies conjunction" (d/matches-conjunction? (:literals res) atoms-map target) true)
  (dev.test/assert-eq! "no negative satisfies conjunction"
                       (every? #(not (d/matches-conjunction? (:literals res) atoms-map %)) negs)
                       true))

;; 3. Exact minimum separating clues & adaptive minimax questioning
(let [hyps [{:id :H1 :c0 1 :c1 2 :c2 1 :c3 0}
            {:id :H2 :c0 1 :c1 1 :c2 2 :c3 0}
            {:id :H3 :c0 2 :c1 1 :c2 1 :c3 0}
            {:id :H4 :c0 2 :c1 2 :c2 2 :c3 0}]
      probes [[:c0 :c0] [:c1 :c1] [:c2 :c2] [:c3 :c3]]
      clues (d/min-clues hyps probes)
      q1 (d/minimax-question hyps probes)
      q1-fn (second (first (filter (fn [[k _]] (= k (:question q1))) probes)))
      hyps2 (d/narrow hyps q1-fn 1)
      q2 (d/minimax-question hyps2 (remove (fn [[k _]] (= k (:question q1))) probes))]
  (dev.test/assert-eq! "exact minimum clue count is 2" (:count clues) 2)
  (dev.test/assert-eq! "all 6 pairs separated" (:complete? clues) true)
  (dev.test/assert-eq! "useless probe :c3 excluded" (contains? (set (:clues clues)) :c3) false)
  (dev.test/assert-eq! "minimax Q1 splits 4 -> worst 2" (:worst q1) 2)
  (dev.test/assert-eq! "narrowing leaves 2 hypotheses" (count hyps2) 2)
  (dev.test/assert-eq! "adaptive Q2 resolves remaining 2 -> worst 1" (:worst q2) 1))

;; 4. Sublimation -> counterexample retraction -> auto-refinement (Experiment 89 pattern)
(let [oracle (fn [xs] (apply min xs))
      st0 {:vocab [[:min-124 (fn [[a b _ d]] (min a b d))]]
           :observations [[[1 2 9 3] 1] [[4 2 9 5] 2] [[3 5 9 1] 1]]
           :candidates [[:min-all oracle]]
           :auto-refine? false}
      r0 (d/compile-router (:vocab st0) (:observations st0))
      d0 (d/decide r0 (:vocab st0) oracle [1 2 9 3])
      st1 (d/observe-and-update (assoc st0 :router r0) [[1 2 0 3] 0])
      d1 (d/decide (:router st1) (:vocab st1) oracle [1 2 0 3])
      st2 (d/observe-and-update (assoc st0 :router r0 :auto-refine? true) [[1 2 0 3] 0])
      d2 (d/decide (:router st2) (:vocab st2) oracle [1 2 0 3])]
  (dev.test/assert-eq! "compiled before counterexample" (:source d0) :compiled)
  (dev.test/assert-eq! "retraction flagged on counterexample" (:retracted? st1) true)
  (dev.test/assert-eq! "downgraded to fallback oracle" (:source d1) :fallback)
  (dev.test/assert-eq! "fallback returns exact answer 0" (:answer d1) 0)
  (dev.test/assert-eq! "auto-refine invents :min-all" (:added (:refined st2)) :min-all)
  (dev.test/assert-eq! "re-sublimated back to compiled" (:source d2) :compiled)
  (dev.test/assert-eq! "re-sublimated answer is exact 0" (:answer d2) 0))

(println "[discover_test] PASS")
