(ns ec.compiler.pure-verify-kernel-and-smt-test
  (:require [ec.dev.check.verify.kernel :as kernel]
            [ec.dev.check.verify.smt :as smt]
            [ec.dev.check.test :as t]))

;; ============================================================================
;; 1. Trusted Proof Kernel — Sound Acceptance & Adversarial Rejection
;; ============================================================================

;; Sound Farkas proof + GCD integer tightening:
;;   2x <= 3  (tightens to x <= 1)  AND  -2x <= -3 (tightens to -x <= -2) => 0 <= -1
(let [prob {:atoms [{:kind :le :coeff {'x 2} :bound 3}
                    {:kind :le :coeff {'x -2} :bound -3}]
            :formulas [[:atom 0] [:atom 1]]}
      good {:rule :split :atom 0
            :yes {:rule :split :atom 1
                  :yes {:rule :farkas :weights [[0 1] [1 1]]}
                  :no  {:rule :boolean}}
            :no  {:rule :boolean}}
      r-ok (kernel/check-unsat prob good)]
  (t/assert-eq! "kernel accepts GCD-tightened integer Farkas proof" (:proved r-ok) true))

;; Adversarial forged proofs MUST be rejected by the kernel:
(let [prob {:atoms [{:kind :le :coeff {'x 1} :bound 5}
                    {:kind :le :coeff {'x -1} :bound -3}] ;; satisfiable! x in [3, 5]
            :formulas [[:atom 0] [:atom 1]]}]
  ;; 1) No contradiction (sum bound = 2 >= 0)
  (let [r (kernel/check-unsat prob
            {:rule :split :atom 0
             :yes {:rule :split :atom 1
                   :yes {:rule :farkas :weights [[0 1] [1 1]]}
                   :no {:rule :boolean}}
             :no {:rule :boolean}})]
    (t/assert-eq! "rejects non-contradictory Farkas sum" (:proved r) false)
    (t/assert-eq! "reason is no-contradiction" (:reason r) :farkas-no-contradiction))

  ;; 2) Forged negative weight
  (let [r (kernel/check-unsat prob
            {:rule :split :atom 0
             :yes {:rule :split :atom 1
                   :yes {:rule :farkas :weights [[0 -1] [1 -1]]}
                   :no {:rule :boolean}}
             :no {:rule :boolean}})]
    (t/assert-eq! "rejects negative Farkas weight" (:proved r) false)
    (t/assert-eq! "reason is non-positive-weight" (:reason r) :farkas-non-positive-weight))

  ;; 3) Uneliminated variable
  (let [r (kernel/check-unsat prob
            {:rule :split :atom 0
             :yes {:rule :farkas :weights [[0 1]]}
             :no {:rule :boolean}})]
    (t/assert-eq! "rejects uneliminated variables" (:proved r) false)
    (t/assert-eq! "reason is variables-not-eliminated" (:reason r) :farkas-variables-not-eliminated))

  ;; 4) Unassigned atom used in Farkas
  (let [r (kernel/check-unsat prob {:rule :farkas :weights [[0 1] [1 1]]})]
    (t/assert-eq! "rejects unassigned atom" (:proved r) false)
    (t/assert-eq! "reason is unassigned-atom" (:reason r) :farkas-unassigned-atom)))

;; Effect confinement kernel tests (closed vs open dynamic dispatch vs disallowed effect)
(let [closed-ok (kernel/check-effect-confinement
                  {:root "a/f" :allowed #{:datom/read}
                   :graph {"a/f" {:calls ["a/g"] :effects #{} :closed? true}
                           "a/g" {:calls [] :effects #{:datom/read} :closed? true}}})
      open-bad  (kernel/check-effect-confinement
                  {:root "a/f" :allowed #{}
                   :graph {"a/f" {:calls [] :effects #{} :closed? false :open-sites ['apply]}}})
      eff-bad   (kernel/check-effect-confinement
                  {:root "a/f" :allowed #{:datom/read}
                   :graph {"a/f" {:calls ["a/w"] :effects #{} :closed? true}
                           "a/w" {:calls [] :effects #{:datom/write} :closed? true}}})]
  (t/assert-eq! "closed pure/read graph proved" (:proved closed-ok) true)
  (t/assert-eq! "open dynamic dispatch rejected" (:proved open-bad) false)
  (t/assert-eq! "open reason" (:reason open-bad) :open-dynamic-dispatch)
  (t/assert-eq! "disallowed transitive effect rejected" (:proved eff-bad) false)
  (t/assert-eq! "disallowed reason" (:reason eff-bad) :disallowed-effect))

;; AARA linear heap bound kernel tests
(let [ok   (kernel/check-aara-linear {:fn "f" :base 64 :per-elem 32 :max-n 100 :budget 4096})
      over (kernel/check-aara-linear {:fn "f" :base 64 :per-elem 64 :max-n 100 :budget 4096})]
  (t/assert-eq! "AARA within budget proved" (:proved ok) true)
  (t/assert-eq! "AARA proven bytes" (:proven-bytes ok) 3264)
  (t/assert-eq! "AARA over budget rejected" (:proved over) false))

;; ============================================================================
;; 2. Pure-Enchant DPLL(T) SMT Solver (LIA + Maps + EUF + Tags + Caching)
;; ============================================================================

;; Linear integer transfer conservation & non-negativity
(let [r1 (smt/prove ['(>= bal-a amount) '(>= bal-b 0) '(>= amount 0)]
                    '(and (>= (- bal-a amount) 0)
                          (= (+ (- bal-a amount) (+ bal-b amount))
                             (+ bal-a bal-b))))
      r2 (smt/prove ['(>= bal-a amount) '(>= bal-b 0) '(>= amount 0)]
                    '(and (>= (- bal-a amount) 0)
                          (= (+ (- bal-a amount) (+ bal-b amount))
                             (+ bal-a bal-b))))]
  (t/assert-eq! "transfer conservation proved" (:modality r1) :proven)
  (t/assert-eq! "kernel independently checked proof" (:proved (:checked r1)) true)
  (t/assert-eq! "second call hits SHA-256 memo cache" (:cached? r2) true))

;; Integer gap caught by GCD tightening: 2x = 3 has no integer solution!
(let [r (smt/prove ['(= (* 2 x) 3)] false)]
  (t/assert-eq! "2x = 3 proved unsatisfiable over integers" (:modality r) :proven)
  (t/assert-eq! "kernel certified integer cut" (:proved (:checked r)) true))

;; Piecewise conditional (`if`): clamp in [lo, hi]
(let [r (smt/prove ['(<= lo hi)]
                   '(let-free-placeholder) ;; unused
                   )]
  ;; Test real clamp formula
  (let [clamp (smt/prove ['(<= lo hi)]
                         '(and (>= (if (< x lo) lo (if (> x hi) hi x)) lo)
                               (<= (if (< x lo) lo (if (> x hi) hi x)) hi)))]
    (t/assert-eq! "piecewise clamp proved in [lo, hi]" (:modality clamp) :proven)))

;; McCarthy Map Theory: read-over-write (same key, distinct key, nested assoc, dissoc)
(let [same (smt/prove [] '(= (get (assoc m :k 42) :k) 42))
      diff (smt/prove ['(= (get m :owner) :alice)]
                      '(= (get (assoc m :role :admin) :owner) :alice))
      nested (smt/prove [] '(= (get (assoc (assoc m :a 1) :b 2) :a) 1))
      dissoc-nil (smt/prove [] '(= (get (dissoc m :secret) :secret) nil))
      ;; EUF congruence closure: x = y => f(x) = f(y)
      cong (smt/prove ['(= x y)] '(= (get m x) (get m y)))]
  (t/assert-eq! "map select-same proved" (:modality same) :proven)
  (t/assert-eq! "map select-diff proved" (:modality diff) :proven)
  (t/assert-eq! "nested map assoc proved" (:modality nested) :proven)
  (t/assert-eq! "dissoc clears key to nil proved" (:modality dissoc-nil) :proven)
  (t/assert-eq! "EUF congruence proved" (:modality cong) :proven))

;; Runtime tag disjointness: int? => not nil?, map? => not int?
(let [t1 (smt/prove ['(int? x)] '(not (nil? x)))
      t2 (smt/prove ['(map? x)] '(not (int? x)))]
  (t/assert-eq! "int? entails not nil?" (:modality t1) :proven)
  (t/assert-eq! "map? entails not int?" (:modality t2) :proven))

;; Concrete SAT counterexample model extraction
(let [bad (smt/prove ['(>= x 0) '(<= x 10)] '(> x 3))]
  (t/assert-eq! "invalid claim refuted" (:modality bad) :refuted)
  (let [xv (get (:witness bad) 'x)]
    (assert (int? xv) "witness x must be an integer")
    (assert (and (>= xv 0) (<= xv 10) (not (> xv 3)))
            (str "witness must actually satisfy assumptions and violate claim, got " xv))))

(println "ALL pure_verify_kernel_and_smt_test checks passed!")
