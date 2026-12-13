(ns ec.compiler.verify-guarantees-test
  (:require [ec.dev.check.verify :as v]))

;; 1. AARA Heap Bound & Monotone-Leak Gate
(let [ok (v/check-server-memory
           [{:name :queue :elem-bytes 32 :bound 64 :modes #{:R :A :D}}
            {:name :credit :elem-bytes 8 :bound 1 :modes #{:R}}])
      leak (v/check-server-memory
             [{:name :unbounded-log :elem-bytes 64 :bound nil :modes #{:R :A}}])]
  (assert (= (:ok ok) true))
  (assert (= (:max-heap-bytes ok) 8480))
  (assert (= (:error leak) :monotone-leak)))

;; 2. Custom Extensible 4-Level IFC Security Lattice
(let [lattice {:public 0 :pii 1 :secret 2 :signing-key 3}
      ok (v/check-ifc lattice {:k :signing-key :email :pii}
                      [{:op :declassify :dst :sig :to :public}
                       {:op :sink :val :sig :max-label :public}
                       {:op :sink :val :email :max-label :pii}])
      bad (v/check-ifc lattice {:email :pii}
                       [{:op :assign :dst :log :src :email}
                        {:op :sink :val :log :max-label :public}])]
  (assert (= (:ok ok) true))
  (assert (= (:error bad) :ifc-violation)))

;; 3. Graded QTT Semiring + Differential Privacy Budget
(let [ok (v/check-qtt [{:name :proof :grade 0 :uses 0}
                       {:name :slab  :grade 1 :uses 1}
                       {:name :stat  :grade :omega :uses :omega :eps-milli 400}]
                      1000)
      bad-dp (v/check-qtt [{:name :q1 :grade :omega :uses :omega :eps-milli 600}
                           {:name :q2 :grade :omega :uses :omega :eps-milli 600}]
                          1000)]
  (assert (= (:ok ok) true))
  (assert (= (:erased ok) 1))
  (assert (= (:static-linear ok) 1))
  (assert (= (:error bad-dp) :privacy-budget-exceeded)))

;; 4. Cambria Bidirectional v1 <-> v2 Upgrade Lens Verification
(let [lens {:forward  (fn [s] {:cents (* (:dollars s) 100) :rev 2})
            :backward (fn [s] {:dollars (quot (:cents s) 100)})
            :inv-v1   (fn [s] (>= (:dollars s) 0))
            :inv-v2   (fn [s] (and (>= (:cents s) 0) (= 0 (rem (:cents s) 100)) (= (:rev s) 2)))}
      res (v/verify-lens lens (map (fn [d] {:dollars d}) (range 0 50)))]
  (assert (= (:ok res) true))
  (assert (= (:checked res) 50)))

:ok
