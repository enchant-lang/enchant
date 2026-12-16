(ns example.proof.transport (:require [logic.kernel :as kernel] [logic.lean :as lean] [logic :refer [prove the]]))

;; Equality as substitution. If every property of x transfers to y,
;; and every property of y transfers to z, every property of x transfers to z.
;; No import, equality primitive, tactic or axiom.
(def vocabulary {'type [:sort [:succ [:param ["u"]]]] 'prop [:sort :zero]})
(def context
  '[A type x A y A z A
    xy (forall [P (fn-type [a A] prop) px (P x)] (P y))
    yz (forall [P (fn-type [a A] prop) py (P y)] (P z))
    Q (fn-type [a A] prop) qx (Q x)])
(def goal (lean/lower vocabulary (list 'forall context '(Q z))))
;; Enumerate 1 + 2 + 4 + 8 bodies with at most three substitutions.
;; The grammar contains no preference for the order of the hypotheses.
(defn bodies [depth]
  (if (zero? depth) ['qx]
    (into ['qx] (mapcat (fn [arg] [(list 'xy 'Q arg) (list 'yz 'Q arg)])
                         (bodies (dec depth))))))

(defn candidate [body] (lean/lower vocabulary (list 'fn context body)))
(def solution
  (the [body (bodies 3)]
    (= :checked (:status (prove goal (candidate body))))))
(def evidence (candidate solution))
(when-not (= :checked (:status (prove goal evidence)))
  (throw "Transitivity failed local checking"))
(def proposal
  (lean/propose (lean/empty-graph) ["Enchant" "transitive"] [["u"]] goal evidence))
(let [report (kernel/replay proposal)]
  (when-not (= :checked (:status report))
    (throw (ex-info "Local declaration replay failed" report))))
(print (lean/encode proposal))
