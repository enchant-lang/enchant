(ns test.ec.compiler.certificate-reconstruction
  (:require [logic.proof :as proof] [logic.proof.term :as t]
            [logic.proof.query :as q] [logic.proof.reconstruction :as reconstruction]
            [logic.proof.certificate :as cert] [logic.kernel :as kernel]))

(defn check [label expected actual]
  (when-not (= expected actual)
    (throw (ex-info label {:expected expected :actual actual}))))

(def a (t/variable "a" t/Bool))
(def b (t/variable "b" t/Bool))
(def c (t/variable "c" t/Bool))
(defn certificate [problem] (:certificate (proof/produce problem)))

(doseq [problem [(q/prove (t/bool true))
                 (q/prove (t/any [a (t/not a)]))
                 (q/prove (t/eq a a))
                 (q/prove (t/implies (t/all [a b c]) b))
                 (q/prove (t/any [b c a]) {:assumptions [a]})
                 (q/prove b {:assumptions [a (t/implies a b)]})
                 (q/prove c {:assumptions [(t/all [a b]) (t/not b)]})
                 (q/prove (t/eq (t/ite a b c)
                                (t/any [(t/all [a b]) (t/all [(t/not a) c])])))]]
  (let [cert (certificate problem)
        result (reconstruction/check problem cert)]
    (check "closed refutation" [:checked [] :normalized-boolean-refutation :not-established]
           [(:status result) (:axioms result) (:scope result) (:source-connection result)])
    (check "standalone inference" :checked (:status (kernel/check (:goal result) (:evidence result))))
    (check "replace proof with statement" :unverified (:status (kernel/check (:goal result) (:goal result))))))

(let [problem (q/prove b {:assumptions [a (t/implies a b)]})
      cert (certificate problem)]
  (doseq [bad [(assoc-in cert [:proof :yes] {:rule :boolean})
               (assoc-in cert [:proof :no] nil)
               (assoc-in cert [:proof :yes :atom] 0)
               (assoc cert :statement "changed")]]
    (check "reject damaged case split" :certificate (:reason (reconstruction/check problem bad))))
  (check "changed assumptions" :certificate (:reason (reconstruction/check (q/prove b) cert))))

(let [x (t/variable "x" t/Int)
      arithmetic (q/prove (t/le x (t/int 3)) {:assumptions [(t/le x (t/int 2))]})
      large (q/prove a {:assumptions (vec (repeat 513 a))})]
  (check "require arithmetic reconstruction" :arithmetic
         (:reason (reconstruction/check arithmetic (certificate arithmetic))))
  (check "bound expanded statement" :reconstruction-budget
         (:reason (reconstruction/check large (certificate large)))))

(let [result (reconstruction/check-linear "{}" ["fake"] (q/prove a) {} kernel/propext)]
  (check "an unpinned arithmetic library confers no authority"
         [:unverified :reconstruction :not-established false]
         (mapv #(get result %) [:status :reason :source-connection :compiler-proof-authority])))

(let [x (t/variable "x" t/Int) y (t/variable "y" t/Int)]
  (doseq [[n bound r] [[-5 -3 1] [-4 -2 0] [-1 -1 1] [0 0 0] [5 2 1]]]
    (let [term (t/le (t/sub (t/mul (t/int 2) x) (t/add y y)) (t/int n))
          witness (cert/normalization-witness term)]
      (check "the proposed row is the solver's row" [(:row witness)]
             (:atoms (cert/prepare (q/prove term))))
      (check "positive divisor and Euclidean remainder"
             [2 r {"x" 1 "y" -1} bound]
             [(:factor witness) (:remainder witness) (get-in witness [:row :coeff])
              (get-in witness [:row :bound])])))
  (doseq [term [(t/le x x) (t/le (t/mul x y) x) (t/lt x y)]]
    (check "reject unsupported row" :rejected
           (try (cert/normalization-witness term) (catch Exception _ :rejected))))
  (check "reject altered model before replay" :reconstruction
         (:reason (reconstruction/check-normalization "{}" ["bad"] (t/le x y) {}))))
