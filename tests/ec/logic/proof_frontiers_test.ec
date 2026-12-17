(ns test.ec.logic.proof-frontiers-test
  (:require [ec.core.conditions :as conds]
            [logic.kernel.conversion :as c]
            [logic.kernel.egraph :as eg]
            [logic.kernel.jit-reduce :as jr]
            [logic.kernel.realm :as realm]))

;; ── Frontier #3 & #4: Certified x86-64 JIT Reduction + TAG_IMMORTAL Frozen Library ──
(let [nat [:const ["Nat"] []]
      z [:const ["Nat" "zero"] []]
      s (fn [x] [:app [:const ["Nat" "succ"] []] x])
      nat-rec {:kind :rec :params [] :us [] :major 3 :prefix 3 :parameters 0
               :rules {["Nat" "zero"] [3 [:var 1]]
                       ["Nat" "succ"] [4 [:app [:app [:var 1] [:var 0]]
                                               (c/apps [:const ["Nat" "rec"] []] [[:var 3] [:var 2] [:var 1] [:var 0]])]]}}
      sum-to-body [:lambda nat
                    (c/apps [:const ["Nat" "rec"] []]
                            [[:lambda nat nat]
                             z
                             [:lambda nat [:lambda nat (c/apps [:const ["Nat" "add"] []] [[:var 0] (s [:var 1])])]]
                             [:var 0]])]
      fact-body [:lambda nat
                  (c/apps [:const ["Nat" "rec"] []]
                          [[:lambda nat nat]
                           [:nat "1"]
                           [:lambda nat [:lambda nat (c/apps [:const ["Nat" "mul"] []] [[:var 0] (s [:var 1])])]]
                           [:var 0]])]
      env0 {:defs {["Nat"] {:kind :ind :params [] :us []}
                   ["Nat" "zero"] {:kind :ctor :params [] :us [] :type nat}
                   ["Nat" "succ"] {:kind :ctor :params [] :us [] :type [:pi nat nat]}
                   ["Nat" "rec"] nat-rec
                   ["Nat" "add"] {:kind :def :params [] :us [] :type [:pi nat [:pi nat nat]]}
                   ["Nat" "mul"] {:kind :def :params [] :us [] :type [:pi nat [:pi nat nat]]}
                   ["sumTo"] {:kind :def :params [] :us [] :type [:pi nat nat] :body sum-to-body}
                   ["fact"] {:kind :def :params [] :us [] :type [:pi nat nat] :body fact-body}}
            :arithmetic #{["Nat" "add"] ["Nat" "mul"]}
            :ctx [] :fuel (atom 1000000)}
      env-j (jr/compile-env env0)
      env-f (jr/freeze-env env-j)]
  (assert (jr/frozen-env? env-f) "freeze-env must promote library defs to TAG_IMMORTAL")
  (assert (= [:nat "210"] (jr/jit-whnf env-f [:app [:const ["sumTo"] []] [:nat "20"]]))
          "Certified JIT sumTo(20) == 210")
  (assert (= [:nat "3628800"] (jr/jit-whnf env-f [:app [:const ["fact"] []] [:nat "10"]]))
          "Certified JIT fact(10) == 3628800")
  (assert (= [:nat "5000050000"]
             (jr/with-judgment-arena #(jr/jit-whnf env-f [:app [:const ["sumTo"] []] [:nat "100000"]])))
          "Certified JIT sumTo(100,000) == 5000050000 inside bump arena")
  ;; Open/neutral term must fall back cleanly to symbolic whnf without error
  (let [open-res (jr/jit-whnf env-f [:app [:const ["sumTo"] []] [:var 0]])]
    (assert (= :app (nth open-res 0)) "neutral argument must fall back cleanly to symbolic whnf"))
  ;; Verify definitional parity with symbolic c/equal?
  (assert (c/equal? (assoc env0 :fuel (atom 100000))
                    [:app [:const ["fact"] []] [:nat "6"]]
                    (jr/jit-whnf env-f [:app [:const ["fact"] []] [:nat "6"]]))
          "Certified JIT result must be definitionally equal to symbolic kernel"))

;; ── Frontier #2: Pure-Enchant Proof-Producing E-Graph & Congruence Closure ──
(let [g (eg/make-egraph)
      f [:const ["f"] []]
      a [:const ["a"] []]
      b [:const ["b"] []]
      nest (fn [x n] (loop [i 0 cur x] (if (= i n) cur (recur (inc i) [:app f cur]))))
      id-a (eg/add-term! g a)
      id-b (eg/add-term! g b)
      id-fa (eg/add-term! g (nest a 25))
      id-fb (eg/add-term! g (nest b 25))]
  (assert (not (eg/equiv? g id-fa id-fb)))
  (eg/union! g id-a id-b {:step :hypothesis :name :h_ab})
  (eg/rebuild! g)
  (assert (eg/equiv? g id-fa id-fb) "congruence closure must equate f^25(a) and f^25(b)")
  (assert (seq (eg/explain g id-fa id-fb)) "explain must return non-empty witness chain"))

(let [g (eg/make-egraph)
      add-c [:const ["Nat" "add"] []]
      zero-c [:const ["Nat" "zero"] []]
      rev-c [:const ["List" "reverse"] []]
      add (fn [x y] [:app [:app add-c x] y])
      rev (fn [x] [:app rev-c x])
      x [:var 0] y [:var 1] z [:var 2]
      lhs (add (add (rev (rev x)) zero-c) (add y z))
      rhs (add z (add y x))
      id-l (eg/add-term! g lhs)
      id-r (eg/add-term! g rhs)
      rules [{:name :add-comm :lhs (add '?a '?b) :rhs (add '?b '?a)}
             {:name :add-assoc :lhs (add (add '?a '?b) '?c) :rhs (add '?a (add '?b '?c))}
             {:name :add-assoc-rev :lhs (add '?a (add '?b '?c)) :rhs (add (add '?a '?b) '?c)}
             {:name :add-zero :lhs (add '?a zero-c) :rhs '?a}
             {:name :rev-rev :lhs (rev (rev '?a)) :rhs '?a}]
      sat (eg/saturate! g rules 8 1024 #(eg/equiv? g id-l id-r))]
  (assert (:goal-met? sat) "bidirectional AC + identity + involution must prove goal")
  (assert (eg/equiv? g id-l id-r))
  (assert (seq (eg/explain g id-l id-r)) "must extract witness chain")
  (assert (= (add x (add y z)) (eg/extract-term g id-l)) "must extract minimal AST"))

;; ── Frontier #7a: Living Proof Realm with Resumable Conditions ──
(let [prop [:sort :zero]
      r (realm/open-realm)
      goal [:pi prop [:pi [:var 0] [:var 1]]]
      proof [:const ["Missing" "helper"] []]
      res1 (conds/with-condition-handler
             (fn [cond _]
               (if (= :proof/unknown-constant (:type cond))
                 [:invoke :supply-lemma (get-in cond [:data :name]) {:kind :axiom :params [] :us [] :type goal}]
                 [:invoke :abort]))
             #(realm/check-resumable! r ["User" "resumed_thm"] goal proof))]
  (assert (= :checked (:status res1)) "missing-lemma restart must resume and succeed")
  (assert (= 1 (:restarts-invoked res1)))
  (let [nat [:const ["Nat"] []]
        add-c [:const ["Nat" "add"] []]
        add (fn [x y] [:app [:app add-c x] y])
        _ (realm/admit-const! r ["Nat"] {:kind :ind :params [] :us [] :type [:sort [:succ :zero]]})
        _ (realm/admit-const! r ["Nat" "add"] {:kind :axiom :params [] :us [] :type [:pi nat [:pi nat nat]]})
        _ (realm/admit-const! r ["P"] {:kind :axiom :params [] :us [] :type [:pi nat prop]})
        _ (realm/admit-const! r ["a"] {:kind :axiom :params [] :us [] :type nat})
        _ (realm/admit-const! r ["b"] {:kind :axiom :params [] :us [] :type nat})
        _ (realm/admit-const! r ["h_ab"] {:kind :axiom :params [] :us [] :type [:app [:const ["P"] []] (add [:const ["a"] []] [:const ["b"] []])]})
        comm-goal [:app [:const ["P"] []] (add [:const ["b"] []] [:const ["a"] []])]
        comm-proof [:const ["h_ab"] []]
        comm-rules [{:name :add-comm :lhs (add '?x '?y) :rhs (add '?y '?x)}]
        res2 (conds/with-condition-handler
               (fn [cond _]
                 (if (= :proof/conclusion (:type cond))
                   [:invoke :bridge-with-egraph comm-rules]
                   [:invoke :abort]))
               #(realm/check-resumable! r ["User" "comm_bridged"] comm-goal comm-proof))]
    (assert (= :checked-via-egraph (:status res2)) "E-Graph restart must bridge conversion gap")
    (assert (seq (:egraph-proof res2)))))

(println "ALL proof_frontiers_test checks passed!")
