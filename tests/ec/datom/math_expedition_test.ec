(ns test.ec.datom.math-expedition-test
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
            [logic.math.verify :as mver]))

;; ── Round 1: Domain Library Superoptimization (:collections + :tensors) ──
(let [c-res (eg/superoptimize '(map inc (map double (reverse (reverse (concat xs nil)))))
                              {:rules (packs/compose :collections)})
      t-res (eg/superoptimize '(add-mat (matmul (transpose (transpose A)) (matmul eye-mat (transpose (transpose B)))) (scale 0 C))
                              {:rules (packs/compose :tensors :int)})
      t2 (eg/superoptimize '(matmul (transpose A) (transpose B)) {:rules (packs/compose :tensors)})]
  (assert (= '(map (comp inc double) xs) (:after c-res)))
  (assert (= '(matmul A B) (:after t-res)))
  (assert (= '(transpose (matmul B A)) (:after t2))))

;; ── Round 2: Cost-Based Relational / Datalog Query Superoptimization ──
(let [rcost (packs/relational-cost-fn {'orders 500 'customers 50})
      q1 (eg/superoptimize '(distinct (distinct (select pred-recent (join orders customers))))
                           {:rules (packs/compose :relational) :cost-fn rcost})
      q2 (eg/superoptimize '(project cols-out (project cols-mid (join orders (select false customers))))
                           {:rules (packs/compose :relational) :cost-fn rcost})]
  (assert (< (:cost-after q1) 5000) "predicate pushdown must reduce join cost ~10x")
  (assert (= 'empty-rel (:after q2)) "false predicate must annihilate entire query plan"))

;; ── Round 3: Spec-Driven Resumable Program Synthesis (`hole!` + CL Restarts) ──
(let [r (realm/open nil {:name "exp-test" :seed-multiverse-count 200})
      spec {:name "exp/net-bill" :params ['a 'b 'c]
            :examples [{:in [2 3 4] :out 14} {:in [5 1 2] :out 15} {:in [0 9 8] :out 0}]
            :candidates ['(+ a b) '(* a (- b c)) '(+ (+ (* a b) (* a c)) (- b b))]}
      res (synth/with-living-synthesizer r #(+ 1000 (synth/hole! spec [10 4 6])))]
  (assert (= 1100 (:value res)) "resumed computation must return exact synthesized result")
  (assert (= '(* a (+ b c)) (:form (first (:synthesized res)))))
  (assert (get-in (first (:synthesized res)) [:cert :cert-hash])))

;; ── Round 4: Zero-Trust Exact-Ratio Financial Ledger Invariants ──
(let [ledger (mv/create-world [{:id 1 :acct :alice :balance 1000}
                               {:id 2 :acct :bob :balance 500}
                               {:id 3 :acct :treasury :balance 0}]
                              [:id :acct :balance] :id)
      invs [{:name :conservation :check (fn [br] (= 1500 (+ (:balance (mv/branch-get br 1))
                                                            (:balance (mv/branch-get br 2))
                                                            (:balance (mv/branch-get br 3)))))}
            {:name :no-overdraft :check (fn [br] (and (>= (:balance (mv/branch-get br 1)) 0)
                                                      (>= (:balance (mv/branch-get br 2)) 0)
                                                      (>= (:balance (mv/branch-get br 3)) 0)))}]
      ok (mver/verify-invariant-tx! ledger [[1 :balance (- 1000 (/ 101 3)) true]
                                            [2 :balance (+ 500 (/ 100 3)) true]
                                            [3 :balance (/ 1 3) true]] invs)
      bad-od (mver/verify-invariant-tx! ledger [[1 :balance -10 true] [2 :balance 1510 true]] invs)
      bad-mint (mver/verify-invariant-tx! ledger [[2 :balance 9999 true]] invs)]
  (assert (:committed? ok))
  (assert (string? (:receipt-hash ok)))
  (assert (= (/ 2899 3) (:balance (mv/get-entity ledger 1))))
  (assert (= (/ 1600 3) (:balance (mv/get-entity ledger 2))))
  (assert (= (/ 1 3) (:balance (mv/get-entity ledger 3))))
  (assert (not (:committed? bad-od)))
  (assert (not (:committed? bad-mint))))

;; ── Round 5: Crypto Bitwise & Boolean Circuit Equivalence + Gate Minimization ──
(let [xor-eq (eg/equiv-forms? '(bit-xor (bit-xor (bit-xor a b) (bit-xor c c)) b) 'a {:rules (packs/compose :bitwise)})
      bool-eq (eg/equiv-forms? '(not (and (not (or a (and a b))) (not c))) '(or a c) {:rules (packs/compose :boolean)})
      gate-cf (fn [node ccs] (if (= :call (nth node 0)) (+ 1 (reduce + 0 ccs)) 0))
      min-c (eg/superoptimize '(bit-and (bit-or (bit-xor k k) a) (bit-or a (bit-and a mask)))
                              {:rules (packs/compose :bitwise) :cost-fn gate-cf})]
  (assert (:equiv? xor-eq))
  (assert (:equiv? bool-eq))
  (assert (= 'a (:after min-c)))
  (assert (= 0 (:cost-after min-c))))

;; ── Round 6: Adversarial Counterexample Search & Multiverse Auto-Repair ──
(let [r (realm/open nil {:name "exp-r6" :seed-multiverse-count 100})
      rep (mver/refute-or-repair! r
            {:name "exp/abs-diff-sq" :params ['x 'y]
             :buggy-form '(- (* x x) (* y y))
             :property-fn (fn [[x y] out] (and (>= out 0) (= out (* (- x y) (- x y)))))
             :test-inputs [[3 3] [2 5] [0 4] [-3 2]]
             :repair-candidates ['(+ (* x x) (* y y)) '(+ (* (- x y) (- x y)) (- x x))]})]
  (assert (= :repaired (:status rep)))
  (assert (= [2 5] (get-in rep [:counterexample :args])))
  (assert (= '(* (- x y) (- x y)) (:repaired-form rep)))
  (assert (= 9 (:repaired-out rep))))

;; ── Round 7: Proof-Carrying Information-Flow Security & QTT Privacy ──
(let [r (realm/open nil {:name "exp-r7"})
      lattice {:public 0 :internal 1 :secret 2}
      labels {'secret-key :secret 'x :public 'pub-out :public}
      elim (mver/certify-ifc-transform! r {:name "exp/elim" :form '(+ (* secret-key (- x x)) (+ pub-out 0))
                                           :rank-map lattice :var-labels labels :max-sink-label :public})
      leak (mver/certify-ifc-transform! r {:name "exp/leak" :form '(+ (* secret-key 2) pub-out)
                                           :rank-map lattice :var-labels labels :max-sink-label :public})]
  (assert (:leak-eliminated? elim))
  (assert (= 'pub-out (:after elim)))
  (assert (some? (:cert elim)))
  (assert (not (:safe-after? leak)))
  (assert (nil? (:cert leak))))

;; ── Round 8: Self-Routing Compiler Meta-Optimizer ──
(let [r1 (packs/auto-optimize '(+ a b))
      r2 (packs/auto-optimize '(* x 0))
      r3 (packs/auto-optimize '(+ (* x y) (* x z)))]
  (assert (= :trivial (:strategy r1)))
  (assert (= :shrink-only (:strategy r2)))
  (assert (= 0 (:after r2)))
  (assert (= :full-egraph (:strategy r3)))
  (assert (= '(* x (+ y z)) (:after r3))))

;; ── Round 9: Certified Scientific Horner-Form + Lean-4 Kernel Translation Validation ──
(defn exp-poly3 [a b c d x]
  (+ (* a (* x (* x x))) (+ (* b (* x x)) (+ (* c x) d))))

(let [raw '(+ (* a (* x (* x x))) (+ (* b (* x x)) (+ (* c x) d)))
      h (eg/superoptimize raw {:rules (packs/pack :horner) :cost-fn packs/horner-cost-fn})
      tv (affine/validate-pass "test.ec.datom.math-expedition-test" "exp-poly3"
           {:pass-fn (fn [f _ _] (:after (eg/superoptimize f {:rules (packs/pack :horner) :cost-fn packs/horner-cost-fn})))
            :pass-name "compiler.egraph.packs/horner"})]
  (assert (= '(+ (* (+ (* (+ (* a x) b) x) c) x) d) (:after h)))
  (assert (< (:cost-after h) (:cost-before h)))
  (assert (= :conditional (:status tv))))

;; ── Round 10: 4-Agent Cooperative Proof Swarm & Byzantine Tamper Detection ──
(let [r (realm/open "tests/fixtures/lean/reverse.ndjson" {:name "exp-swarm" :seed-multiverse-count 100})
      nat [:const ["Nat"] []] z [:const ["Nat" "zero"] []]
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
            {:id :t2 :kind :jit-reduce :env jenv :term [:app [:const ["sumTo"] []] [:nat "500"]]}
            {:id :t3 :kind :kernel-prove :name ["Swarm" "id"] :goal goal
             :candidates [{:name :ok :proof [:lambda prop [:lambda [:var 0] [:var 0]]]}]}
            {:id :t4 :kind :repair :spec {:name "swarm/sq" :params ['x] :buggy-form '(+ x x)
                                          :property-fn (fn [[x] out] (= out (* x x)))
                                          :test-inputs [[0] [2] [-3]] :repair-candidates ['(* x (+ x 0))]}}])
      byz (swarm/verify-mesh-consensus (assoc-in (:receipts sw) [1 :payload :result] [:nat "99999"]))]
  (assert (= :consensus-verified (:status (:consensus sw))))
  (assert (= 4 (count (:peers (:consensus sw)))))
  (assert (= [:nat "125250"] (get-in (:receipts sw) [1 :payload :result])))
  (assert (= :byzantine-tamper-detected (:status byz)))
  (assert (= [:jit-computer] (mapv :peer (:tampered byz)))))

(println "ALL math_expedition_test checks passed!")
