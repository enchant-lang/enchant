(ns test.ec.compiler.proof-language
  (:require [logic :refer [query answer forall exists the between list-of prove]]
            [logic.lean :as lean]))

(defn check [label expected actual]
  (when-not (= expected actual)
    (throw (ex-info label {:expected expected :actual actual}))))

(defn square [x] (* x x))
(check "finite inverse" #{[-5] [5]}
       (:rows (answer (query [?x] (in ?x (between -10 10)) (= (square ?x) 25)))))
(check "unique" 5 (the [x (between -10 10)] (and (pos? x) (= 25 (square x)))))
(check "nonunique" #{[-5] [5]}
       (try (the [x (between -10 10)] (= (square x) 25))
            (catch Exception e (:witnesses (ex-data e)))))
(check "dependent enumeration" #{[1 0] [2 0] [2 1]}
       (:rows (answer (query [?x ?y] (in ?x (range 3)) (in ?y (range ?x))))))
(check "false witness" [false] (:witness (prove (exists [b [nil false]] (false? b)))))
(check "query hides columns" #{[nil] [false]}
       (:rows (answer (query [?x] (in ?x [nil false]) (in ?y [1 2])))))
(check "nested quantifiers" :refuted
       (:status (prove (forall [x [0 1]] (exists [y [0]] (= x y))))))
(check "partial domain" :incomplete (:completeness (answer (query [?x] (in ?x int?)))))
(check "no sampling" :unknown (:status (prove (forall [xs (list-of int?)] (= xs xs)))))
(check "empty domain" :holds (:status (prove (forall [x []] false))))
(defn involution [domain f] (forall [x domain] (= (f (f x)) x)))
(check "captured operation" :holds (:status (prove (involution ['() '(1 2)] reverse))))
(check "nil is not an empty list" [nil] (:counterexample (prove (involution [nil] reverse))))

(def globals {'type [:sort [:succ [:param ["u"]]]] 'prop [:sort :zero]})
(def ctx '[A type x A y A z A
           xy (forall [P (fn-type [a A] prop) px (P x)] (P y))
           yz (forall [P (fn-type [a A] prop) py (P y)] (P z))
           Q (fn-type [a A] prop) qx (Q x)])
(def transitive (lean/lower globals (list 'forall ctx '(Q z))))
(def proof (lean/lower globals (list 'fn ctx '(yz Q (xy Q qx)))))
(check "transport" :checked (:status (prove transitive proof)))
(check "wrong conclusion" :unverified
       (:status (prove transitive (lean/lower globals (list 'fn ctx '(xy Q qx))))))
(check "wrong argument" :unverified
       (:status (prove transitive (lean/lower globals (list 'fn ctx '(yz Q qx))))))
(check "unbound" :unverified (:status (prove [:sort :zero] [:var 0])))
(check "no unchecked constants" :unverified
       (:status (prove transitive [:const ["sorryAx"] []])))
(check "alpha" (lean/lower globals '(forall [A type a A] A))
       (lean/lower globals '(forall [B type b B] B)))
(def proposal (lean/propose (lean/empty-graph) ["transitive"] [["u"]] transitive proof))
(def replay (lean/decode (lean/encode proposal)))
(def decl (get-in replay [:declarations ["transitive"]]))
(check "cold replay" :checked
       (:status (prove (lean/term replay (:type decl)) (lean/term replay (:body decl)))))
(check "reject invalid reference" :rejected
       (try (lean/extend-graph (lean/empty-graph) [{"ie" 0 "app" {"fn" 1 "arg" 0}}])
            (catch Exception e :rejected)))

(def g (lean/decode (File/read! "tests/fixtures/lean/reverse.ndjson")))
(check "entire closure" [835 41] [(count (:terms g)) (count (:declarations g))])
(check "wire round trip" (:records g) (:records (lean/decode (lean/encode g))))
(def u [:param ["u_1"]])
(def env {'type [:sort [:succ u]] 'list-of [:const ["List"] [u]]
          'r [:const ["List" "reverse"] [u]] '= [:const ["Eq"] [[:succ u]]]})
(def goal (lean/lower env '(forall [A type x (list-of A)]
                            (= (list-of A) (r A (r A x)) x))))
(check "retrieve without theorem name" [["List" "reverse_reverse"]] (lean/candidates g goal))
(check "edit" [] (lean/candidates g (lean/lower env '(forall [A type x (list-of A)]
                                                      (= (list-of A) (r A x) x)))))
(check "import has no local authority" :indexed (:status g))

;; The program assembles its own proof, then the independent local checker
;; rechecks the emitted term after serialization.
(defn bodies [depth]
  (if (zero? depth) ['qx]
    (into ['qx] (mapcat (fn [arg] [(list 'xy 'Q arg) (list 'yz 'Q arg)])
                        (bodies (dec depth))))))
(check "synthesize transitivity" '(yz Q (xy Q qx))
       (the [body (bodies 3)]
         (= :checked (:status (prove transitive (lean/lower globals (list 'fn ctx body)))))))
(check "loose index in declaration" :rejected
       (try (lean/extend-graph (lean/empty-graph)
              [{"ie" 0 "bvar" 0} {"axiom" {"type" 0 "name" 0}}])
            (catch Exception e :rejected)))
(check "no dangling output" :rejected
       (try (lean/propose (lean/empty-graph) ["bad"] [] [:sort :zero] [:var 0])
            (catch Exception e :rejected)))
(def extended (lean/propose g ["Enchant" "restored"] [["u_1"]] goal
                           [:const (first (lean/candidates g goal)) [u]]))
(check "round trip appended statement" goal
       (lean/term (lean/decode (lean/encode extended))
                  (get-in extended [:declarations ["Enchant" "restored"] :type])))

;; Proposing against duplicate wire rows must still reuse the first ID.
;; Graph construction is inert. This checks identity before type checking.
(let [base (lean/extend-graph (lean/empty-graph)
                              [{"ie" 0 "sort" 0} {"ie" 1 "sort" 0}])
      result (lean/propose base ["duplicates"] [] [:sort :zero] [:sort :zero])
      thm (get (last (:records result)) "thm")]
  (check "preserve first occurrence" [0 0 2]
         [(get thm "type") (get thm "value") (count (:terms result))]))
