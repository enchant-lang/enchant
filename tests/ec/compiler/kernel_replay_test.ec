;; @serial
(ns test.ec.compiler.kernel-replay
  (:require [logic.kernel :as kernel] [logic.lean :as lean]
            [logic.kernel.conversion :as conversion] [logic.kernel.memo :as memo]
            [logic.kernel.decimal :as decimal]
            [logic.kernel.typing :as typing] [logic.kernel.level :as level] [logic :as logic]))

(defn check [label expected actual]
  (when-not (= expected actual)
    (throw (ex-info label {:expected expected :actual actual}))))

(defn fixture [name]
  (lean/decode (File/read! (str "tests/fixtures/lean/" name ".ndjson"))))

(defn checked [g policy n axioms]
  (let [result (kernel/replay g policy)]
    (check "checked declarations" [:checked n axioms]
           [(:status result) (:checked result) (set (:axioms result))])))

(checked (fixture "acc") {} 3 #{})
(checked (fixture "functions") kernel/classical 60 #{["propext"] ["Quot" "sound"]})
(def g (fixture "reverse"))
(checked g kernel/propext 41 #{["propext"]})
(check "strict default" :axiom (:reason (kernel/replay g)))
(check "policy binds axiom type" :axiom
       (:reason (kernel/replay g {["propext"] [[] [:sort :zero]]})))

;; Mutations to authoritative records must fail even with old derived indices.
(def last-row (dec (count (:records g))))
(def group (first (keep-indexed (fn [i row] (when (get row "inductive") i)) (:records g))))
(defn reject [path v]
  (let [changed (assoc-in g (into [:records] path) v)]
    (check (pr-str path) :unverified (:status (kernel/replay changed kernel/propext)))))
(reject [last-row "thm" "value"] 395)
(reject [last-row "thm" "type"] 643)
(reject [last-row "thm" "levelParams"] [])
(reject [group "inductive" "recs" 0 "rules" 1 "rhs"] 39)
(reject [group "inductive" "recs" 0 "type"] 1)
(reject [group "inductive" "ctors" 0 "isUnsafe"] true)

(def u [:param ["u"]])
(check "imax zero" true (level/equivalent? [:imax [:succ u] :zero] :zero))
(check "imax conditional" false (level/equivalent? [:imax [:succ u] u] [:succ u]))
(check "universe max" true (level/equivalent? [:max u [:succ u]] [:succ u]))
(def prop [:sort :zero])
(def ident [:lambda prop [:var 0]])
(check "conversion" :checked (:status (logic/prove [:pi prop [:pi [:app ident [:var 0]] [:var 1]]]
                                                [:lambda prop [:lambda [:var 0] [:var 0]]])))
(check "let" :checked (:status (kernel/check [:pi prop prop] [:let [:pi prop prop] ident [:var 0]])))
(check "capture" :unverified
       (:status (kernel/check [:pi prop [:pi prop [:var 1]]] [:lambda prop [:lambda prop [:var 0]]])))
(check "universe inconsistency" :unverified (:status (kernel/check prop prop)))
(check "no external oracle" :unverified (:status (kernel/check prop [:const ["sorryAx"] []])))

(checked (fixture "trees") {} 31 #{})
(checked (fixture "more") kernel/classical 426 #{["Quot" "sound"] ["Classical" "choice"] ["propext"]})
(checked (fixture "word") {} 378 #{})

;; Exercise nested computation where the family and container arities
;; differ. Change only the expected result, preserving its type.
(doseq [[name n theorem expr before after]
        [["nestedcompute" 26 "groveLeaf" 576 31 13]
         ["branch" 49 "oneLayer" 609 579 560]
         ["garden" 26 "visitTip" 587 2 1]
         ["nestedpairs" 21 "forkTips" 344 343 2]]]
  (let [g (fixture name)
        i (first (keep-indexed #(when (= expr (get %2 "ie")) %1) (:records g)))
        path [:records i "app" "arg"]]
    (checked g {} n #{})
    (check "nested result before mutation" before (get-in g path))
    (let [r (kernel/replay (assoc-in g path after))]
      (check name [:unverified (dec n) :conclusion [theorem]]
             [(:status r) (:checked r) (:reason r) (:declaration r)]))))

;; A nested auxiliary recursor over an admitted structure (Prod) reduces
;; on a neutral major premise via structure-eta projections.
(let [g (fixture "nestedpairs")
      type0 [:sort [:succ :zero]]
      prod-t [:app [:app [:const ["Prod"] [:zero :zero]] [:var 0]]
              [:app [:const ["Canopy"] []] [:var 0]]]
      from-pair (fn [x] [:app [:app [:const ["fromPair"] []] [:var 1]] x])
      mk-eta [:app [:app [:app [:app [:const ["Prod" "mk"] [:zero :zero]] [:var 1]]
                          [:app [:const ["Canopy"] []] [:var 1]]]
                    [:project ["Prod"] 0 [:var 0]]]
              [:project ["Prod"] 1 [:var 0]]]
      goal [:pi type0 [:pi prod-t
                       [:app [:app [:app [:const ["Eq"] [[:succ :zero]]] [:var 1]]
                              (from-pair [:var 0])]
                        (from-pair mk-eta)]]]
      proof [:lambda type0 [:lambda prod-t
                            [:app [:app [:const ["rfl"] [[:succ :zero]]] [:var 1]]
                             (from-pair [:var 0])]]]
      bad-goal [:pi type0 [:pi prod-t
                           [:app [:app [:app [:const ["Eq"] [[:succ :zero]]] [:var 1]]
                                  (from-pair [:var 0])]
                            [:project ["Prod"] 0 [:var 0]]]]]]
  (check "nested auxiliary recursor structure-eta reduces on neutral Prod"
         :checked (:status (kernel/replay (lean/propose g ["nestedPairEta"] [] goal proof))))
  (check "nested auxiliary recursor rejects wrong projection"
         [:unverified :conclusion ["nestedPairEtaBad"]]
         ((juxt :status :reason :declaration)
          (kernel/replay (lean/propose g ["nestedPairEtaBad"] [] bad-goal proof)))))

;; Both auxiliary recursors implement List.cons, with different motives.
(let [g (fixture "branch")
      change (fn [n path before after]
               (let [i (first (keep-indexed #(when (= n (get %2 "ie")) %1) (:records g)))
                     p (into [:records i] path)]
                 (check "constant family fixture" before (get-in g p))
                 (kernel/replay (assoc-in g p after))))]
  (check "replace recursive field by atom" :iota-equations
         (:reason (change 182 ["app" "arg"] 1 125)))
  (check "recursive domain of constant family" :unverified
         (:status (change 120 ["lam" "type"] 118 117))))

(let [g (fixture "garden")
      i (first (keep-indexed #(when (= 234 (get-in %2 ["inductive" "recs" 0 "rules" 1 "rhs"])) %1)
                             (:records g)))
      recs [:records i "inductive" "recs"]
      a (into recs [0 "rules" 1 "rhs"])
      b (into recs [1 "rules" 1 "rhs"])]
  (check "second cons equation" 283 (get-in g b))
  (check "swapped cons equations" :iota-equations
         (:reason (kernel/replay (assoc-in (assoc-in g a 283) b 234))))
  (check "duplicate motive" :nested-motives
         (:reason (kernel/replay (assoc-in g (into recs [0 "type"]) 246)))))

(def nested (fixture "nested"))
(checked nested {} 12 #{})
(def nested-row (dec (count (:records nested))))
(check "tampered auxiliary rule" :unverified
       (:status (kernel/replay (assoc-in nested [:records nested-row "inductive" "recs" 2 "rules" 0 "rhs"] 0))))

(check "streaming uses strict policy" :axiom
       (:reason (kernel/replay-file "tests/fixtures/lean/reverse.ndjson")))
(check "same result across chunk boundaries"
       (kernel/replay (fixture "functions") kernel/classical)
       (kernel/replay-file "tests/fixtures/lean/functions.ndjson" kernel/classical))
(def prime (kernel/replay-file "tests/fixtures/lean/prime.ndjson" kernel/propext))
(check "Mathlib prime dichotomy" [:checked 695 [["propext"]]]
       [(:status prime) (:checked prime) (:axioms prime)])

;; A tiny shared graph can represent an exponentially large tree.
(def doubled (reduce (fn [nodes i] (conj nodes [:app i i])) [[:sort :zero]] (range 16)))
(check "cached nodes still consume expansion budget" :expansion-budget
       (try (lean/term {:terms doubled} 16) :accepted
            (catch Exception e (:reason (ex-data e)))))

;; Identical syntax under different binders must not reuse an inferred type.
(def local-env {:defs {} :fuel (atom 100) :inferred (atom {})})
(check "first local" prop (typing/infer local-env [prop] [:var 0]))
(check "second local" [:sort [:succ :zero]]
       (typing/infer local-env [[:sort [:succ :zero]]] [:var 0]))

;; Reusing a reduction must respect the binder context and keep capture
;; avoidance when substituting the same argument at two depths.
(def heads (atom {}))
(def reduction-env {:heads heads :defs {} :ctx [] :fuel (atom 100)})
(def beta [:app [:lambda prop [:var 0]] prop])
(check "beta result" prop (conversion/whnf reduction-env beta))
(def remaining @(:fuel reduction-env))
(check "shared beta result" prop (conversion/whnf reduction-env beta))
(check "one reduction" remaining @(:fuel reduction-env))
(check "closed beta across contexts" prop (conversion/whnf (assoc reduction-env :ctx [prop]) beta))
(check "irrelevant binder costs no reduction" remaining @(:fuel reduction-env))
(let [fuel (atom 100) env {:heads (atom {}) :inferred (atom {}) :fuel fuel}
      x [:var 1] id [:lambda prop [:var 0]]
      term (reduce (fn [a _] [:app id a]) x (range 24))
      run (fn [ctx] (conversion/whnf (conversion/in-scope env ctx) term))
      other [:sort [:succ :zero]]]
  (check "free argument stays neutral" x (run [prop prop]))
  (let [before @fuel]
    (check "neutral syntax survives a change of domain" x (run [prop other prop]))
    (check "reuse beyond the closure scan limit" before @fuel))
  (check "definition under an assumption" prop (run [prop [:binding other prop]]))
  (check "new value under an assumption" other (run [prop [:binding other other]]))
  (check "a definition cannot populate the neutral entry" x (run [other prop]))
  (check "inference keeps the original domain" prop (typing/infer env [prop prop] term))
  (check "inference checks the changed domain" :argument-type
         (try (typing/infer env [prop other] term) :accepted
              (catch Exception e (:reason (ex-data e))))))
(let [open [:app [:lambda prop [:var 1]] prop]
      run (fn [value] (conversion/whnf (assoc reduction-env :ctx [[:binding prop value]]) open))]
  (check "first captured value" prop (run prop))
  (let [before @(:fuel reduction-env)]
    (check "different captured value" [:sort [:succ :zero]] (run [:sort [:succ :zero]]))
    (check "context split" true (< @(:fuel reduction-env) before))))
(check "lift by binder depth"
       [:app [:var 0] [:lambda prop [:app [:var 1] [:var 1]]]]
       (conversion/open [:app [:var 0] [:lambda prop [:app [:var 1] [:var 1]]]] [:var 0]))

;; Synthetic singleton recursor. Equal syntax for two indices can be
;; irrelevant proof evidence in one context and distinct data in another.
(let [prop [:sort :zero]
      ctor {:name ["c"] :params []
            :type [:pi prop [:app [:app [:const ["E"] []] [:var 0]] [:var 0]]]}
      rec {:kind :rec :parameters 1 :prefix 1 :major 2 :singleton-proof ctor
           :rules {["c"] [1 prop]}}
      term (conversion/apps [:const ["rec"] []] [[:var 0] [:var 1] [:var 2]])
      env {:defs {["rec"] rec} :fuel (atom 300) :heads (atom {}) :infer typing/infer}
      run (fn [e ctx t] (conversion/whnf (conversion/in-scope e ctx) t))
      proofs [[:var 2] [:var 1] prop prop]
      data [prop prop prop prop]]
  (check "equal by proof irrelevance" prop (run (dissoc env :heads) proofs term))
  (check "different data indices block elimination" term (run (dissoc env :heads) data term))
  (doseq [t [term [:app [:lambda prop [:var 0]] term]]
          [a b] [[proofs data] [data proofs]]]
    (let [cached (assoc env :heads (atom {}))]
      (doseq [ctx [a b a]]
        (check "index conversion observes the current types"
               (run (dissoc env :heads) ctx t)
               (run cached ctx t))))))

;; A closure under a lambda must lift an open substitution once, and
;; replacing the innermost binder must leave the bound variable alone.
(def node-env {:nodes {7 [1 [:lambda prop [:app [:var 1] [:var 0]]]]}})
(def handle [:shared 7 [[:var 0]] []])
(def delayed (conversion/open handle [:var 2]))
(check "shared open" [:shared 7 [[:var 2]] []] delayed)
(check "shared capture avoidance" [:lambda prop [:app [:var 3] [:var 0]]]
       (conversion/realize node-env (second delayed) (nth delayed 2) []))
(check "unknown internal handle" :invalid-shared-node
       (:reason (kernel/check prop [:shared 7 [] []])))
(check "missing substitution" :invalid-shared-node
       (try (conversion/realize node-env 7 [] []) :accepted
            (catch Exception e (:reason (ex-data e)))))

;; Under P : Prop, f : P -> P -> P and x : P, share each argument of
;; f with itself. Sixteen levels encode over 250,000 tree occurrences.
(defn binder-row [id tag domain body]
  {"ie" id tag {"name" 0 "type" domain "body" body "binderInfo" "default"}})
(defn diamond [seed]
  (lean/extend-graph (lean/empty-graph)
    (concat
      [{"in" 1 "str" {"pre" 0 "str" "diamond"}}
       {"ie" 0 "sort" 0} {"ie" 1 "bvar" 0} {"ie" 2 "bvar" 1} {"ie" 3 "bvar" 2}
       (binder-row 4 "forallE" 2 3) (binder-row 5 "forallE" 1 4)
       (binder-row 6 "forallE" 5 4)
       (binder-row 7 "forallE" 0 6)]
      (mapcat (fn [i]
                (let [id (+ 8 (* 2 i)) arg (if (zero? i) seed (dec id))]
                  [{"ie" id "app" {"fn" 2 "arg" arg}}
                   {"ie" (inc id) "app" {"fn" id "arg" arg}}]))
              (range 16))
      [(binder-row 40 "lam" 2 39) (binder-row 41 "lam" 5 40) (binder-row 42 "lam" 0 41)
       {"thm" {"name" 1 "all" [1] "levelParams" [] "type" 7 "value" 42}}])))
(checked (diamond 1) {} 1 #{})
(check "invalid shared argument" :argument-type (:reason (kernel/replay (diamond 3))))

;; Simultaneous beta reduction agrees with opening one binder at a time,
;; including outer variables, leftover binders and excess arguments.
(def triple [:lambda prop [:lambda prop [:lambda prop
                   [:app [:app [:var 2] [:var 1]] [:app [:var 0] [:var 3]]]]]])
(defn sequential-open [t args]
  (if (and (seq args) (= :lambda (first t)))
    (sequential-open (conversion/open (nth t 2) (first args)) (rest args))
    (conversion/apps t args)))
(doseq [n [1 2 3 4]]
  (let [args (take n [[:var 1] [:var 0] [:var 3] [:var 2]])
        env {:fuel (atom 10) :defs {}}]
    (check "simultaneous beta" (sequential-open triple args)
           (conversion/whnf env (conversion/apps triple args)))
    (check "one beta pass and a neutral head" 8 @(:fuel env))))

;; Specialize only the residual body of a transparent definition, before
;; entering its arguments. An argument may use the same universe name.
(let [body [:lambda [:sort u] [:lambda [:sort u]
            [:app [:app [:var 2] [:var 1]] [:sort u]]]]
      decl {:kind :def :params [["u"]] :us [u] :body body}
      env {:fuel (atom 40) :defs {["F"] decl}}
      actual [:const ["F"] [:zero]]]
  (doseq [n (range 4)]
    (let [args (take n [[:sort u] [:var 1] [:var 0]])]
      (check "residual specialization" (sequential-open (conversion/instance decl [:zero] body) args)
             (conversion/whnf env (conversion/apps actual args)))))
  (check "arity after consuming every binder" :universe-arity
         (try (conversion/whnf env (conversion/apps [:const ["F"] []] [prop prop]))
              (catch Exception e (:reason (ex-data e))))))

;; A transparent definition retains its shared nodes after admission.
;; Repeatedly take the first of two copies of the identity proposition,
;; then use the resulting definition as the type of a later theorem.
(def transparent
  (lean/extend-graph (lean/empty-graph)
    (concat
      [{"in" 1 "str" {"pre" 0 "str" "IdentityType"}}
       {"in" 2 "str" {"pre" 0 "str" "identityProof"}}
       {"ie" 0 "sort" 0} {"ie" 1 "bvar" 0} {"ie" 2 "bvar" 1}
       (binder-row 3 "forallE" 1 2) (binder-row 4 "forallE" 0 3)
       (binder-row 5 "lam" 0 2) (binder-row 6 "lam" 0 5)
       (binder-row 7 "lam" 1 1) (binder-row 8 "lam" 0 7)]
      (mapcat (fn [i]
                (let [id (+ 9 (* 2 i)) arg (if (zero? i) 4 (dec id))]
                  [{"ie" id "app" {"fn" 6 "arg" arg}}
                   {"ie" (inc id) "app" {"fn" id "arg" arg}}]))
              (range 16))
      [{"def" {"name" 1 "all" [1] "levelParams" [] "type" 0 "value" 40
               "hints" "abbrev" "safety" "safe"}}
       {"ie" 41 "const" {"name" 1 "us" []}}
       {"thm" {"name" 2 "all" [2] "levelParams" [] "type" 41 "value" 8}}])))
(checked transparent {} 2 #{})

;; The template has its own universe parameters. A caller may supply a
;; free variable whose universe has the very same spelling.
(def universe-node {:nodes {9 [1 [:app [:sort u] [:var 0]] {:params [["u"]] :us [u]}]}})
(check "specialize before substitution" [:app [:sort :zero] [:sort u]]
       (conversion/realize universe-node 9 [[:sort u]] [:zero]))

;; Resource policy is caller-owned. An elevated budget cannot authorize
;; an axiom. Invalid limits fail before any declaration is admitted.
(check "minimum budget" :reduction-budget (:reason (kernel/replay g kernel/propext 1)))
(check "invalid budget" :invalid-reduction-limit
       (:reason (kernel/replay-file "tests/fixtures/lean/reverse.ndjson" kernel/propext 1000001)))
(check "larger budget still rejects propext" :axiom (:reason (kernel/replay g {} 150000)))

;; Sparse closures keep only referenced free variables. Nested binders,
;; repeated uses and previously compacted handles must round-trip.
(def sparse [:lambda [:var 9] [:app [:var 0] [:shared 8 [[:var 3] [:var 10]] []]]])
(def captured (conversion/capture sparse))
(check "only used slots" [[:var 9] [:var 2]] (second captured))
(check "sparse capture round trip" sparse
       (conversion/realize {:nodes {6 [2 (first captured) {:params [] :us []}]}}
                           6 (second captured) []))

;; Rejected declarations cannot be used by the rest of a library audit.
;; Independent declarations after the first rejection remain checkable.
(def inventory (atom []))
(def audit (kernel/audit-file "tests/fixtures/lean/functions.ndjson" {} 30000
                              #(swap! inventory conj %)))
(check "complete partial inventory" [:unverified 60 48 2 10]
       (mapv #(get audit %) [:status :total :checked :failed :dependent]))
(check "one verdict for every name" 60 (count (set (map :name @inventory))))
(check "denied dependencies"
       #{["propext"] ["Quot" "sound"]}
       (set (map :name (filter #(= :failed (:status %)) @inventory))))
(check "independent after rejection" :checked
       (:status (first (filter #(= ["Eq" "casesOn"] (:name %)) @inventory))))
(check "denied axiom stays absent" ["Quot" "sound"]
       (:dependency (first (filter #(= ["funext"] (:name %)) @inventory))))
(check "reporting failure aborts"
       :sink-error
       (try (kernel/audit-file "tests/fixtures/lean/acc.ndjson" {} 30000
                               (fn [_] (throw (ex-info "stop" {:reason :sink-error}))))
            :continued
            (catch Exception e (:reason (ex-data e)))))
(check "audit agrees on accepted library" [:checked 60 0 0]
       (let [a (kernel/audit-file "tests/fixtures/lean/functions.ndjson" kernel/classical 30000 identity)]
         (mapv #(get a %) [:status :checked :failed :dependent])))
(check "empty group fails" :invalid-group
       (:reason (kernel/replay (update g :records conj
                          {"inductive" {"types" [] "ctors" [] "recs" []}}) kernel/propext)))

;; Here Nat is the type of polymorphic identity functions. Successor
;; is identity, so first projection satisfies both addition equations.
(let [g (fixture "look")
      last-row (dec (count (:records g)))
      result (kernel/replay g)]
  (check "unrelated polymorphic addition" [:checked 4 #{}]
         [(:status result) (:checked result) (set (:arithmetic result))])
  (check "unary function at binary type" :conclusion
         (:reason (kernel/replay (assoc-in g [:records last-row "def" "value"] 10)))))

(let [n [:const ["Nat"] []] add ["Nat" "add"]
      env {:fuel (atom 200) :arithmetic #{}
           :defs {["Nat" "zero"] {:kind :def :params [] :type n :body [:const ["point"] []]}
                  ["Nat" "succ"] {:kind :def :params [] :type [:pi n n] :body [:lambda n [:var 0]]}
                  add {:kind :def :params [] :type [:pi n [:pi n n]]
                       :body [:lambda n [:lambda n [:var 1]]]}}}]
  (check "no arithmetic without constructors" #{} (:arithmetic (conversion/enable-arithmetic env add))))

;; Accelerate only after checking the defining equations on open terms.
(def primitives (fixture "primitives"))
(def arithmetic (kernel/replay primitives))
(check "closed subtraction and equality"
       [:checked 41 #{["Nat" "sub"] ["Nat" "beq"]}]
       [(:status arithmetic) (:checked arithmetic) (:arithmetic arithmetic)])
(defn change-node [proof id field value]
  (let [row (first (keep-indexed #(when (= id (get %2 "ie")) %1) (:records proof)))]
    (assoc-in proof (into [:records row] field) value)))
;; The first projection has the correct type for subtraction. Its body
;; cannot justify using the host subtraction operation.
(def projection-sub (change-node primitives 362 ["lam" "body"] 2))
(check "the primitive name grants no authority" :conclusion
       (:reason (kernel/replay projection-sub)))
(check "wrong numerical conclusion" :conclusion
       (:reason (kernel/replay (change-node primitives 389 ["natVal"] "7"))))

;; Cache IDs are local to a fixed declaration. Calling back into inference
;; under a different binder must obtain the new context even if an outer
;; ID is present. Saturation may prevent reuse but never change a type.
(def scoped (assoc local-env :scope-id 0))
(check "callback enters its own scope" [:sort [:succ :zero]]
       (typing/infer scoped [[:sort [:succ :zero]]] [:var 0]))
(def rotating (atom {}))
(def outer-id (memo/scope! rotating [prop]))
(doseq [i (range 6000)] (memo/remember! rotating [:sample i] i))
(check "old entry evicted" nil (memo/lookup rotating [:sample 0]))
(check "previous generation retained" 4000 (memo/lookup rotating [:sample 4000]))
(check "current generation retained" 5999 (memo/lookup rotating [:sample 5999]))
(check "evicted scope ID stays retired" false (= outer-id (memo/scope! rotating [prop])))
(check "bounded context cache" true (<= (memo/entries rotating) 4096))
(check "absent head stays absent" nil (memo/promote! rotating [:sample 0]))
(check "read through prior generation" 4000 (memo/promote! rotating [:sample 4000]))
(doseq [i (range 6000 6200)] (memo/remember! rotating [:sample i] i))
(check "hot head retained" 4000 (memo/lookup rotating [:sample 4000]))
(check "cold neighbor retired" nil (memo/lookup rotating [:sample 3999]))
(check "bounded after promotion" true (<= (memo/entries rotating) 4096))
(check "outer scope after rotation" [:pi prop prop]
       (typing/infer (assoc scoped :inferred rotating) [] [:lambda prop [:var 0]]))

;; Quarantining a forbidden axiom must not make a use of it admissible.
(def missing-path "tests/fixtures/lean/missing.ndjson")
(def missing (fixture "missing"))
(def without-sorry (update missing :records #(vec (remove (fn [row] (get row "axiom")) %))))
(def sorry-events (atom []))
(def sorry-audit (kernel/audit-file missing-path kernel/classical 30000 #(swap! sorry-events conj %)))
(check "sorry policy" [:unverified 4 1 1 []]
       (mapv #(get sorry-audit %) [:status :checked :failed :dependent :axioms]))
(check "sorry dependency" ["sorryAx"] (:dependency (last @sorry-events)))
(check "fresh sorry reference" :unknown-constant
       (:reason (kernel/replay without-sorry kernel/classical)))

;; Comparing partially applied overloads must not eta-expand the Nat
;; relation on a fresh String.Pos.Raw variable. Full applications agree.
(def rawle (fixture "rawle"))
(checked rawle {} 24 #{})
(check "comparison with repeated left operand" :conclusion
       (:reason (kernel/replay (change-node rawle 224 ["app" "arg"] 12))))
(let [g (fixture "fieldless")]
  (checked g {} 12 #{})
  (check "one field rules out empty eta" :conclusion
         (:reason (kernel/replay (change-node g 108 ["app" "arg"] 3)))))
(let [token [:const ["Token"] []]
      a [:app token prop] b [:app token [:pi prop prop]]
      env {:defs {["Token"] {:params [] :parameters 1 :single ["mk"]
                             :type [:pi [:sort [:succ :zero]] [:sort [:succ :zero]]]}
                  ["mk"] {:fields 0}}
           :ctx [a a b] :infer typing/infer :fuel (atom 1000)}]
  (check "same empty type" true (conversion/equal? env [:var 0] [:var 1]))
  (check "empty types with different parameters" false
         (boolean (conversion/equal? env [:var 0] [:var 2]))))

(def eta-env {:defs {} :fuel (atom 1000) :ctx [[:pi prop prop]] :infer typing/infer})
(check "eta at a matching domain" true
       (conversion/equal? eta-env [:lambda prop [:app [:var 1] [:var 0]]] [:var 0]))
(check "eta at the wrong domain" false
       (boolean (conversion/equal? eta-env [:lambda [:sort [:succ :zero]] prop] [:var 0])))
;; Keep the eta body fixed. Only its declared domain changes.
(let [p [:sort :zero] bot [:pi p [:var 0]] body [:app [:var 1] [:var 0]]
      env {:defs {} :ctx [[:pi bot bot]] :infer typing/infer :fuel (atom 1000)}
      f [:var 0] good [:lambda bot body] changed [:lambda p body]
      compare-pair (fn [[a b]]
                     (try (boolean (conversion/equal? env a b))
                          (catch Exception e (:reason (ex-data e)))))]
  (check "eta domain agreement in both orientations" [true true :argument-type :argument-type]
         (mapv compare-pair [[good f] [f good] [changed f] [f changed]])))
(check "malformed inner application" :term-shape
       (:reason (kernel/check prop [:app [:app ident prop :extra] prop])))

;; Delayed opening starts over when a substituted result exposes another
;; product. Exercise nonzero start and simultaneous open under a binder.
(def args [[:var 8] [:var 1] [:var 0]])
(def pending [:lambda [:var 2] [:app [:app [:var 2] [:var 1]] [:var 0]]])
(check "caller arguments do not capture one another"
       (conversion/open (nth (conversion/open [:lambda prop pending] [:var 1]) 2) [:var 0])
       (conversion/instantiate pending args 1 3))

;; Locals are interpreted in their defining scope. Nested aliases must
;; cross both another let and a lambda without capturing the argument.
(let [prop [:sort :zero] type [:sort [:succ :zero]]
      goal [:pi prop [:pi [:var 0] [:var 1]]]
      proof [:lambda prop [:let prop [:var 0]
                            [:let prop [:var 0] [:lambda [:var 0] [:var 0]]]]]
      env {:fuel (atom 10) :heads (atom {})}
      alias (fn [v] (conversion/whnf (assoc env :ctx [[:binding type v]]) [:var 0]))]
  (check "nested alias" :checked (:status (kernel/check goal proof)))
  (check "bad alias" :let-value
         (:reason (kernel/check prop [:let type prop [:let prop [:var 0] [:var 0]]])))
  (check "first definition" prop (alias prop))
  (check "distinct definitions with identical domains" [:pi prop prop] (alias [:pi prop prop]))
  (check "lift an outer alias under a binder" [:var 2]
         (conversion/whnf (assoc env :ctx [prop [:binding prop [:var 0]] prop]) [:var 1]))
  (let [fuel @(:fuel env) neutral [:app [:var 0] [:var 1]]]
    (check "neutral application" neutral (conversion/whnf env neutral))
    (check "no reduction for a neutral application" fuel @(:fuel env))))

;; Full substitution into the proof body would create 2^36 uses of x.
;; In the context every definition is checked once against P.
(defn local-diamond [seed]
  (let [prop [:sort :zero] fn-type [:pi [:var 0] [:pi [:var 1] [:var 2]]]
        goal [:pi prop [:pi fn-type [:pi [:var 1] [:var 2]]]]
        body (reduce (fn [rest i]
                       (let [arg (if (zero? i) seed [:var 0])]
                         [:let [:var (+ i 2)] [:app [:app [:var (inc i)] arg] arg] rest]))
                     [:var 0] (reverse (range 36)))]
    (kernel/check goal [:lambda prop [:lambda fn-type [:lambda [:var 1] body]]])))
(check "bounded local diamond" :checked (:status (local-diamond [:var 0])))
(check "ill-typed diamond seed" :argument-type (:reason (local-diamond [:var 1])))

;; Unlike local-diamond, the last variable here escapes in the result
;; type. Check a small instance and stop before unfolding 2^36 leaves.
(let [p [:sort :zero] f [:pi p [:pi p p]]
      double (fn [x] [:app [:app [:var 1] x] x])
      t (double (double [:var 0]))
      goal [:pi f [:pi p [:pi t (conversion/lift t 1)]]]
      proof (fn [n]
              (let [body (reduce (fn [rest i]
                                   [:let p [:app [:app [:var (inc i)] [:var 0]] [:var 0]] rest])
                                 [:lambda [:var 0] [:var 0]] (reverse (range n)))]
                [:lambda f [:lambda p body]]))]
  (check "dependent local substitution" :checked (:status (kernel/check goal (proof 2))))
  (check "bounded escaping local" :expansion-budget (:reason (kernel/check goal (proof 36)))))

;; Substitution budgets count syntactic uses, including repeated edges
;; into the same value and variable arguments of nested handles.
(let [pair [:app [:var 0] [:var 0]]
      repeat-pair (fn [t] [:app t t])
      big (nth (iterate repeat-pair [:var 0]) 14)
      rejected (fn [f] (try (f) nil (catch Exception e (:reason (ex-data e)))))
      env {:nodes {7 [2 [:app [:var 0] [:var 1]] {:params [] :us []}]
                   8 [1 [:shared 7 [[:var 0] [:var 0]] []] {:params [] :us []}]}}]
  (check "closure slots in forward order" [:app [:var 4] [:var 3]]
         (conversion/realize env 7 [[:var 4] [:var 3]] []))
  (check "telescope arguments in reverse order" [:app [:var 3] [:var 4]]
         (conversion/instantiate [:app [:var 0] [:var 1]] [prop [:var 4] [:var 3]] 1 3))
  (check "unused large argument" prop (conversion/open prop big))
  (check "bounded telescope" :expansion-budget
         (rejected #(conversion/instantiate pair [prop big] 0 2)))
  (check "bounded closure bindings" :expansion-budget
         (rejected #(conversion/realize env 8 [big] []))))

;; A : Type, f : A -> A -> A, x : A, Q : A -> Prop,
;; k : (y : A) -> Q (tree f 7 y). Applying k to tree f 7 x
;; would materialize 65,533 occurrences in the index alone.
(let [tree (fn [f x] (nth (iterate (fn [v] [:app [:app f v] v]) x) 7))
      f [:var 3] x [:var 2] arg (tree f x)
      k [:pi [:var 3] [:app [:var 1] (tree [:var 3] [:var 0])]]
      ctx [k [:pi [:var 2] [:sort :zero]] [:var 1]
           [:pi [:var 0] [:pi [:var 1] [:var 2]]] [:sort [:succ :zero]]]
      table (atom {})
      env {:fuel (atom 10000) :inferred (atom {}) :heads (atom {})
           :redexes table :nodes {7 [2 (tree [:var 1] [:var 0]) {:params [] :us []}]}}
      handle [:shared [:beta 0] [f x] []]
      index (tree f handle)
      goal [:app [:var 1] index]
      result (typing/infer env ctx [:app [:var 0] arg])
      scope (conversion/in-scope (assoc env :infer typing/infer) ctx)
      rejected (fn [thunk] (try (thunk) nil (catch Exception e (:reason (ex-data e)))))]
  (doseq [i (range (count ctx))]
    (typing/universe env (subvec ctx (inc i)) (nth ctx i)))
  (check "dependent result remains shared" goal result)
  (check "agrees with beta reduction" true
         (conversion/equal? scope result
           [:app [:var 1] [:app [:lambda [:var 4] (tree [:var 4] [:var 0])] arg]]))
  (check "cannot drop the repeated index" false
         (boolean (conversion/equal? scope result [:app [:var 1] arg])))
  (check "same index in forward slot order" index
         (conversion/realize env 7 [arg f] []))
  (check "substitution when leaving a dependent let" goal
         (typing/infer env ctx [:let [:var 4] arg [:app [:var 1] [:var 0]]]))
  (check "zeta reduction with a repeated parameter" index
         (conversion/whnf scope [:let [:var 4] arg (tree [:var 4] [:var 0])]))
  (check "template reused" 1 (count @table))
  (check "index has type A" [:var 4] (typing/infer env ctx index))
  (check "reconstructed family has sort Prop" [:sort :zero] (typing/infer env ctx goal))
  (check "caller bindings recovered" arg (conversion/realize env [:beta 0] [f x] []))
  (check "same argument under a binder" (conversion/lift arg 1)
         (conversion/realize env [:beta 0] [[:var 4] [:var 3]] []))
  (check "slice excludes adjacent arguments" index
         (conversion/instantiate env (tree [:var 4] [:var 0]) [f arg x] 1 2))
  (check "missing forward slot" :invalid-shared-node
         (rejected #(conversion/realize env 7 [arg] [])))
  (check "malformed function argument" :argument-type
         (rejected #(typing/infer env ctx [:app [:var 0] f])))
  (check "no handle escapes the judgment" :invalid-shared-node
         (rejected #(typing/infer (assoc env :redexes (atom {}) :inferred (atom {}) :heads (atom {})) ctx goal))))

;; Count only occurrences of the enclosing let. A division head affects
;; evaluation order only. Its actual definition still supplies the result.
(let [nat [:const ["Nat"] []] zero [:const ["Nat" "zero"] []]
      one [:app [:const ["Nat" "succ"] []] zero]
      pair (fn [x y] [:app [:app [:const ["pair"] []] x] y])
      id [:lambda nat [:var 0]]
      value [:app id one]
      quotient [:app [:const ["HDiv" "hDiv"] []] zero]
      env {:defs {["Nat" "zero"] {:kind :ctor :type nat}
                  ["Nat" "succ"] {:kind :ctor :type [:pi nat nat]}
                  ["HDiv" "hDiv"] {:kind :def :params [] :body [:lambda nat one]}}}
      run (fn [arg body] (conversion/whnf (assoc env :fuel (atom 50)) [:let nat arg body]))
      n [:nat "1"] x [:var 0] y [:var 1]]
  (check "share recursive value" (pair n n) (run value (pair x x)))
  (check "under binder" (pair n [:lambda nat n]) (run value (pair x [:lambda nat y])))
  (check "through slot" (pair n [:shared 7 [n] []]) (run value (pair x [:shared 7 [x] []])))
  (check "shadowed" (pair value [:lambda nat x]) (run value (pair x [:lambda nat x])))
  (check "division obeys body" (pair n zero) (run quotient (pair x zero)))
  (check "unused division stays lazy" nat
         (conversion/whnf (assoc env :fuel (atom 3)) [:let nat quotient nat]))
  (check "single occurrence" (pair value nat) (run value (pair x nat)))
  (let [neutral [:app id x]]
    (check "unresolved value retains scope" (pair neutral [:lambda nat [:app id y]])
           (run neutral (pair x [:lambda nat y]))))
  (check "no literal without constructors" (pair value value)
         (conversion/whnf {:fuel (atom 50)} [:let nat value (pair x x)]))
  (let [deep (reduce (fn [t _] (pair t nat)) (pair x x) (range 260))]
    (check "deep uses under applications" (conversion/open deep n) (run value deep))))

;; Open a beta redex whose ordinary result would contain 65,537
;; occurrences. The head stays neutral so we can inspect the closures.
(let [tree (fn [n x] (nth (iterate (fn [v] [:app v v]) x) n))
      arg (tree 8 [:var 0])
      term (fn [v] [:app [:lambda prop [:app [:var 2] (tree 7 [:var 0])]] v])
      table (atom {})
      env {:fuel (atom 100) :redexes table}
      result (conversion/whnf env (term arg))
      handle [:shared [:beta 0] [[:var 0]] []]
      rejected (fn [f] (try (f) nil (catch Exception e (:reason (ex-data e)))))]
  (check "bounded beta result" [:app [:var 1] (tree 7 handle)] result)
  (check "one argument stored once" 1 (count @table))
  (let [shifted (tree 8 [:var 1])
        ref [:shared [:beta 0] [[:var 1]] []]
        other (tree 8 [:app [:var 0] [:var 1]])]
    (check "same template with another caller binding" [:app [:var 1] (tree 7 ref)]
           (conversion/whnf env (term shifted)))
    (check "reuse keeps caller binding" shifted (conversion/whnf env ref))
    (check "one entry for both scopes" 1 (count @table))
    (check "distinct templates never alias" [:app [:var 1] (tree 7 [:shared [:beta 1] [[:var 0] [:var 1]] []])]
           (conversion/whnf env (term other)))
    (check "a full table can reuse an existing template" result
           (conversion/whnf (assoc env :redexes
                                   (atom (merge @table (zipmap (range 62) (range 62)))))
                            (term arg))))
  (check "instantiate in original scope" arg (conversion/whnf env handle))
  (check "instantiate under fresh binder" (tree 8 [:var 1])
         (conversion/whnf env (conversion/lift handle 1)))
  (check "no sharing across judgments" :invalid-shared-node
         (rejected #(conversion/whnf (assoc env :redexes (atom {})) handle)))
  (check "oversized argument stays bounded" :expansion-budget
         (rejected #(conversion/whnf env (term (tree 15 [:var 0])))))
  (check "finite storage for delayed beta arguments" :expansion-budget
         (rejected #(conversion/whnf (assoc env :redexes (atom (zipmap (range 64) (range 64))))
                                     (term arg)))))

;; A retry can have many unused arguments. Only the innermost variable
;; occurs under the binder. Exercise both orders and a nonzero offset.
(let [tree (fn [n x] (nth (iterate (fn [v] [:app v v]) x) n))
      filler (mapv (fn [i] [:app [:nat (str i)] [:var 0]]) (range 64))
      arg (tree 8 [:var 0])
      body [:lambda [:sort :zero] (tree 7 [:var 1])]
      result [:lambda [:sort :zero] (tree 7 [:shared [:beta 0] [[:var 1]] []])]]
  (doseq [forward? [false true]]
    (let [table (atom {})
          env {:redexes table :nodes {7 [65 body {:params [] :us []}]}}
          value (if forward?
                  (conversion/realize env 7 (into [arg] filler) [])
                  (conversion/instantiate env body (into [[:var 1]] (conj filler arg)) 1 66))]
      (check "only the live slot is suspended" result value)
      (check "unused slots cost no storage" 1 (count @table))
      (check "retained slot lifts under binder" (tree 8 [:var 1])
             (conversion/realize env [:beta 0] [[:var 1]] [])))))

;; Delta reduction may expose a lambda telescope. Compare every prefix
;; and an oversaturated call with explicit one-at-a-time substitution.
(doseq [n [0 1 2 3 4]]
  (let [args (vec (take n [[:var 1] [:var 0] [:var 3] [:var 2]]))
        env {:fuel (atom 10) :defs {["test"] {:kind :def :params [] :body triple}}}]
    (check "unfold and apply" (sequential-open triple args)
           (conversion/whnf env (conversion/apps [:const ["test"] []] args)))
    (check "single unfolding pass plus resulting head" 8 @(:fuel env))))

;; Equivalent open syntax may have different wire IDs and variables.
;; The handle must distinguish its substitutions and its declaration.
(let [nodes (atom {})
      builder (fn [name] (conversion/node-builder nodes {:name [name] :params [] :us []}))
      share (builder "first")
      body [:app [:var 4] [:var 1]]
      shifted [:app [:var 2] [:var 5]]
      a (share 10 5 body)
      b (share 11 6 shifted)
      repeated (share 12 5 [:app [:var 4] [:var 4]])
      other ((builder "second") 10 5 body)
      expand (fn [[_ id args us]] (conversion/realize {:nodes @nodes} id args us))]
  (check "one reusable template" (second a) (second b))
  (check "distinct bindings" [body shifted] [(expand a) (expand b)])
  (check "repeated variable has different syntax" false (= (second a) (second repeated)))
  (check "declaration-local sharing" false (= (second a) (second other)))
  (check "template inventory" 3 (count @nodes)))

;; For f : Prop -> Prop and distinct P Q : Prop, f^10 P and f^10 Q
;; remain different. Repeating failed congruence after an unchanged
;; head used to invoke the inference callback 4,094 times.
(let [calls (atom 0)
      env {:ctx [[:pi prop prop] prop prop] :fuel (atom 500) :inferred (atom {})
           :infer (fn [e gamma t] (swap! calls inc) (typing/infer e gamma t))}
      nest (fn [v] (nth (iterate (fn [t] [:app [:var 0] t]) [:var v]) 10))]
  (check "nested neutral mismatch" false (boolean (conversion/equal? env (nest 1) (nest 2))))
  (check "linear inference on unchanged heads" true (<= @calls 22)))

;; Do not compare a partially applied function once per prefix.
(let [env {:fuel (atom 40)}
      f [:var 0] x [:var 1] y [:var 2] id [:lambda prop [:var 0]]
      long (fn [arg] (conversion/apps f (cons arg (repeat 1024 x))))
      choose (fn [a b] (conversion/apps [:lambda prop [:lambda prop [:var 0]]] [a b]))]
  (check "deep common spine" true (conversion/equal? env (long x) (long [:app id x])))
  (check "discard first argument" true (conversion/equal? env (choose x y) (choose y y)))
  (check "keep second argument" false (boolean (conversion/equal? env (choose x x) (choose x y))))
  (check "different spine lengths" false
         (boolean (conversion/equal? env [:app f x] [:app [:app f x] x]))))

;; Conversion must still retry congruence when reduction changes the head.
(let [p [:sort :zero] constant [:lambda p [:app [:var 3] [:app [:lambda p [:var 2]] [:var 0]]]]
      env {:ctx [p p [:pi p p]] :fuel (atom 30)}]
  (check "definition erases differing arguments" true
         (conversion/equal? env [:app constant [:var 0]] [:app constant [:var 1]])))

;; x : P := y, y : P, P : Prop with unrelated intervening binders.
;; The closure only names x. Both its value and type need older locals.
(let [ctx [[:binding [:var 3] [:var 1]] prop [:var 1] prop prop]
      cache (atom {})
      env {:fuel (atom 100) :support cache :inferred (atom {})
           :nodes {1 [1 [:var 0] {:params [] :us []}]
                   2 [2 [:lambda [:var 1] [:var 1]] {:params [] :us []}]}}
      arg [[:var 0]]
      x [:shared 1 arg []]
      lam [:shared 2 [[:var 0] [:var 4]] []]]
  (check "transitive local support"
         [[[:binding [:var 1] [:var 0]] [:var 0] prop] arg [0 2 4]]
         (conversion/restrict cache ctx arg))
  (check "restore result index" [:var 4] (typing/infer env ctx x))
  (check "weaken under a binder" [:pi [:var 4] [:var 5]] (typing/infer env ctx lam))
  (check "use original scope for computed arguments" nil
         (conversion/restrict cache ctx [[:app [:var 1] [:var 0]]]))
  (check "reject out of scope capture" :scope
         (try (typing/infer env ctx [:shared 1 [[:var 5]] []]) nil
              (catch Exception e (:reason (ex-data e)))))
  (check "no dropped dependencies" nil
         (conversion/restrict cache [[:var 0] prop] arg))
  (check "reject invalid weakening" :scope
         (try (conversion/weaken [:var 1] [0]) nil
              (catch Exception e (:reason (ex-data e))))))

;; Reconstruct each retained entry in its original tail. A definition
;; has a value as well as a type. The restoration map skips younger
;; locals on both sides, including the entry whose type we restore.
(defn restored-scope? [ctx args [small inputs slots]]
  (and (= (count slots) (count small))
       (= slots (vec (sort (set slots))))
       (= args (mapv #(conversion/weaken % slots) inputs))
       (every? (fn [j]
                 (let [i (nth slots j)
                       tail (mapv #(- % (inc i)) (drop (inc j) slots))
                       entry (nth small j)
                       restore #(conversion/weaken % tail)]
                   (= (nth ctx i)
                      (if (= :binding (first entry))
                        [:binding (restore (second entry)) (restore (nth entry 2))]
                        (restore entry)))))
               (range (count slots)))))

(let [ctx [[:binding [:var 3] [:var 1]] [:sort [:succ :zero]] [:var 1]
           [:sort [:succ [:succ :zero]]] prop]
      args [[:var 0] [:var 4]]
      plan (conversion/restrict (atom {}) ctx args)]
  (check "two omitted locals" true (restored-scope? ctx args plan))
  (check "changed definition value" false
         (restored-scope? (assoc-in ctx [0 2] [:var 0]) args plan))
  (check "wrong retained entry" false
         (restored-scope? ctx args (assoc plan 2 [0 1 4])))
  (check "wrong input variable" false
         (restored-scope? ctx [[:var 0] [:var 3]] plan)))

;; Compare against direct inference with 64 placements of unused locals.
;; All cases reuse the same caches, including the reindexed result type.
(let [env {:fuel (atom 1000) :support (atom {}) :inferred (atom {})
           :nodes {1 [2 [:lambda [:var 1] [:var 1]] {:params [] :us []}]}}]
  (doseq [i (range 4) j (range 4) k (range 4)]
    (let [ctx (vec (concat (repeat i prop)
                           [[:binding [:var (+ j k 1)] [:var j]]]
                           (repeat j prop) [[:var k]] (repeat k prop) [prop]))
          p (+ i j k 2)
          direct [:lambda [:var p] [:var (inc i)]]
          closure [:shared 1 [[:var i] [:var p]] []]]
      (let [args (nth closure 2) plan (conversion/restrict (:support env) ctx args)]
        (check "restrict exactly when gaps exist" (pos? (+ i j k)) (some? plan))
        (when plan (check "restored compact context" true (restored-scope? ctx args plan))))
      (check (str "scope gaps " [i j k])
             (typing/infer {:fuel (atom 100)} ctx direct)
             (typing/infer env ctx closure)))))
