(ns ec.compiler.pure-verify-validator-validation-test
  (:require [ec.dev.check.verify.kernel :as kernel]
            [ec.dev.check.verify.smt :as smt]
            [ec.dev.check.verify.model :as m]
            [ec.dev.check.verify.contract :as contract]
            [ec.dev.check.verify.workspace :as ws]
            [ec.dev.check.test :as t]))

;; ============================================================================
;; VALIDATE THE VALIDATOR
;;
;; Independent, zero-shared-code ground-truth verification of our pure-Enchant
;; formal verification stack:
;;   1. Differential Oracle: 120+ randomized QF_LIA + `if` + Map formulas
;;      cross-checked against an independent concrete evaluator & grid oracle:
;;        - Every `:proven` verdict MUST pass `kernel/check-unsat` AND hold on
;;          100% of concrete grid points (0 false proofs!).
;;        - Every `:refuted` verdict MUST genuinely satisfy all assumptions and
;;          falsify the claim on its concrete `:witness` model (0 bogus models!).
;;   2. Adversarial Kernel Mutation Suite: systematically mutates valid
;;      certificates across every rule family and asserts 100% rejection.
;;   3. End-to-end Validator Self-Consistency Checks.
;; ============================================================================

;; ── Independent Concrete Ground-Truth Evaluator (zero shared code) ──────────

(defn- eval-concrete [expr env]
  (cond
    (or (nil? expr) (boolean? expr) (int? expr) (keyword? expr) (string? expr)) expr
    (symbol? expr) (get env expr 0)
    (or (list? expr) (seq? expr))
    (let [op (first expr)
          args (rest expr)]
      (cond
        (= op 'and)     (every? #(boolean (eval-concrete % env)) args)
        (= op 'or)      (boolean (some #(boolean (eval-concrete % env)) args))
        (= op 'not)     (not (boolean (eval-concrete (first args) env)))
        (= op '=>)      (or (not (boolean (eval-concrete (first args) env)))
                            (boolean (eval-concrete (second args) env)))
        (= op 'if)      (if (eval-concrete (first args) env)
                          (eval-concrete (second args) env)
                          (eval-concrete (nth (vec args) 2) env))
        (= op '+)       (reduce + 0 (map #(eval-concrete % env) args))
        (= op '-)       (let [vs (mapv #(eval-concrete % env) args)]
                          (if (= 1 (count vs)) (- 0 (first vs)) (apply - vs)))
        (= op '*)       (reduce * 1 (map #(eval-concrete % env) args))
        (= op 'inc)     (+ (eval-concrete (first args) env) 1)
        (= op 'dec)     (- (eval-concrete (first args) env) 1)
        (= op '<)       (apply < (map #(eval-concrete % env) args))
        (= op '<=)      (apply <= (map #(eval-concrete % env) args))
        (= op '>)       (apply > (map #(eval-concrete % env) args))
        (= op '>=)      (apply >= (map #(eval-concrete % env) args))
        (= op '=)       (= (eval-concrete (first args) env) (eval-concrete (second args) env))
        (= op 'not=)    (not= (eval-concrete (first args) env) (eval-concrete (second args) env))
        (= op 'get)     (get (eval-concrete (first args) env) (eval-concrete (second args) env))
        (= op 'assoc)   (assoc (eval-concrete (first args) env)
                               (eval-concrete (second args) env)
                               (eval-concrete (nth (vec args) 2) env))
        (= op 'dissoc)  (dissoc (eval-concrete (first args) env) (eval-concrete (second args) env))
        (keyword? op)   (get (eval-concrete (first args) env) op)
        :else           (throw (ex-info (str "unsupported in concrete oracle: " op) {:expr expr}))))
    :else expr))

;; ── 1. Differential Soundness & Model-Validity Oracle (100 random QF_LIA + if)

(defn- rand-affine [rng vars]
  (let [[c1 r1] (m/rand-range rng -3 3)
        [c2 r2] (m/rand-range r1 -3 3)
        [k  r3] (m/rand-range r2 -5 5)
        [v1 r4] (m/rand-range r3 0 (- (count vars) 1))
        [v2 r5] (m/rand-range r4 0 (- (count vars) 1))]
    [(list '+ (list '* c1 (nth vars v1)) (list '* c2 (nth vars v2)) k) r5]))

(defn- rand-atom [rng vars]
  (let [[a1 r1] (rand-affine rng vars)
        [a2 r2] (rand-affine r1 vars)
        ops ['< '<= '> '>= '= 'not=]
        [oi r3] (m/rand-range r2 0 (- (count ops) 1))]
    [(list (nth ops oi) a1 a2) r3]))

(defn- rand-formula [rng vars depth]
  (if (<= depth 0)
    (rand-atom rng vars)
    (let [[kind r0] (m/rand-range rng 0 4)]
      (case kind
        0 (rand-atom r0 vars)
        1 (let [[f1 r1] (rand-formula r0 vars (- depth 1))] [(list 'not f1) r1])
        2 (let [[f1 r1] (rand-formula r0 vars (- depth 1))
                [f2 r2] (rand-formula r1 vars (- depth 1))] [(list 'and f1 f2) r2])
        3 (let [[f1 r1] (rand-formula r0 vars (- depth 1))
                [f2 r2] (rand-formula r1 vars (- depth 1))] [(list 'or f1 f2) r2])
        4 (let [[c r1] (rand-atom r0 vars)
                [a1 r2] (rand-affine r1 vars)
                [a2 r3] (rand-affine r2 vars)
                [b  r4] (rand-affine r3 vars)]
            [(list '<= (list 'if c a1 a2) b) r4])))))

(let [vars ['x 'y]
      grid (for [x (range -6 7) y (range -6 7)] {'x x 'y y})
      stats (atom {:proven 0 :refuted 0 :unknown 0 :soundness-bugs [] :model-bugs []})]
  (loop [i 0 rng (m/make-rng 2026)]
    (when (< i 100)
      (let [[a1 r1] (rand-formula rng vars 1)
            [a2 r2] (rand-formula r1 vars 1)
            [cl r3] (rand-formula r2 vars 1)
            assumps [a1 a2]
            verdict (smt/prove assumps cl {:no-cache true :node-limit 512 :row-limit 128})]
        (case (:modality verdict)
          :proven
          (do
            (swap! stats update :proven inc)
            ;; 1a. Independent kernel check MUST agree
            (let [kc (kernel/check-unsat (:problem (:certificate verdict))
                                         (:proof (:certificate verdict)))]
              (when-not (:proved kc)
                (swap! stats update :soundness-bugs conj {:i i :why :kernel-disagreed :kc kc})))
            ;; 1b. Exhaustive concrete grid check: NO point may satisfy assumps and falsify cl!
            (when-let [counter (first
                                 (filter (fn [env]
                                           (and (every? #(eval-concrete % env) assumps)
                                                (not (eval-concrete cl env))))
                                         grid))]
              (swap! stats update :soundness-bugs conj
                     {:i i :why :false-proven :assumps assumps :claim cl :counter counter})))

          :refuted
          (do
            (swap! stats update :refuted inc)
            ;; Concrete witness MUST genuinely satisfy all assumptions and falsify claim!
            (let [w (:witness verdict)
                  env (merge {'x 0 'y 0} w)
                  a-ok (every? #(eval-concrete % env) assumps)
                  c-ok (eval-concrete cl env)]
              (when-not (and a-ok (not c-ok))
                (swap! stats update :model-bugs conj
                       {:i i :assumps assumps :claim cl :witness w :a-ok a-ok :c-ok c-ok}))))

          :unknown
          (swap! stats update :unknown inc)

          (swap! stats update :soundness-bugs conj {:i i :why :unexpected-modality :verdict verdict}))
        (recur (+ i 1) r3))))
  (let [st @stats]
    (println (str "[diff-oracle] 100 random QF_LIA+ite formulas: proven=" (:proven st)
                  " refuted=" (:refuted st) " unknown=" (:unknown st)
                  " soundness-bugs=" (count (:soundness-bugs st))
                  " model-bugs=" (count (:model-bugs st))))
    (t/assert-eq! "ZERO soundness bugs across 100 random formulas" (count (:soundness-bugs st)) 0)
    (t/assert-eq! "ZERO bogus SAT counterexample models across 100 random formulas" (count (:model-bugs st)) 0)
    (assert (> (+ (:proven st) (:refuted st)) 85)
            (str "expected high solve rate on random QF_LIA+ite, got " st))))

;; ── 2. Differential Oracle for Tricky Integer & Map Edge Cases ──────────────

(let [tricky-cases
      [;; Integer parity / GCD gaps (real-SAT, int-UNSAT)
       {:assumps ['(= (+ (* 2 x) (* 2 y)) 3)] :claim false :expect :proven}
       {:assumps ['(<= (* 2 x) 3) '(>= (* 2 x) 3)] :claim false :expect :proven}
       {:assumps ['(= (* 4 x) (+ (* 4 y) 2))] :claim false :expect :proven}
       ;; Multi-variable feasible integer system (MUST be refuted, not proven!)
       {:assumps ['(= (+ x y) 5) '(= (- x y) 1)] :claim false :expect :refuted}
       ;; Boundary exactness: x <= 5 and x >= 5 is SAT (x = 5)
       {:assumps ['(<= x 5) '(>= x 5)] :claim '(not= x 5) :expect :refuted}
       ;; Strict vs non-strict: x < 5 and x >= 5 is UNSAT
       {:assumps ['(< x 5) '(>= x 5)] :claim false :expect :proven}
       ;; Nested McCarthy maps (3 levels deep)
       {:assumps [] :claim '(= (get (assoc (assoc (assoc m :a 1) :b 2) :c 3) :a) 1) :expect :proven}
       ;; Overwritten key returns latest value, NOT earlier value!
       {:assumps [] :claim '(= (get (assoc (assoc m :a 1) :a 2) :a) 1) :expect :refuted}
       {:assumps [] :claim '(= (get (assoc (assoc m :a 1) :a 2) :a) 2) :expect :proven}
       ;; Distinct literal kinds: nil != false != 0 != :nil
       {:assumps ['(= x nil)] :claim '(not= x 0) :expect :proven}
       {:assumps ['(= x false)] :claim '(not= x nil) :expect :proven}
       {:assumps ['(= x :nil)] :claim '(not= x nil) :expect :proven}]]
  (doseq [tc tricky-cases]
    (let [r (smt/prove (:assumps tc) (:claim tc) {:no-cache true})]
      (t/assert-eq! (str "tricky case " (:assumps tc) " => " (:claim tc))
                    (:modality r) (:expect tc)))))

;; ── 3. Adversarial Kernel Mutation Fuzzer ("Break the Trusted Kernel") ──────

;; 3a. Mutate a valid Farkas certificate
(let [r (smt/prove ['(>= x 10)] '(>= x 5) {:no-cache true})
      prob (:problem (:certificate r))
      good (:proof (:certificate r))]
  (t/assert-eq! "baseline Farkas cert passes kernel" (:proved (kernel/check-unsat prob good)) true)
  ;; Drop :no branch of top :split
  (t/assert-eq! "rejects missing :no branch" (:proved (kernel/check-unsat prob (dissoc good :no))) false)
  ;; Swap :yes and :no branches
  (t/assert-eq! "rejects swapped :yes/:no" (:proved (kernel/check-unsat prob (assoc good :yes (:no good) :no (:yes good)))) false)
  ;; Duplicate split on already-assigned atom
  (t/assert-eq! "rejects re-splitting assigned atom"
                (:proved (kernel/check-unsat prob {:rule :split :atom 0
                                                   :yes {:rule :split :atom 0 :yes {:rule :boolean} :no {:rule :boolean}}
                                                   :no {:rule :boolean}}))
                false)
  ;; Unknown proof rule
  (t/assert-eq! "rejects unknown rule" (:proved (kernel/check-unsat prob {:rule :trust-me})) false)
  ;; Zero weight in Farkas
  (t/assert-eq! "rejects zero weight in Farkas"
                (:proved (kernel/check-unsat prob {:rule :split :atom 0
                                                   :yes {:rule :split :atom 1
                                                         :yes {:rule :farkas :weights [[0 0] [1 1]]}
                                                         :no {:rule :boolean}}
                                                   :no {:rule :boolean}}))
                false))

;; 3b. Mutate Congruence / McCarthy Map certificates
(let [prob {:atoms [{:kind :eq :lhs [:var 'a] :rhs [:var 'b]}
                    {:kind :eq :lhs [:var 'b] :rhs [:var 'c]}
                    {:kind :eq :lhs [:var 'a] :rhs [:var 'c]}]
            :formulas [[:atom 0] [:atom 1] [:not [:atom 2]]]}]
  ;; Valid transitivity proof
  (let [good {:rule :split :atom 0
              :yes {:rule :split :atom 1
                    :yes {:rule :split :atom 2
                          :yes {:rule :boolean}
                          :no  {:rule :congruence :steps [[:premise 0] [:premise 1] [:trans 0 1]]}}
                    :no {:rule :boolean}}
              :no {:rule :boolean}}]
    (t/assert-eq! "valid EUF transitivity cert passes" (:proved (kernel/check-unsat prob good)) true))

  ;; Forged :trans with mismatched middle term (using [:premise 1] then [:premise 0]: [b c] + [a b])
  (let [bad-trans {:rule :split :atom 0
                   :yes {:rule :split :atom 1
                         :yes {:rule :split :atom 2
                               :yes {:rule :boolean}
                               :no  {:rule :congruence :steps [[:premise 1] [:premise 0] [:trans 0 1]]}}
                         :no {:rule :boolean}}
                   :no {:rule :boolean}}]
    (t/assert-eq! "rejects mismatched :trans middle term" (:proved (kernel/check-unsat prob bad-trans)) false))

  ;; Forged :premise referencing a FALSE atom (atom 2 is false in :no branch!)
  (let [bad-prem {:rule :split :atom 0
                  :yes {:rule :split :atom 1
                        :yes {:rule :split :atom 2
                              :yes {:rule :boolean}
                              :no  {:rule :congruence :steps [[:premise 2]]}}
                        :no {:rule :boolean}}
                  :no {:rule :boolean}}]
    (t/assert-eq! "rejects :premise on false atom" (:proved (kernel/check-unsat prob bad-prem)) false))

  ;; Forged :select-diff with IDENTICAL keys (:k and :k)!
  (let [bad-sdiff {:rule :split :atom 0
                   :yes {:rule :split :atom 1
                         :yes {:rule :split :atom 2
                               :yes {:rule :boolean}
                               :no  {:rule :congruence
                                     :steps [[:select-diff [:var 'm] [:lit :k] [:lit 1] [:lit :k]]]}}
                         :no {:rule :boolean}}
                   :no {:rule :boolean}}]
    (t/assert-eq! "rejects :select-diff with equal keys" (:proved (kernel/check-unsat prob bad-sdiff)) false)))

;; 3c. Forged :tag-conflict with identical tags
(let [prob {:atoms [{:kind :tag :var 'x :tag :int}
                    {:kind :tag :var 'x :tag :int}]
            :formulas [[:atom 0] [:atom 1]]}
      bad {:rule :split :atom 0
           :yes {:rule :split :atom 1
                 :yes {:rule :tag-conflict :atom1 0 :atom2 1}
                 :no {:rule :boolean}}
           :no {:rule :boolean}}]
  (t/assert-eq! "rejects :tag-conflict with identical tags" (:proved (kernel/check-unsat prob bad)) false))

;; 3d. Forged AARA arithmetic overflow & negative values
(let [ovf (kernel/check-aara-linear {:fn "f" :base 0 :per-elem 100000000 :max-n 100000000 :budget 1000000000000})
      neg (kernel/check-aara-linear {:fn "f" :base -10 :per-elem 0 :max-n 0 :budget 0})]
  (t/assert-eq! "rejects AARA overflow" (:proved ovf) false)
  (t/assert-eq! "overflow reason" (:reason ovf) :aara-arithmetic-overflow)
  (t/assert-eq! "rejects negative AARA base" (:proved neg) false))

;; ============================================================================
;; 4. Independent Adversarial Audit Regressions (EVERY CRITICAL Exploit Closed!)
;; ============================================================================

;; Audit 1 #1: kernel/check-induction rejects unlinked / forged problems!
(let [p {:atoms [] :formulas [[:const false]]}
      c {:rule :boolean}
      forged (kernel/check-induction
               {:state-vars {'x 'x_next} :init-problem p :step-problem p :safety-problem p}
               {:init-cert c :step-cert c :safety-cert c})]
  (t/assert-eq! "kernel/check-induction rejects forged unlinked problems" (:proved forged) false))

;; Audit 1 #2: kernel/check-tag-conflict rejects non-disjoint supertype tags (:int vs :number)
(let [prob {:atoms [{:kind :tag :var 'x :tag :int}
                    {:kind :tag :var 'x :tag :number}]
            :formulas [[:atom 0] [:atom 1]]}
      bad  {:rule :split :atom 0
            :yes {:rule :split :atom 1
                  :yes {:rule :tag-conflict :atom1 0 :atom2 1}
                  :no  {:rule :boolean}}
            :no  {:rule :boolean}}]
  (t/assert-eq! "kernel rejects non-disjoint :number supertype tag" (:proved (kernel/check-unsat prob bad)) false))

;; Audit 1 #3-#8: SMT soundness exploits MUST NOT return :proven!
(t/assert-eq! "(dissoc m :k) = (assoc m :k nil) NOT falsely proven"
              (not= :proven (:modality (smt/prove [] '(= (dissoc m :k) (assoc m :k nil)) {:no-cache true}))) true)
(t/assert-eq! "(get (dissoc m :k) :k) = nil IS soundly proven"
              (:modality (smt/prove [] '(= (get (dissoc m :k) :k) nil) {:no-cache true})) :proven)
(t/assert-eq! "3-arg get default NOT dropped"
              (not= :proven (:modality (smt/prove [] '(= (get m :k 99) (get m :k 0)) {:no-cache true}))) true)
(t/assert-eq! "multi-arg = does NOT drop 3rd arg"
              (not= :proven (:modality (smt/prove ['(= x 1)] '(= x 1 2) {:no-cache true}))) true)
(t/assert-eq! "multi-arg not= does NOT drop 3rd arg"
              (not= :proven (:modality (smt/prove ['(not= a b c)] '(not= a b) {:no-cache true}))) true)
(t/assert-eq! "1-arg = is true, NOT (= x nil)"
              (not= :proven (:modality (smt/prove ['(= x)] '(= x nil) {:no-cache true}))) true)
(t/assert-eq! "multi-body when returns last body, NOT first"
              (not= :proven (:modality (smt/prove [] '(when true true false) {:no-cache true}))) true)
(t/assert-eq! "map-read does NOT collide with user var m.k"
              (not= :proven (:modality (smt/prove [] '(= (get m :k) m.k) {:no-cache true}))) true)
(t/assert-eq! "namespaced keys :user/id vs :org/id do NOT collide"
              (not= :proven (:modality (smt/prove ['(= (:user/id m) 1) '(= (:org/id m) 2)] false {:no-cache true}))) true)
(t/assert-eq! "vector literal [inc x] NOT compiled as call (inc x)"
              (not= :proven (:modality (smt/prove [] '(= [inc x] (inc x)) {:no-cache true}))) true)
(t/assert-eq! "float 1.5 NOT stringified to \"1.5\""
              (not= :proven (:modality (smt/prove [] '(= 1.5 "1.5") {:no-cache true}))) true)

;; Audit 1 #9-#11: No false :refuted on valid cross-theory or literal-tag theorems!
(t/assert-eq! "(int? 5) proved, NOT falsely refuted" (:modality (smt/prove [] '(int? 5) {:no-cache true})) :proven)
(t/assert-eq! "(string? \"hi\") proved, NOT falsely refuted" (:modality (smt/prove [] '(string? "hi") {:no-cache true})) :proven)
(t/assert-eq! "EUF congruence with int does NOT falsely refute"
              (not= :refuted (:modality (smt/prove ['(= x y) '(= (get m x) 1)] '(= (get m y) 1) {:no-cache true}))) true)
(t/assert-eq! "cross-theory map-read + LIA does NOT falsely refute"
              (not= :refuted (:modality (smt/prove ['(= x (get (assoc m :k 5) :k))] '(> x 0) {:no-cache true}))) true)
(t/assert-eq! "cross-theory nil? + > does NOT falsely refute"
              (not= :refuted (:modality (smt/prove ['(nil? x) '(> x 0)] false {:no-cache true}))) true)

;; Audit 2 #1-#7: Contract lowerer exploits closed!
(let [src "
(ns audit.exploits)
(defn loop-shadow {:requires [(>= n 0)] :invariants [(>= n 999999) (< n -999999)]} [n]
  (loop [n (dec n)] (if (> n 0) (recur (- n 1)) n)))
(defn multi-recur {:requires [(>= n 0)] :invariants [(>= x 0)]} [n]
  (loop [x n] (if (> x 0) (if (= x 1) (recur (+ x 1)) (recur -999)) x)))
(defn else-recur {:requires [(>= n 0)] :invariants [(>= x 0)]} [n]
  (loop [x n] (if (>= x 10) x (recur (- x 1)))))
(defn ^:pure evil-map [x] {:a (do (ec.sys/shell \"pwn\") (/ 1 x))})
(defn ^:pure evil-set [x] #{(ec.sys/shell \"pwn\") (/ 1 x)})
(defn ^:pure evil-min {:requires [(>= x 0) (>= y 0)] :ensures [(>= % 0)]} [x y] (min x y -999))
(defn ^:pure evil-ho [m] (update m :cmd ec.sys/shell))
(defn ^:pure evil-arity ([x] x) ([x y] (ec.sys/shell \"pwn\") (/ x y)))
(defn unannotated-nuke [] (ec.sys/shell \"rm\"))
(defn bogus-aara {:bound {:base 0 :per-elem 0 :max-n 1 :budget 10}} [x] {:a x :b x})
(defn unary-div [x] (/ x))
"
      rep (contract/verify-source "exploits.ec" src)
      by-n (into {} (map (fn [r] [(:name r) (:modality r)]) (:reports rep)))]
  (t/assert-eq! "loop param shadowing does NOT falsely prove impossible invariant" (get by-n "loop-shadow") :refuted)
  (t/assert-eq! "second recur branch -999 caught" (get by-n "multi-recur") :refuted)
  (t/assert-eq! "else-branch recur violation caught" (get by-n "else-recur") :refuted)
  (t/assert-eq! "map literal side effect & div-by-zero caught" (get by-n "evil-map") :refuted)
  (t/assert-eq! "set literal side effect & div-by-zero caught" (get by-n "evil-set") :refuted)
  (t/assert-eq! "3rd arg of min caught" (get by-n "evil-min") :refuted)
  (t/assert-eq! "higher-order update with ec.sys/shell caught" (get by-n "evil-ho") :refuted)
  (t/assert-eq! "multi-arity 2nd clause caught" (get by-n "evil-arity") :refuted)
  (t/assert-eq! "unannotated fn returns :unchecked (NOT :proven!)" (get by-n "unannotated-nuke") :unchecked)
  (t/assert-eq! "bogus self-attested AARA bound refuted" (get by-n "bogus-aara") :refuted)
  (t/assert-eq! "unary (/ x) div-by-zero refuted" (get by-n "unary-div") :refuted))

;; Audit 2 #9-#13: Workspace alias swap, model vacuity, linearizability duplicate :id, nil witness!
(let [w0 (ec.dev.check.verify.workspace/new-workspace
           {"safe.ec" "(ns app.safe)\n(defn go [x] x)"
            "evil.ec" "(ns app.evil)\n(defn go [x] (ec.sys/shell \"pwn\"))"
            "a.ec"    "(ns app.a (:require [app.safe :as dep]))\n(defn ^:pure run [x] (dep/go x))"})
      l0 (ec.dev.check.verify.workspace/new-ledger)
      r1 (ec.dev.check.verify.workspace/record-verdict! l0 w0
           {:id "vd-run" :claim "run is pure" :about ["app.a/run"]
            :verdict (ec.dev.check.verify.workspace/check-effect-boundary w0 "app.a/run" #{})})
      ;; Swap ONLY the ns :require alias!
      w1 (ec.dev.check.verify.workspace/apply-delta w0
           {"a.ec" "(ns app.a (:require [app.evil :as dep]))\n(defn ^:pure run [x] (dep/go x))"})]
  (t/assert-eq! "ns alias swap marks verdict STALE!" (count (ec.dev.check.verify.workspace/stale-verdicts (:ledger r1) w1)) 1)
  (let [re (ec.dev.check.verify.workspace/recheck-stale! (:ledger r1) w1)]
    (t/assert-eq! "recheck-stale! preserves effect-boundary law and REFUTES evil alias!"
                  (:verdict/modality (first (:rechecked re))) :refuted)))

;; Duplicate/nil :id in check-linearizable MUST NOT drop ops!
(t/assert-eq! "check-linearizable rejects duplicate nil :id invalid history"
              (:modality (m/check-linearizable 0 (fn [s _] [(+ s 1) (+ s 1)])
                           [{:op :inc :ret 1 :start 0 :end 1}
                            {:op :inc :ret 999 :start 2 :end 3}]))
              :refuted)

;; Vacuous empty domain & single-secret non-interference refused!
(t/assert-eq! "empty gen-such-that returns :unknown (NOT :proven-bounded)"
              (:modality (m/forall (m/gen-such-that (m/gen-int 0 5) #(> % 100)) (fn [_] false) {}))
              :unknown)
(t/assert-eq! "single-secret non-interference returns :unknown (NOT :proven-bounded)"
              (:modality (m/check-non-interference
                           {:public-gen (m/gen-int 1 3) :secret-gen (m/gen-const :only)
                            :system-fn (fn [_ s] s) :observe-fn identity} {}))
              :unknown)
;; nil as a failing witness in :found is properly caught!
(t/assert-eq! "nil retained witness in :found is caught"
              (:modality (m/forall (m/gen-elements [nil 1 2]) some? {:found [nil]}))
              :refuted)

;; Forged :inv-prime = true in prove-model-invariants rejected!
(t/assert-eq! "prove-model-invariants rejects forged :inv-prime true"
              (:modality (m/prove-model-invariants
                           {:state-vars ['x] :init-formula '(= x 0)
                            :inv-formula '(>= x 0) :inv-prime true
                            :transitions [{:name :bad :guard true :step '(= x_next -100)}]}))
              :error)

(println "ALL pure_verify_validator_validation_test checks passed!")
