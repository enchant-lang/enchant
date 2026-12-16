(ns example.proof.reverse (:require [logic.kernel :as kernel] [logic.lean :as lean]))

;; All applications are explicit in this experiment, including implicit
;; type arguments. The search input contains no theorem name.
(def u [:param ["u_1"]])
(def globals
  {'type [:sort [:succ u]]
   'list-of [:const ["List"] [u]]
   'reverse [:const ["List" "reverse"] [u]]
   '= [:const ["Eq"] [[:succ u]]]})

(def goal
  (lean/lower globals
    '(forall [A type xs (list-of A)]
       (= (list-of A) (reverse A (reverse A xs)) xs))))

(def library (lean/decode (File/read! "tests/fixtures/lean/reverse.ndjson")))
(def matches (lean/candidates library goal))
(when-not (= 1 (count matches)) (throw "Expected one matching theorem"))
(def proposal
  (lean/propose library ["Enchant" "restored"] [["u_1"]] goal
                [:const (first matches) [u]]))
(let [report (kernel/replay proposal kernel/propext)]
  (when-not (= :checked (:status report))
    (throw (ex-info "Local declaration replay failed" report))))
(print (lean/encode proposal))
