(ns logic.kernel.quotient (:require [logic.lean :as lean]))

;; Quot is primitive. Validate all four signatures before using their rules.
(defn signature [name us]
  (let [[u v] us
        globals {'U [:sort u] 'V [:sort v] 'prop [:sort :zero]
                 'Q [:const ["Quot"] [u]] 'mk [:const ["Quot" "mk"] [u]]
                 'eq [:const ["Eq"] [v]]}
        relation '[A U r (fn-type [x A y A] prop)]]
    (when (= (count us) (if (= name ["Quot" "lift"]) 2 1))
      (let [[args result]
            (get {["Quot"] [[] 'U]
                  ["Quot" "mk"] ['[x A] '(Q A r)]
                  ["Quot" "lift"] ['[B V f (fn-type [a A] B)
                                      h (forall [x A y A p (r x y)] (eq B (f x) (f y)))
                                      q (Q A r)] 'B]
                  ["Quot" "ind"] ['[P (fn-type [q (Q A r)] prop)
                                     h (forall [x A] (P (mk A r x))) q (Q A r)] '(P q)]} name)]
        (when result (lean/lower globals (list 'forall (into relation args) result)))))))

(def axioms
  (let [u [:param ["u"]]
        g {'U [:sort u] 'prop [:sort :zero] 'Q [:const ["Quot"] [u]]
           'mk [:const ["Quot" "mk"] [u]] 'eq [:const ["Eq"] [u]]
           'nonempty [:const ["Nonempty"] [u]]}]
    {["Quot" "sound"] [[["u"]] (lean/lower g
      '(forall [A U r (fn-type [x A y A] prop) a A b A h (r a b)]
         (eq (Q A r) (mk A r a) (mk A r b))))]
     ["Classical" "choice"] [[["u"]] (lean/lower g '(forall [A U h (nonempty A)] A))]}))
