;; examples/living_math_realm_showcase.ec
;;
;; Run:  ./bin/ec run examples/living_math_realm_showcase.ec
;;
;; Interactive 10-Round Showcase of Enchant's Living Mathematical Realm:
;;   1. Domain Library Superoptimization (Collections + Tensor Algebra)
;;   2. Cost-Based Relational / Datalog Query Pushdown & Annihilation
;;   3. Spec-Driven Resumable Program Synthesis (`hole!` + CL Restarts + Multiverse)
;;   4. Zero-Trust Exact-Ratio Financial Ledger (Multiverse Invariants + SHA-256 Receipts)
;;   5. Verified Crypto Bitwise & Boolean Circuit Equivalence + Gate Minimization
;;   6. Adversarial Counterexample Refutation & Multiverse Auto-Repair
;;   7. Proof-Carrying Information-Flow Security (Algebraic Secret-Leak Annihilation)
;;   8. Self-Evolving Compiler Router (`logic.discover` + `auto-optimize`)
;;   9. Certified Scientific Horner-Form Numerical Stabilization + Lean-4 TV
;;  10. 4-Agent Cooperative Proof Swarm & Byzantine Tamper-Safe Consensus Mesh

(ns examples.living-math-realm-showcase
  (:require [compiler.egraph :as eg]
            [compiler.egraph.packs :as packs]
            [datom.db.multiverse :as mv]
            [dev.verify :as dver]
            [dev.verify.affine :as affine]
            [logic.kernel :as kernel]
            [logic.kernel.conversion :as c]
            [logic.math.realm :as realm]
            [logic.math.swarm :as swarm]
            [logic.math.synthesis :as synth]
            [logic.math.verify :as mver]
            [logic.neuro.discovery :as neuro]))

(defn- now-us [] (/ (System/monotonic_time :nanosecond) 1000.0))

(defn poly3-demo [a b c d x]
  (+ (* a (* x (* x x))) (+ (* b (* x x)) (+ (* c x) d))))

(defn run-showcase! []
  (let [t-all (now-us)
        r (realm/open "tests/fixtures/lean/reverse.ndjson" {:name "grand-showcase" :seed-multiverse-count 1000})]
    (println "======================================================================")
    (println "  ENCHANT LIVING MATHEMATICAL REALM — 10-ROUND FRONTIER SHOWCASE")
    (println "======================================================================")
    (println (realm/describe r))
    (println "")

    ;; Round 1: Domain Library Fusion
    (let [c-res (eg/superoptimize '(map inc (map double (filter pos? (filter even? (reverse (reverse (concat xs nil)))))))
                                  {:rules (packs/compose :collections)})
          t-res (eg/superoptimize '(add-mat (matmul (transpose (transpose A)) (matmul eye-mat (transpose (transpose B)))) (scale 0 C))
                                  {:rules (packs/compose :tensors :int)})]
      (println "[Round 1] Domain Library Fusion (Collections + Tensors)")
      (println "   Collections:" (:after c-res) "| cost" (:cost-before c-res) "->" (:cost-after c-res))
      (println "   Tensors:    " (:after t-res) "| cost" (:cost-before t-res) "->" (:cost-after t-res)))

    ;; Round 2: Cost-Based Relational Query Pushdown
    (let [rcost (packs/relational-cost-fn {'orders 500 'customers 50})
          q1 (eg/superoptimize '(distinct (distinct (select pred-recent (join orders customers))))
                               {:rules (packs/compose :relational) :cost-fn rcost})
          q2 (eg/superoptimize '(project cols-out (project cols-mid (join orders (select false customers))))
                               {:rules (packs/compose :relational) :cost-fn rcost})]
      (println "[Round 2] Cost-Based Relational Query Superoptimizer")
      (println "   Pushdown:   " (:after q1) "| cost" (:cost-before q1) "->" (:cost-after q1))
      (println "   Annihilate: " (:after q2) "| cost" (:cost-before q2) "->" (:cost-after q2)))

    ;; Round 3: Spec-Driven Resumable Program Synthesis
    (let [spec {:name "showcase/net-bill" :params ['a 'b 'c]
                :examples [{:in [2 3 4] :out 14} {:in [5 1 2] :out 15} {:in [0 9 8] :out 0}]
                :candidates ['(+ a (+ b c)) '(* a (- b c)) '(+ (+ (* a b) (* a c)) (- b b))]}
          live (synth/with-living-synthesizer r #(+ 1000 (synth/hole! spec [10 4 6])))
          s0 (first (:synthesized live))]
      (println "[Round 3] Spec-Driven Resumable Synthesis (In-Frame CL Restart)")
      (println "   Suspended (+ 1000 (hole! [10 4 6])) => resumed value:" (:value live)
               "| minimal AST:" (:form s0) "| cert:" (subs (get-in s0 [:cert :cert-hash]) 0 12)))

    ;; Round 4: Zero-Trust Exact-Ratio Financial Ledger
    (let [accts (into [{:id 1 :acct :alice :balance 1000} {:id 2 :acct :bob :balance 500} {:id 3 :acct :treasury :balance 0}]
                      (mapv (fn [i] {:id (+ 10 i) :acct (keyword (str "u" i)) :balance 100}) (range 1000)))
          ledger (mv/create-world accts [:id :acct :balance] :id)
          invs [{:name :conservation-of-money :check (fn [br] (= 1500 (+ (:balance (mv/branch-get br 1))
                                                                         (:balance (mv/branch-get br 2))
                                                                         (:balance (mv/branch-get br 3)))))}
                {:name :no-overdraft :check (fn [br] (and (>= (:balance (mv/branch-get br 1)) 0)
                                                          (>= (:balance (mv/branch-get br 2)) 0)
                                                          (>= (:balance (mv/branch-get br 3)) 0)))}]
          ok (mver/verify-invariant-tx! ledger [[1 :balance (- 1000 (/ 101 3)) true]
                                                [2 :balance (+ 500 (/ 100 3)) true]
                                                [3 :balance (/ 1 3) true]] invs)
          bad (mver/verify-invariant-tx! ledger [[1 :balance -50 true] [2 :balance 1550 true]] invs)]
      (println "[Round 4] Zero-Trust Exact-Ratio Financial Ledger (1,003 accounts)")
      (println "   Valid TX:   committed=" (:committed? ok) "| fork=" (:fork-us ok) "us | Alice=" (:balance (mv/get-entity ledger 1))
               "Bob=" (:balance (mv/get-entity ledger 2)) "Treasury=" (:balance (mv/get-entity ledger 3)))
      (println "   Attack TX:  committed=" (:committed? bad) "| blocked invariants:" (:violated bad)))

    ;; Round 5: Crypto Circuit Equivalence & Gate Minimization
    (let [xor-eq (eg/equiv-forms? '(bit-xor (bit-xor (bit-xor a b) (bit-xor c c)) b) 'a {:rules (packs/compose :bitwise)})
          dm-eq  (eg/equiv-forms? '(not (and (not (or a (and a b))) (not c))) '(or a c) {:rules (packs/compose :boolean)})
          gate-cf (fn [node ccs] (if (= :call (nth node 0)) (+ 1 (reduce + 0 ccs)) 0))
          min-c  (eg/superoptimize '(bit-and (bit-or (bit-xor k k) a) (bit-or a (bit-and a mask)))
                                   {:rules (packs/compose :bitwise) :cost-fn gate-cf})]
      (println "[Round 5] Verified Crypto Bitwise & Boolean Circuit Minimization")
      (println "   XOR roundtrip equiv:" (:equiv? xor-eq) "| De Morgan equiv:" (:equiv? dm-eq)
               "| Gate reduction:" (:cost-before min-c) "->" (:cost-after min-c) "gates (AST:" (:after min-c) ")"))

    ;; Round 6: Adversarial Counterexample Refutation & Multiverse Auto-Repair
    (let [rep (mver/refute-or-repair! r
                {:name "showcase/abs-diff-sq" :params ['x 'y]
                 :buggy-form '(- (* x x) (* y y))
                 :property-fn (fn [[x y] out] (and (>= out 0) (= out (* (- x y) (- x y)))))
                 :test-inputs [[3 3] [2 5] [0 4] [-3 2]]
                 :repair-candidates ['(+ (* x x) (* y y)) '(+ (* (- x y) (- x y)) (- x x))]})]
      (println "[Round 6] Adversarial Refutation & Multiverse Auto-Repair")
      (println "   Counterexample:" (:counterexample rep) "=> Repaired AST:" (:repaired-form rep)
               "| output on [2 5]:" (:repaired-out rep)))

    ;; Round 7: Information-Flow Security × Algebraic Leak Annihilation
    (let [ifc (mver/certify-ifc-transform! r
                {:name "showcase/masked-metric"
                 :form '(+ (* secret-key (- x x)) (+ pub-out 0))
                 :rank-map {:public 0 :internal 1 :secret 2}
                 :var-labels {'secret-key :secret 'x :public 'pub-out :public}
                 :max-sink-label :public})
          qtt (dver/check-qtt [{:name :secret-key :grade 0 :uses 0 :eps-milli 0}
                               {:name :pub-out :grade 1 :uses 1 :eps-milli 50}] 100)]
      (println "[Round 7] Proof-Carrying Information-Flow Security & QTT Privacy")
      (println "   Taint:" (:label-before ifc) "->" (:label-after ifc) "| leak-eliminated:" (:leak-eliminated? ifc)
               "| after:" (:after ifc) "| QTT ok:" (:ok qtt)))

    ;; Round 8: Active Discovery Compiler Router
    (let [workload (vec (concat (repeat 20 '(+ a b)) (repeat 5 '(* x 0)) (repeat 5 '(+ (* x y) (* x z)))))
          t0 (now-us) _ (mapv #(eg/superoptimize %) workload) dt-b (- (now-us) t0)
          t1 (now-us) smart (mapv #(packs/auto-optimize %) workload) dt-s (- (now-us) t1)]
      (println "[Round 8] Self-Evolving Compiler Heuristic Router")
      (println "   30 ASTs routed:" (frequencies (map :strategy smart))
               "| blind=" (/ dt-b 1000.0) "ms vs auto=" (/ dt-s 1000.0) "ms"))

    ;; Round 9: Certified Scientific Horner-Form Numerical Stabilization
    (let [raw '(+ (* a (* x (* x x))) (+ (* b (* x x)) (+ (* c x) d)))
          h (eg/superoptimize raw {:rules (packs/pack :horner) :cost-fn packs/horner-cost-fn})
          tv (affine/validate-pass "examples.living-math-realm-showcase" "poly3-demo"
               {:pass-fn (fn [f _ _] (:after (eg/superoptimize f {:rules (packs/pack :horner) :cost-fn packs/horner-cost-fn})))
                :pass-name "compiler.egraph.packs/horner"})
          xr (+ 1 (/ 1 10000)) xf 1.0001
          exact-v (double (+ (* 1 (* xr (* xr xr))) (+ (* -3 (* xr xr)) (+ (* 3 xr) -1))))
          naive-e (Math/abs (- (+ (* 1.0 (* xf (* xf xf))) (+ (* -3.0 (* xf xf)) (+ (* 3.0 xf) -1.0))) exact-v))
          horn-e  (Math/abs (- (+ (* (+ (* (+ (* 1.0 xf) -3.0) xf) 3.0) xf) -1.0) exact-v))]
      (println "[Round 9] Certified Scientific Horner Stabilization + Lean-4 Kernel TV")
      (println "   Horner AST:" (:after h) "| cost:" (:cost-before h) "->" (:cost-after h)
               "| Lean-4 TV:" (:status tv))
      (println "   IEEE-754 err vs exact Ratio: naive=" naive-e "vs horner=" horn-e))

    ;; Round 10: 4-Agent Cooperative Proof Swarm + Byzantine Tamper Detection
    (let [nat [:const ["Nat"] []] z [:const ["Nat" "zero"] []]
          s (fn [x] [:app [:const ["Nat" "succ"] []] x])
          nat-rec {:kind :rec :params [] :us [] :major 3 :prefix 3 :parameters 0
                   :rules {["Nat" "zero"] [3 [:var 1]]
                           ["Nat" "succ"] [4 [:app [:app [:var 1] [:var 0]]
                                                   (c/apps [:const ["Nat" "rec"] []] [[:var 3] [:var 2] [:var 1] [:var 0]])]]}}
          sum-body [:lambda nat (c/apps [:const ["Nat" "rec"] []]
                                  [[:lambda nat nat] z
                                   [:lambda nat [:lambda nat (c/apps [:const ["Nat" "add"] []] [[:var 0] (s [:var 1])])]]
                                   [:var 0]])]
          jenv (kernel/compile-jit-env
                 {:defs {["Nat"] {:kind :ind :params [] :us []} ["Nat" "zero"] {:kind :ctor :params [] :us [] :type nat}
                         ["Nat" "succ"] {:kind :ctor :params [] :us [] :type [:pi nat nat]} ["Nat" "rec"] nat-rec
                         ["Nat" "add"] {:kind :def :params [] :us [] :type [:pi nat [:pi nat nat]]}
                         ["sumTo"] {:kind :def :params [] :us [] :type [:pi nat nat] :body sum-body}}
                  :arithmetic #{["Nat" "add"]} :ctx [] :fuel (atom 100000)})
          prop [:sort :zero] goal [:pi prop [:pi [:var 0] [:var 1]]]
          sw (swarm/run-proof-swarm! r
               [{:id :t1 :kind :egraph-equiv :pack :bitwise :lhs '(bit-xor (bit-xor a b) b) :rhs 'a}
                {:id :t2 :kind :jit-reduce :env jenv :term [:app [:const ["sumTo"] []] [:nat "10000"]]}
                {:id :t3 :kind :kernel-prove :name ["Swarm" "id"] :goal goal
                 :candidates [{:name :right :proof [:lambda prop [:lambda [:var 0] [:var 0]]]}]}
                {:id :t4 :kind :repair :spec {:name "swarm/sq" :params ['x] :buggy-form '(+ x x)
                                              :property-fn (fn [[x] out] (= out (* x x)))
                                              :test-inputs [[0] [1] [3]] :repair-candidates ['(* x (+ x 0))]}}])
          byz (swarm/verify-mesh-consensus (assoc-in (:receipts sw) [1 :payload :result] [:nat "9999999"]))]
      (println "[Round 10] 4-Agent Cooperative Proof Swarm & Byzantine Consensus Mesh")
      (println "   Consensus:" (:status (:consensus sw)) "| Peers:" (:peers (:consensus sw))
               "| Merkle:" (subs (:merkle-root (:consensus sw)) 0 12) "| time:" (:elapsed-ms sw) "ms")
      (println "   Byzantine tamper test:" (:status byz) "| caught:" (mapv :peer (:tampered byz))))

    (println "======================================================================")
    (println "  ALL 10 ROUNDS COMPLETE in" (/ (- (now-us) t-all) 1000.0) "ms")
    (println "======================================================================")))

(run-showcase!)
