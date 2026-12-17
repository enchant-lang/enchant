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

;; Keep enough information to investigate a failed inventory without
;; emitting an unbounded term or changing the status of dependents.
(let [events (atom [])
      report (kernel/audit-file "tests/fixtures/lean/reverse.ndjson" kernel/propext 1
                                #(swap! events conj %))
      event (first (filter #(= ["List" "below"] (:name %)) @events))]
  (check "resource failure is unverified" :unverified (:status report))
  (check "budget diagnostic" [:failed :reduction-budget 1]
         (mapv #(get event %) [:status :reason :group-steps]))
  (check "working set recorded" true (pos? (get-in event [:cache-entries :inference])))
  (check "closed comparison count reported" 0 (get-in event [:cache-entries :equations]))
  (check "omit failing term" nil (:term event)))

;; Traversal visits shared nodes once in left-to-right postorder.
;; Compute a height without ever building the expanded expression.
(let [g {:terms (reduce (fn [xs i] (conj xs [:app i i])) [prop] (range 512))}
      visits (atom 0)
      height (lean/term-reader g (fn [_ _ children _]
                                   (swap! visits inc)
                                   (inc (reduce max 0 children))))
      reject (fn [graph id] (try (lean/term graph id) nil
                                 (catch Exception e (:reason (ex-data e)))))]
  (check "deep indexed DAG" 513 (height 512))
  (check "reuse root in same graph" 257 (height 256))
  (check "one visit per expression" 513 @visits)
  (check "cyclic hand-built graph" :reference (reject {:terms [[:app 0 0]]} 0))
  (check "forward edge" :reference (reject {:terms [[:app 1 1] prop]} 0))
  (check "raw depth still bounded" :depth-budget
         (reject {:terms (reduce (fn [xs i] (conj xs [:lambda 0 i])) [prop] (range 256))} 256)))

(let [bind (fn [op body] (reduce (fn [x _] [op prop x]) body (range 150)))
      goal (bind :pi prop)]
  (check "long binder prefix" :checked (:status (kernel/check goal (bind :lambda [:var 149]))))
  (check "scope at end of long prefix" :scope (:reason (kernel/check goal (bind :lambda [:var 150]))))
  (check "malformed inner lambda" :term-shape (:reason (kernel/check goal (bind :lambda [:lambda prop]))))
  (check "malformed inner product" :term-shape
         (:reason (kernel/check (bind :pi [:pi prop]) (bind :lambda [:var 0])))))

;; Charge 24,999 nodes twice plus the application and projection. Both
;; copies are the same object. The last unit of fuel must remain usable.
(let [pair (fn [x y] [:app x y])
      tree (fn [n] (nth (iterate #(pair % %) [:var 0]) n))
      ;; 12,500 leaves decomposed into complete binary subtrees.
      arg (reduce pair (map tree [13 12 7 6 4 2]))
      body [:project ["P"] 0 (pair [:var 0] [:var 0])]
      bigger [:project ["P"] 0 body]]
  (check "substitution at 50000" [:project ["P"] 0 (pair arg arg)] (conversion/open body arg))
  (check "substitution at 50001" :expansion-budget
         (try (conversion/open bigger arg) :accepted
              (catch Exception e (:reason (ex-data e))))))

;; Force nested projections without spending the host call stack. A
;; neutral major must restore each original projection unchanged.
(let [box ["Box"] ctor [:const ["Box" "mk"] []] inner [:var 0]
      many (fn [f t] (reduce (fn [x _] (f x)) t (range 500)))
      project (fn [t] (many #(vector :project box 0 %) t))
      closed (project (many #(vector :app ctor %) inner))
      stuck (project inner)
      env {:defs {box {:projection-ctor ["Box" "mk"] :parameters 0}} :fuel (atom 1001)}]
  (check "deep projection" inner (conversion/whnf env closed))
  (check "charge descent and resumed heads" 1 @(:fuel env))
  (check "stuck projection" stuck (conversion/whnf (assoc env :fuel (atom 501)) stuck))
  (check "projection cannot spend the last step" :reduction-budget
         (try (conversion/whnf (assoc env :fuel (atom 1000)) closed) :accepted
              (catch Exception e (:reason (ex-data e))))))

;; The traversal stack must cover both the term and the caller's argument.
;; Check every binder domain on the way back to the innermost application.
(let [n 600
      wrap (fn [t] (reduce (fn [body i]
                             (let [domain [:var (- n i 1)]]
                               (case (mod i 3)
                                 0 [:lambda domain body]
                                 1 [:pi domain body]
                                 2 [:let domain domain body])))
                           t (range n)))
      term (wrap [:shared 9 [[:var n] [:var (dec n)] [:var (inc n)]] [:zero]])
      value [:app [:var 1] [:var 0]]
      opened (conversion/open term value)
      result (reduce (fn [t i]
                       (let [x [:app [:var (inc i)] [:var i]]]
                         (check "substitute domain at parent depth" x (second t))
                         (when (= :let (first t))
                           (check "substitute value at parent depth" x (nth t 2)))
                         (last t)))
                     opened (range n))]
  (check "deep shared bindings"
         [:shared 9 [[:app [:var (inc n)] [:var n]] [:var (dec n)] [:var n]] [:zero]]
         result)
  (check "deep argument preserves free indices" [[:var 0] [:var 1]]
         (second (conversion/capture (conversion/open [:var 0] term))))
  (check "empty shared template stays closed" [:shared 5 [] []]
         (conversion/open [:shared 5 [] []] term)))

;; Both subterms fit the ordinary reader. Opening the second domain
;; under the first argument would duplicate it past 50,000 occurrences.
(let [rows (:records (fixture "holder"))
      change (fn [id value]
               (kernel/replay {:records (mapv #(if (= id (get % "ie"))
                                                 (assoc-in % ["app" "arg"] value) %) rows)}))]
  (checked {:records rows} {} 5 #{})
  (check "bad domain after delayed substitution" :argument-type (:reason (change 50 0)))
  (check "statement handles never excuse a wrong conclusion" :conclusion
         (:reason (kernel/replay {:records (assoc-in rows [(dec (count rows)) "thm" "value"] 1)}))))

;; Append a theorem whose statement expands beyond 50,000 nodes. The
;; primitives fixture supplies Eq Nat (376), Nat.sub (377), rfl Nat
;; (395) and a literal (389). Each subtraction uses both previous edges.
(let [source (:records (fixture "primitives"))
      app (fn [i f a] {"ie" i "app" {"fn" f "arg" a}})
      name-row (fn [id label] {"in" id "str" {"pre" 0 "str" label}})
      theorem (fn [id v] {"thm" {"all" [id] "levelParams" [] "name" id "type" 569 "value" v}})
      tree (reduce (fn [rows i]
                     (let [prior (if (= i 538) 389 (dec i))]
                       (conj rows (app i 377 prior) (app (inc i) i prior))))
                   source (range 538 568 2))
      prefix (conj tree (name-row 183 "largeStatement")
                   (app 568 376 567) (app 569 568 567) (app 570 395 567))
      rows (conj prefix (theorem 183 570))
      use (conj rows (name-row 184 "consumer")
                {"ie" 571 "const" {"name" 183 "us" []}} (theorem 184 571))
      path (str (ec.sys/tmp-dir) "/large-statement-" (ec.sys/pid) "-" (ec.sys/unique-id))
      second-path (str path "-use")]
  (try
    (ec.io.files/write path (lean/encode {:records rows}))
    (ec.io.files/write second-path (lean/encode {:records use}))
    (check "raw statement remains bounded" :expansion-budget
           (try (lean/term (lean/decode (File/read! path)) 569) :accepted
                (catch Exception e (:reason (ex-data e)))))
    (check "shared theorem and consumer" :checked (:status (kernel/replay-file second-path)))
    (let [events (atom [])
          result (kernel/replay-bundle [path second-path] {} 30000 #(swap! events conj %))]
      (check "later file uses shared theorem" :checked (:status result))
      (check "reused statement precedes checked consumer" [:reused :checked]
             (mapv :status (take-last 2 @events))))
    (check "wrong proof of large statement" :conclusion
           (:reason (kernel/replay {:records (conj prefix (theorem 183 537))})))
    (finally
      (ec.io.files/rm-rf path)
      (ec.io.files/rm-rf second-path))))

;; An unshared wire tree of 10,001 binary Nat.sub calls crosses the
;; 20,000 distinct-node limit in both the statement and its proof.
(let [path (str (ec.sys/tmp-dir) "/distinct-statement-" (ec.sys/pid) "-" (ec.sys/unique-id))
      source (:records (fixture "primitives"))
      app (fn [i f a] {"ie" i "app" {"fn" f "arg" a}})
      n 10001
      child (fn [i] (if (< i n) (+ 539 (* 2 (- (dec n) i))) 389))
      rows (reduce (fn [out j]
                     (let [i (- (dec n) j) id (+ 538 (* 2 j))]
                       (conj out (app id 377 (child (inc (* 2 i))))
                             (app (inc id) id (child (+ 2 (* 2 i)))))))
                   source (range n))
      root (child 0)
      goal (+ root 2)
      prefix (conj rows {"in" 183 "str" {"pre" 0 "str" "distinctStatement"}}
                   (app (inc root) 376 root) (app goal (inc root) root) (app (inc goal) 395 root))
      decl (fn [v] {"thm" {"name" 183 "all" [183] "levelParams" [] "type" goal "value" v}})
      run (fn [v]
            (ec.io.files/write path (lean/encode {:records (conj prefix (decl v))}))
            (kernel/replay-file path))]
  (try
    (check "compact statement with reflexive proof" :checked (:status (run (inc goal))))
    (check "statement cannot prove itself" :conclusion (:reason (run goal)))
    (finally (ec.io.files/rm-rf path))))

;; A binary tree with distinct wire nodes but small shared subtrees.
;; The ordinary decoder remains capped at 20,000 distinct entries.
(let [terms (reduce (fn [xs i] (conj xs [:app (* i 2) (inc (* i 2))]))
                    (vec (repeat 16384 [:sort :zero])) (range 16383))
      g {:terms terms :depths (vec (repeat 32767 0))}
      share (fn [id _ _] [:shared id [] []])]
  (check "ordinary distinct limit" :expansion-budget
         (try (lean/term g 32766) :accepted (catch Exception e (:reason (ex-data e)))))
  ;; Four remaining application layers sit above the last cut.
  (let [t (lean/term g 32766 nil share :compact)]
    (check "small shared subtrees" :shared (first (nth (iterate second t) 4)))))

;; Reuse a 32,767-node product in successively captured applications.
;; No single template exceeds the limit, but the retained total does.
(let [products (reduce (fn [xs i] (conj xs [:pi i i])) [[:sort :zero]] (range 14))
      terms (reduce (fn [xs i] (conj xs [:app (if (= i 14) 0 i) 14])) products (range 14 35))
      g {:terms terms :depths (vec (repeat (count terms) 0))}
      share (fn [id _ _] [:shared id [] []])]
  (check "cumulative template limit" :templates
         (try (lean/term g 35 nil share :compact) :accepted (catch Exception e (:phase (ex-data e))))))

;; Admit shortcuts only after checking the open recursion equations.
;; These eight equalities cover zero divisors, the stopping branch,
;; exact quotients and nonzero remainders under the empty axiom policy.
(let [graph (fixture "division") result (kernel/replay graph)
      helpers #{["Nat" "div" "go"] ["Nat" "modCore" "go"]}]
  (check "division closure" [:checked 192 []]
         [(:status result) (:checked result) (:axioms result)])
  (check "both recurrences certified" true
         (every? #(contains? (:arithmetic result) %) helpers))
  ;; Replace the added one in the quotient step with zero. Its type
  ;; and outer decision procedure still agree with the original.
  (let [bad (kernel/replay (change-node graph 4351 ["app" "arg"] 990))]
    (check "altered quotient step" [:unverified :conclusion ["divideExact"]]
           [(:status bad) (:reason bad) (:declaration bad)]))
  (let [bad (kernel/replay (change-node graph 4550 ["lam" "body"] 2))]
    (check "remainder ignores divisor" [:unverified :conclusion ["remainExact"]]
           [(:status bad) (:reason bad) (:declaration bad)])))

(let [add ["Nat" "add"] sub ["Nat" "sub"] x [:var 0]
      apply-op (fn [name a b] (conversion/apps [:const name []] [a [:nat (str b)]]))
      ;; Stand-ins return the first argument when the fast path is disabled.
      op {:kind :def :params [] :body [:lambda prop [:lambda prop [:var 1]]]}
      reduce-op (fn [enabled t]
                  (conversion/whnf {:defs {add op sub op} :arithmetic enabled :fuel (atom 20)} t))
      both #{add sub}
      term (fn [n m] (apply-op sub (apply-op add x n) m))]
  (let [env {:defs {add op sub op} :arithmetic both :fuel (atom 50) :heads (atom {})}
        t (apply-op sub x 4096)]
    (check "compact head in cache" t (conversion/whnf env t))
    (check "retry by ordinary unfolding" true (conversion/equal? env t x)))
  (check "open offset cancels" x (reduce-op both (term 4096 4096)))
  (check "open offset retains successor" [:app [:const ["Nat" "succ"] []] x]
         (reduce-op both (term 4096 4095)))
  (check "uncertified addition" x (reduce-op #{sub} (term 4096 4095)))
  (check "uncertified subtraction" [:app [:const ["Nat" "succ"] []] (apply-op add x 4095)]
         (reduce-op #{add} (term 4096 4095)))
  (check "open offset keeps residual subtraction" (apply-op sub x 17)
         (reduce-op both (term 4096 4113)))
  (let [n "18446744073709551616"
        open (conversion/apps [:const sub []] [(apply-op add x n) (apply-op add [:var 1] n)])]
    (check "wide offsets on open operands stay intact" open (reduce-op both open)))
  (let [t (conversion/apps [:const sub []] [(apply-op add x 1) (apply-op add [:var 1] 4096)])]
    (check "open right operand prevents cancellation" t (reduce-op both t))))

;; Exists can project a proof, including into a dependent proof field.
;; It cannot expose a data witness directly or through a field's type.
(let [g (fixture "project")]
  (checked g {} 10 #{})
  (doseq [[id body n] [[81 59 8] [88 69 9]]]
    (let [i (first (keep-indexed #(when (= id (get %2 "ie")) %1) (:records g)))
          result (kernel/replay (assoc-in g [:records i "lam" "body"] body))]
      (check "proof projection cannot expose data" [:unverified :projection-data n]
             [(:status result) (:reason result) (:checked result)]))))

(let [dropper ["ignore"] ident ["id"] x [:var 0] y [:var 1]
      apply1 (fn [name v] [:app [:const name []] v])
      deep (reduce (fn [v _] (apply1 ident v)) x (range 400))
      env {:defs {dropper {:kind :def :params [] :body [:lambda prop prop]}
                  ident {:kind :def :params [] :body [:lambda prop [:var 0]]}}
           :fuel (atom 320)}
      compare! (fn [e lhs rhs]
                 (try (conversion/equal? e (apply1 dropper lhs) (apply1 dropper rhs))
                      (catch Exception err (:reason (ex-data err)))))]
  (check "unfold before spending the whole budget on a discarded argument" true (compare! env deep y))
  (check "argument comparison spends the original fuel" true (< 0 @(:fuel env) 80))
  (check "never swallow a real reduction failure" :reduction-budget
         (compare! (assoc env :fuel (atom 30)) deep y))
  (check "never swallow malformed nodes" :invalid-shared-node
         (compare! (assoc env :fuel (atom 90)) [:shared [:missing 0] [] []] y)))

;; Polymorphic terms can exceed the host call stack. Specialize under
;; binders and through metadata, including both parts of a shared node.
(let [u [:param ["u"]] v [:succ :zero]
      wrap (fn [term level]
             (reduce (fn [body _] [:lambda [:sort level] body]) term (range 500)))
      make (fn [level]
             [:let [:sort level] [:const ["C"] [level]]
              [:project ["Box"] 0 [:shared 7 [[:var 0] [:sort level]] [level]]]])
      input (wrap [:metadata (make u) 0] u)]
  (check "stack-safe universe specialization" (wrap (make v) v) (conversion/specialize {["u"] v} input)))

;; Check natural operations beyond machine range with actual definitions
;; and an independent small-input oracle for every decimal operation.
(checked (fixture "wide") {} 197 #{})
(doseq [x [0 1 9 10 99 101 10000 10000001] y [1 3 9 10 100 7777]]
  (doseq [[op expected] [["add" (+ x y)] ["sub" (max 0 (- x y))]
                         ["mul" (* x y)] ["div" (quot x y)] ["mod" (mod x y)]]]
    (check (str "decimal " op " " x " " y) (str expected) (decimal/calculate op x y))))
(check "zero exponent" "1" (decimal/calculate "pow" 0 0))
(check "full word" "18446744073709551616" (decimal/calculate "pow" 2 64))
(check "decimal division by zero falls back" nil (decimal/calculate "div" 7 0))
(check "noncanonical divisor" nil (decimal/calculate "mod" 7 "00"))
(check "beyond decimal bound" nil (decimal/calculate "pow" 10 256))
(check "no loss at the limit" (str "1" (apply str (repeat 255 "0")))
       (decimal/calculate "pow" 10 255))

;; Deeply nested arguments must be checked even when the enclosing
;; function ignores them. Cache entries are scoped to the current binder.
(let [type0 [:sort [:succ :zero]]
      id [:lambda type0 [:var 0]]
      ignore [:lambda type0 prop]
      nest (fn [x] (reduce (fn [t _] [:app id t]) x (range 500)))
      env {:defs {} :fuel (atom 10000) :inferred (atom {})}
      infer! (fn [ctx t] (try (typing/infer env ctx t)
                           (catch Exception e (:reason (ex-data e)))))
      local (nest [:var 0])]
  (check "nested valid argument" type0 (infer! [] (nest prop)))
  (check "nested malformed application" :term-shape (infer! [] (nest [:app id prop :extra])))
  (check "discarded argument is still checked" :argument-type (infer! [] [:app ignore (nest type0)]))
  (check "nested argument under binder" type0 (infer! [type0] local))
  (check "nested argument under different binder" :argument-type (infer! [prop] local)))

;; A constructor zero does not match the compact literal shortcut.
;; Each step can return its left argument without demanding its head.
(let [add ["Nat" "add"] x [:var 0]
      op {:kind :def :params [] :body [:lambda prop [:lambda prop [:var 1]]]}
      env {:defs {add op} :arithmetic #{add} :fuel (atom 1200)}
      chain (reduce (fn [v _] (conversion/apps [:const add []] [v [:const ["Nat" "zero"] []]])) x (range 500))]
  (check "nested addition returns the left input" x (conversion/whnf env chain)))
;; The overloaded numeral spells 16 but this instance returns 17.
;; Evaluating the instance must precede folding a closed sum.
(let [add ["Nat" "add"] numeral ["OfNat" "ofNat"]
      nat [:const ["Nat"] []]
      number (conversion/apps [:const numeral [:zero]] [nat [:nat "16"] [:nat "17"]])
      expr (conversion/apps [:const add []] [number [:nat "262128"]])
      env {:defs {add {:kind :def :params []}
                  numeral {:kind :def :params [["u"]]
                           :body [:lambda [:sort [:succ :zero]] [:lambda nat [:lambda nat [:var 0]]]]}}
           :arithmetic #{add} :fuel (atom 32)}]
  (check "overloaded numeral uses instance" true (conversion/equal? env expr [:nat "262145"]))
  (check "printed value alone cannot certify a sum" false (conversion/equal? env expr [:nat "262144"])))


;; Compare the coefficient vectors before forcing both open dot products.
;; The unaligned path exhausts even 150,000 reductions on sparseEval.
(let [graph (fixture "sparse")
      i (first (keep-indexed #(when (= 1658 (get %2 "ie")) %1) (:records graph)))
      changed (assoc-in graph [:records i "app" "fn"] 1637)
      good (kernel/replay graph {} 1500)
      bad (kernel/replay changed {} 1500)]
  (check "sparse coefficient conversion" [:checked 144 #{}]
         [(:status good) (:checked good) (set (:axioms good))])
  (check "changed sign fails at the coefficient theorem" [:unverified :conclusion ["sparseCoeffs"]]
         [(:status bad) (:reason bad) (:declaration bad)]))

;; A matching head after unfolding is insufficient. Check actual arguments
;; after substitution and preserve the global budget on the shortcut.
(let [head [:const ["F"] []] alias [:const ["wrap"] []]
      body [:lambda prop [:app head [:var 0]]]
      env {:defs {["wrap"] {:kind :def :params [] :body body}}}
      compare! (fn [limit i]
                 (try (boolean (conversion/equal? (assoc env :fuel (atom limit))
                                                [:app alias [:var 0]] [:app head [:var i]]))
                      (catch Exception e (:reason (ex-data e)))))]
  (check "aligned identical argument" true (compare! 10 0))
  (check "aligned different argument" false (compare! 10 1))
  (check "alignment cannot reset fuel" :reduction-budget (compare! 1 0)))

;; The imported handle hides a wrapper. Expose its argument vector
;; without evaluating the long identity chain common to both sides.
(let [id [:const ["id"] []] wrap [:const ["wrap"] []]
      slow [:const ["slow"] []]
      chain (reduce (fn [t _] [:app id t]) [:var 0] (range 40))
      fun (fn [body] {:kind :def :params [] :body [:lambda prop body]})
      env {:defs {["id"] (fun [:var 0]) ["slow"] (fun chain)
                  ["wrap"] (fun [:app slow [:var 0]])}
           :nodes {7 [1 [:app wrap [:var 0]] {:params [] :us []}]}}
      hidden [:shared 7 [[:var 0]] []]
      visible [:app slow [:var 0]]
      compare! (fn [a b n]
                 (try (boolean (conversion/equal? (assoc env :fuel (atom n)) a b))
                      (catch Exception e (:reason (ex-data e)))))]
  (check "align a shared wrapper on the left" true (compare! hidden visible 4))
  (check "align a shared wrapper on the right" true (compare! visible hidden 4))
  (check "shared arguments stay distinct" false (compare! visible [:shared 7 [[:var 1]] []] 120))
  (check "each shared step is charged" :reduction-budget (compare! hidden visible 2))
  (check "reject a missing wrapper" :invalid-shared-node (compare! visible [:shared 8 [] []] 4)))

;; A shared argument can be expensive to evaluate. Compare the other
;; input first, but still fall back when it is actually discarded.
(let [id [:const ["id"] []] fn-head [:const ["ignore-first"] []]
      nest (fn [x n] (reduce (fn [v _] [:app id v]) x (range n)))
      shared (nest [:var 1] 500)
      call (fn [x] (conversion/apps fn-head [x shared]))
      env {:defs {["id"] {:kind :def :params [] :body [:lambda prop [:var 0]]}
                  ["ignore-first"] {:kind :def :params [] :body [:lambda prop [:lambda prop [:var 0]]]}}}
      measure (fn [n fuel]
                (let [left (atom fuel)
                      ok (conversion/equal? (assoc env :fuel left) (call (nest [:var 0] n)) (call [:var 0]))]
                  [ok (- fuel @left)]))
      [ok cost] (measure 300 20000)]
  (check "avoid forcing the shared argument" [true true] [ok (< cost 400)])
  (check "fall back with limited fuel" true (first (measure 800 1600))))

;; Guarded maxima over sixteen binders need only two zero decisions.
(let [graph (fixture "universes")
      i (first (keep-indexed #(when (= 49 (get %2 "il")) %1) (:records graph)))
      bad (assoc-in graph [:records i "imax"] [46 2])]
  (checked graph {} 2 #{})
  (check "losing one positive guard changes the sort" [:unverified 1 :conclusion ["guardedSort"]]
         ((juxt :status :checked :reason :declaration) (kernel/replay bad))))

;; Evaluate a small calculus independently. In these expressions the
;; largest successor offset is two. Distinguish zero, one and a value
;; greater than every offset added to one.
(defn level-value-at [t assignment]
  (if (= t :zero) 0
    (let [[op x y] t]
      (case op
        :param (get assignment x)
        :succ (inc (level-value-at x assignment))
        :max (max (level-value-at x assignment) (level-value-at y assignment))
        :imax (let [v (level-value-at y assignment)] (if (zero? v) 0 (max v (level-value-at x assignment))))))))
(let [x [:param ["a"]] y [:param ["b"]]
      terms [:zero [:succ :zero] x y [:succ x] [:succ y] [:max x y] [:imax [:succ x] y]
             [:imax [:succ y] x] [:imax [:succ :zero] [:max x y]]
             [:succ [:imax x y]] [:imax [:succ x] [:imax x y]]
             [:max [:imax x y] [:imax y x]] [:imax [:succ [:succ x]] [:max y :zero]]]
      assignments (for [a [0 1 4] b [0 1 4]] {["a"] a ["b"] b})]
  (doseq [l terms r terms]
    (let [ok (every? (fn [s] (<= (level-value-at l s) (level-value-at r s))) assignments)]
      (when (not= ok (level/leq? l r))
        (throw (ex-info "Universe oracle disagreement" {:lhs l :rhs r :expected ok}))))))

(let [vars (mapv (fn [i] [:param [i]]) (range 16))
      maximum (fn [xs] (reduce (fn [a b] [:max a b]) xs))
      guarded (maximum (mapv (fn [x] [:imax [:succ :zero] x]) vars))]
  (check "imax one leaves every guarded input unchanged" true
         (level/equivalent? guarded (maximum (reverse vars))))
  (check "an omitted zero-offset variable is still unbounded" false
         (level/leq? guarded (maximum (rest vars))))
  (check "the maximum of unrestricted variables can be zero" false
         (level/leq? [:succ :zero] guarded)))

;; Eleven independent, nontrivial guards exceed the partition allowance.
;; A partial search is neither a proof nor a counterexample.
(let [guards (mapv (fn [i] [:imax [:succ [:succ :zero]] [:param [i]]]) (range 11))
      expr (reduce (fn [a b] [:max a b]) guards)]
  (check "unresolved guards report exhaustion" :universe-budget
         (try (level/leq? expr [:succ expr]) (catch Exception e (:reason (ex-data e))))))

;; Repeated references should remain small in memory even when the
;; wire graph represents 2^300 occurrences. Preserve every original row.
(let [head {"meta" {"format" {"version" "3.1.0"}}}
      alias (fn [i] {"il" (inc i) (if (even? i) "max" "imax") [i i]})
      rows (into [head] (mapv alias (range 300)))
      parse (fn [records] (lean/decode (lean/encode {:records records})))
      graph (parse rows)
      reject (fn [records]
               (try (parse records) :accepted
                    (catch Exception e (:reason (ex-data e)))))
      chain (fn [i] {"il" (inc i) "succ" i})
      fan (fn [i] {"il" (inc i) "max" [i (dec i)]})]
  (check "raw universe records survive contraction" rows (:records graph))
  (check "max and imax share identical children" :zero (last (:levels graph)))
  (check "reject malformed universe arity" :level-shape (reject [head {"il" 1 "imax" [0 0 0]}]))
  (check "bound level depth" :universe-budget (reject (into [head] (mapv chain (range 256)))))
  (check "bound repeated level expansion" :universe-budget
         (reject (into [head (chain 0)] (mapv fan (range 1 27))))))

;; A closed equality remains valid under weakening. A judgment that
;; reads even one local binding must be checked again in the new scope.
(let [id [:const ["id"] []] x [:const ["X"] []] y [:const ["Y"] []]
      chain (fn [term] (reduce (fn [t _] [:app id t]) term (range 50)))
      cache (atom {}) fuel (atom 5000)
      env {:defs {["id"] {:kind :def :params [] :body [:lambda prop [:var 0]]}}
           :nodes {8 [1 [:var 0] {:params [] :us []}]}
           :equations cache :fuel fuel}
      compare! (fn [value term]
                 (boolean (conversion/equal? (conversion/in-scope env [[:binding prop value]]) term x)))]
  (check "no cached failure" false (compare! x (chain y)))
  (check "rejection retained no judgment" 0 (memo/entries cache))
  (check "closed identity chain" true (compare! x (chain x)))
  (let [before @fuel]
    (check "closed comparison in different scope" true (compare! y (chain x)))
    (check "hit skips all reductions" before @fuel))
  (doseq [body [[:var 0] [:shared 8 [[:var 0]] []]]]
    (check "depends on the original local" true (compare! x (chain body)))
    (check "a different binding invalidates the result" false (compare! y (chain body))))
  (check "only the closed result survived" 1 (memo/entries cache)))

(let [g (fixture "diamond")
      i (first (keep-indexed #(when (= 45 (get-in %2 ["def" "name"])) %1) (:records g)))]
  (checked g {} 48 #{})
  (check "opposite leaf" :conclusion
         (:reason (kernel/replay (assoc-in g [:records i "def" "value"] 49)))))

(let [n 12
      ref (fn [side i] [:const [side i] []])
      fork (fn [t] (conversion/apps [:const ["Pair"] []] [t t]))
      defs (into {} (for [i (range (inc n)) side ["L" "R"]]
                      [[side i] {:kind :def :params []
                                 :body (if (zero? i) [:const ["leaf"] []]
                                         (fork (ref side (dec i))))}]))
      calls (atom 0)
      env {:defs defs :heads (atom {}) :equations (atom {}) :fuel (atom 30000)
           :comparisons calls :verdicts (atom {})}]
  (check "two equivalent trees" true (conversion/equal? env (ref "L" n) (ref "R" n)))
  (check "linear visits on repeated children" true (<= @calls (inc (* 3 n)))))

;; Both templates expose two copies of their predecessor. The caller
;; supplies the leaf through an open slot in the second trial.
(doseq [open? [false true]]
  (let [n 12
        ref (fn [side i] [:shared [side i] (if open? [[:var 0]] []) []])
        fork (fn [t] (conversion/apps [:const ["Pair"] []] [t t]))
        nodes (into {} (for [i (range (inc n)) side ["L" "R"]]
                         [[side i] [(if open? 1 0)
                                    (if (zero? i) (if open? [:var 0] [:const ["leaf"] []])
                                      (fork (ref side (dec i))))
                                    {:params [] :us []}]]))
        calls (atom 0)
        env {:defs {} :nodes nodes :ctx (if open? [[:sort :zero]] [])
             :heads (atom {}) :equations (atom {}) :fuel (atom 30000)
             :comparisons calls :verdicts (atom {})}]
    (check "equivalent templates" true (conversion/equal? env (ref "L" n) (ref "R" n)))
    (check "linear visits through shared templates" true (<= @calls (inc (* 3 n))))))

(let [n [:const ["N"] []] arg [:var 0]
      a [:shared ["a"] [arg] []] b [:shared ["b"] [] []]
      env {:nodes {["a"] [1 arg {:params [] :us []}]
                   ["b"] [0 n {:params [] :us []}]}
           :defs {} :fuel (atom 1000) :heads (atom {}) :equations (atom {})}
      bound (assoc env :ctx [[:binding n n]])
      neutral (assoc env :ctx [n])
      different (assoc env :ctx [[:binding n [:const ["M"] []]]])]
  (check "equal after unfolding the local definition" true (conversion/equal? bound a b))
  (check "retained handle equation" 1 (memo/entries (:equations env)))
  (check "same indices, neutral binder" false (boolean (conversion/equal? neutral a b)))
  (check "same indices and type, different local value" false (boolean (conversion/equal? different a b)))
  (check "never retain an incomplete comparison" :reduction-budget
         (try (conversion/equal? (assoc bound :heads (atom {}) :fuel (atom 1)) b a)
              (catch Exception e (:reason (ex-data e)))))
  (check "exhaustion leaves the success table unchanged" 1 (memo/entries (:equations env))))

;; Once both heads are cached, a repeated comparison can visit a
;; binary tree without spending a single additional reduction.
(let [tree (fn [leaf] (nth (iterate (fn [t] [:app [:app [:const ["Fork"] []] t] t]) leaf) 9))
      ty [:const ["T"] []] x [:const ["A"] []] y [:const ["B"] []]
      a (tree [:var 0]) b (tree x) calls (atom 0) fuel (atom 10000)
      env {:defs {} :ctx [[:binding ty x]] :comparisons calls :fuel fuel
           :heads (atom {}) :verdicts (atom {}) :equations (atom {})}]
  (check "open repeated success" true (conversion/equal? env a b))
  (check "linear comparison visits" true (<= @calls 40))
  (let [start @calls remaining @fuel]
    (check "revisit cached success" true (conversion/equal? env a b))
    (check "one paid comparison" [(inc start) remaining] [@calls @fuel])
    (check "no free success after request exhaustion" :comparison-budget
           (try (conversion/equal? (assoc env :comparison-limit @calls) a b)
                (catch Exception e (:reason (ex-data e))))))
  (doseq [context [[ty] [[:binding ty y]]]]
    (check "success cannot cross local scopes" false
           (boolean (conversion/equal? (assoc env :ctx context) a b))))
  (doseq [mode [{:expand-open true} {:infer typing/infer}]]
    (let [start @calls]
      (check "modes agree on this tree" true (conversion/equal? (merge env mode) a b))
      (check "recheck changed mode" true (> (- @calls start) 1)))))

;; Repeated lookups can finish without a single reduction step.
(let [a [:const ["a"] []] b [:const ["b"] []]
      verdicts (atom {[[] false nil a b] :different}) fuel (atom 8)
      env {:ctx [] :fuel fuel :comparisons (atom 0) :comparison-limit 2 :verdicts verdicts}]
  (check "cached failure counts" false (conversion/equal? env a b))
  (check "syntactic equality counts" true (conversion/equal? env a a))
  (check "cached hit cannot bypass comparison budget" :comparison-budget
         (try (conversion/equal? env a a) (catch Exception e (:reason (ex-data e)))))
  (check "comparison budget independent of reductions" 8 @fuel))

;; Comparing neutral spines repeatedly can spend almost no reduction
;; fuel after their heads are cached. Keep the failure in its scope.
(let [n [:const ["N"] []] v [:var 0]
      many (fn [x] (conversion/apps [:const ["F"] []] (conj (vec (repeat 12 n)) x)))
      a (many v) b (many n)
      verdicts (atom {}) calls (atom 0)
      base {:defs {} :fuel (atom 4000) :verdicts verdicts :comparisons calls}
      neutral (assoc base :ctx [n]) bound (assoc base :ctx [[:binding n n]])]
  (check "neutral result" false (boolean (conversion/equal? neutral a b)))
  (check "failure retained" true (pos? (memo/entries verdicts)))
  (let [before @calls]
    (check "repeat failure" false (boolean (conversion/equal? neutral a b)))
    (check "single lookup" 1 (- @calls before)))
  (check "local definition changes comparison" true (conversion/equal? bound a b))
  (let [before @calls]
    (conversion/equal? (assoc neutral :expand-open true) a b)
    (check "expanded arithmetic has its own key" true (> (- @calls before) 1)))
  (let [before (memo/entries verdicts)]
    (check "exhaustion is not a mismatch" :reduction-budget
           (try (conversion/equal? (assoc neutral :fuel (atom 1)) (many [:nat "0"]) b)
                (catch Exception e (:reason (ex-data e)))))
    (check "no failed result after exception" before (memo/entries verdicts))))

;; Bound the output of a specialization across all leaves. A caller's
;; argument is already instantiated, even if it names another parameter.
(let [x [:param ["x"]] y [:param ["y"]]
      chain (fn [u n] (reduce (fn [a _] [:succ a]) u (range n)))
      mapping {["x"] (chain :zero 249)}
      vector-term [:const ["many"] (vec (repeat 200 x))]
      reject (fn [run] (try (run) :accepted (catch Exception e (:reason (ex-data e)))))]
  (check "simultaneous universe substitution" [:succ y]
         (level/substitute {["x"] y ["y"] :zero} [:succ x]))
  (check "50000 specialized level occurrences" 200
         (count (nth (conversion/specialize mapping vector-term) 2)))
  (check "aggregate across constants and shared levels" :universe-budget
         (reject #(conversion/specialize mapping [:app vector-term [:shared 1 [] [:zero]]])))
  (check "replacement depth includes enclosing expression" :universe-budget
         (reject #(level/substitute mapping (chain x 7))))
  (check "generated successor depth" :universe-budget
         (reject #(typing/infer {} [] [:sort (chain :zero 255)])))
  (check "generated product depth" :universe-budget
         (reject #(typing/infer {} [] [:pi [:sort :zero] [:sort (chain :zero 254)]]))))

(let [run (fn [n]
            (let [u (reduce (fn [a _] [:succ a]) :zero (range n))
                  rows (into [{"meta" {"format" {"version" "3.1.0"}}}
                              {"in" 1 "str" {"pre" 0 "str" "Boundary"}}]
                             (mapv (fn [i] {"il" (inc i) "succ" i}) (range n)))
                  graph {:records (conj rows {"ie" 0 "sort" n}
                                        {"axiom" {"isUnsafe" false "levelParams" [] "name" 1 "type" 0}})}]
              (kernel/replay graph {["Boundary"] [[] [:sort u]]})))]
  (check "admit sort when its inferred universe fits" :checked (:status (run 254)))
  (check "explicit policy cannot waive universe exhaustion"
         [:unverified :universe-budget :generated-level 0]
         ((juxt :status :reason :phase :checked) (run 255))))

;; The compiled equation opens its prefix and fields together. Neither
;; parameters from the major premise nor trailing arguments fill slots.
(let [rec [:const ["R"] []] ctor [:const ["C"] []]
      branch [:var 1] value [:var 0] after [:var 2] param [:sort :zero]
      major (conversion/apps ctor [param value])
      call (fn [m] (conversion/apps rec [param branch m after]))
      rule [3 [:app [:var 1] [:var 0]]]
      env {:fuel (atom 3)
           :defs {["R"] {:kind :rec :params [] :rules {["C"] rule}
                         :prefix 2 :major 2 :parameters 1}}}
      run (fn [m fuel] (conversion/whnf (assoc env :fuel (atom fuel)) (call m)))]
  (check "one eliminator step then a neutral head"
         (conversion/apps branch [value after]) (run major 3))
  (check "direct iota still charges the judgment" :reduction-budget
         (try (run major 1) :accepted (catch Exception e (:reason (ex-data e)))))
  (check "an extra argument cannot replace a missing field"
         (call [:app ctor param]) (run [:app ctor param] 3))
  (check "nullary constructor still needs its parameter" (call ctor)
         (conversion/whnf (assoc-in env [:defs ["R"] :rules ["C"]] [2 [:var 0]]) (call ctor)))
  (check "unrelated constructor stays stuck"
         (call [:const ["D"] []]) (run [:const ["D"] []] 3)))

;; Cache closed heads for this judgment only. An open term
;; can depend on a definition even when the variable is inside a slot.
(let [id [:const ["id"] []] x [:const ["X"] []] y [:const ["Y"] []]
      fuel (atom 500) heads (atom {})
      env {:fuel fuel :heads heads :inferred (atom {})
           :defs {["id"] {:kind :def :params [] :body [:lambda prop [:var 0]]}
                  ["Box"] {:parameters 0 :projection-ctor ["wrap"]}}
           :nodes {7 [0 x {:params [] :us []}] 8 [1 [:var 0] {:params [] :us []}]}}
      run (fn [binding term]
            (conversion/whnf (conversion/in-scope env [[:binding prop binding]]) [:app id term]))]
  (doseq [term [[:lambda prop [:var 0]]
                [:pi prop [:pi [:var 0] [:var 1]]]
                [:lambda prop [:shared 8 [[:var 0]] []]]
                [:let prop x [:lambda prop [:var 1]]]]]
    (let [expected (run x term) before @fuel]
      (check "closed binders in a new scope" expected (run y term))
      (check "closed binder reuses its result" before @fuel)))
  (doseq [term [[:lambda prop [:var 1]]
                [:lambda [:var 0] [:var 0]]
                [:pi prop [:pi [:var 1] [:var 0]]]
                [:let prop [:var 0] [:var 0]]
                [:let [:var 0] x [:var 0]]
                [:let prop x [:var 1]]
                [:lambda prop [:shared 8 [[:var 1]] []]]
                [:app [:lambda prop [:var 0]] [:var 0]]]]
    (run x term)
    (let [before @fuel]
      (run y term)
      (check "free local prevents binder sharing" true (< @fuel before))))
  (doseq [term [x [:shared 7 [] []]]]
    (check "closed head" x (run x term))
    (let [before @fuel]
      (check "closed head in a new scope" x (run y term))
      (check "no repeated work for a closed head" before @fuel)))
  (doseq [term [[:var 0] [:shared 8 [[:var 0]] []]
                [:project ["Box"] 0 [:app [:const ["wrap"] []] [:var 0]]]]]
    (check "head depends on first definition" x (run x term))
    (check "head respects changed definition" y (run y term)))
  (let [long (reduce (fn [a _] [:app id a]) x (range 48))]
    (check "over scan limit remains reducible" x (run x long))
    (let [before @fuel]
      (check "long head in a new scope" x (run y long))
      (check "over scan limit uses scoped key" true (< @fuel before)))))

;; Reconstruct open arithmetic judgments on an independently exported
;; Nat.add, Nat.sub and Eq.refl. The policy is empty for every replay.
(let [base (fixture "offsetbase") nat [:const ["Nat"] []] x [:var 0]
      op (fn [k a b] (conversion/apps [:const ["Nat" k] []] [a [:nat b]]))
      succ (fn [v] [:app [:const ["Nat" "succ"] []] v])
      u [[:succ :zero]]
      try-proof (fn [a b]
                  (let [goal [:pi nat (conversion/apps [:const ["Eq"] u] [nat a b])]
                        proof [:lambda nat (conversion/apps [:const ["Eq" "refl"] u] [nat b])]
                        result (kernel/replay (lean/propose base ["offset"] [] goal proof) {} 1200)]
                    [(:status result) (:checked result) (:reason result)]))
      checked [:checked 33 nil]
      n "18446744073709551616" prior "18446744073709551615"
      plus (op "add" x n)
      residual (op "sub" plus prior)]
  (check "wide closed nonliteral base" checked
         (try-proof (op "add" [:const ["Nat" "zero"] []] n) [:nat n]))
  (check "wide open successor" checked (try-proof residual (succ x)))
  (check "wide exact cancellation" checked (try-proof (op "sub" plus n) x))
  (check "do not erase the remaining successor" [:unverified 32 :conclusion]
         (try-proof residual x))
  (check "retain excess predecessors" checked
         (try-proof (op "sub" plus "18446744073709551633") (op "sub" x "17")))
  (check "accumulate across machine width" checked
         (try-proof (op "sub" (op "add" (op "add" x prior) "2") n) (succ x)))
  (check "expose a wide successor without iterating" checked
         (try-proof plus (succ (op "add" x prior)))))

;; Certificates use the same split order as the ordinary comparison.
;; Drop the entire plan if a later branch fails.
(let [x [:param ["a"]] y [:param ["b"]] two [:succ [:succ :zero]]
      u [:imax two x] v [:max two x]]
  (check "split on a" [["a"] :leaf :leaf] (level/partition-plan u v))
  (check "right-only split" [["a"] :leaf :leaf] (level/partition-plan x u))
  (check "failed positive branch" nil (level/partition-plan u x))
  (check "failed zero branch" nil (level/partition-plan v u))
  (check "nested partition order" [["a"] ["b"] :leaf :leaf ["b"] :leaf :leaf]
         (level/partition-plan [:max [:imax two y] u] [:max [:max two y] v]))
  (check "one complete leaf" [:leaf] (level/partition-plan x [:max x y]))
  (check "validate even reflexive input" true
         (try (level/partition-plan [:param []] [:param []]) false (catch Exception e true))))

;; Repeated slots are measured separately even when the two variables
;; have the same index relative to different binder depths.
(let [many (fn [term depth] (nth (iterate #(vector :app % %) term) depth))
      small [:project ["Box"] 0 [:var 0]]
      large (many [:var 0] 8)
      body [:app [:var 0] [:lambda [:var 1] (many [:var 1] 6)]]
      fit (conversion/instantiate body [prop small large] 1 3)
      oversized (fn [args]
                  (try (conversion/instantiate [:app body body] args 1 3) :ok
                       (catch Exception e (:reason (ex-data e)))))]
  (check "size cache preserves lifting under binders"
         [:app large [:lambda small (many [:var 1] 14)]] fit)
  (check "charge both uses in caller order" :expansion-budget (oversized [prop small large]))
  (check "slot weights follow this substitution only" :ok (oversized [prop large small])))

(let [p [:sort :zero] x [:var 0] y [:var 1]
      choose [:lambda p [:project ["Box"] 1 x]]
      ctor [:const ["wrap"] []] named [:const ["choose"] []]
      env {:defs {["Box"] {:projection-ctor ["wrap"] :parameters 1}
                  ["choose"] {:kind :def :params [] :body choose}}
           :heads (atom {}) :fuel (atom 500)}
      field [:lambda p [:lambda p y]]
      box (conversion/apps ctor [p p field])]
  (doseq [op [choose named]]
    (check "selected function keeps caller scope" y
           (conversion/whnf env (conversion/apps op [box y x])))
    (check "selected function keeps its unsupplied binder" [:lambda p [:var 2]]
           (conversion/whnf env (conversion/apps op [box y])))
    (doseq [receiver [x [:const ["different"] []] [:app [:lambda p x] y]]]
      (let [call (conversion/apps op [receiver y x])
            expected (conversion/apps [:project ["Box"] 1 receiver] [y x])]
        (check "stuck projection retains receiver and suffix" expected (conversion/whnf env call))
        (check "cached stuck projection" expected (conversion/whnf env call)))))
  (check "receiver consumes shared fuel" :reduction-budget
         (try (conversion/whnf (assoc env :heads nil :fuel (atom 2))
                               (conversion/apps named [[:app [:lambda p x] box] y x]))
              (catch Exception e (:reason (ex-data e))))))

;; The size traversal also proves which caller arguments need no
;; lifting. Lambda domains, let values and shared slots stay in scope.
(let [x [:var 0] y [:var 1] z [:var 2] p [:sort :zero]
      place (fn [arg] (conversion/open [:lambda p [:var 1]] arg))
      closed [:lambda p [:let p x [:shared 7 [x y] []]]]]
  (check "reuse the closed argument" true (identical? closed (nth (place closed) 2)))
  (doseq [[term expected]
          [[[:lambda x x] [:lambda y x]]
           [[:lambda p y] [:lambda p z]]
           [[:pi p [:project ["Box"] 0 y]] [:pi p [:project ["Box"] 0 z]]]
           [[:let p x x] [:let p y x]]
           [[:let p p y] [:let p p z]]
           [[:lambda p [:shared 7 [x y] []]] [:lambda p [:shared 7 [x z] []]]]]]
    (check "lift only free variables" [:lambda p expected] (place term))))

;; A parameterized family with two constructors. The second branch
;; accepts one field. The wrapper reorders its arguments and eta
;; expands that branch. The recursor itself supplies the equations.
(let [p [:sort :zero] x [:var 0] y [:var 1] z [:var 2]
      left [:const ["A"] []] right [:const ["B"] []]
      r [:const ["Cases"] []] h [:const ["W"] []]
      decision (conversion/apps r [y [:lambda p [:app y x]] z])
      wrap (fn [t] (nth (iterate #(vector :lambda p %) t) 3))
      body (wrap decision)
      env {:defs {["Cases"] {:kind :rec :rules {["A"] [2 y] ["B"] [3 [:app y x]]}
                             :params [] :major 2 :prefix 2 :parameters 1}
                  ["W"] {:kind :def :params [] :body body}}}
      compile (fn [scope t] (conversion/compile-cases scope (wrap t)))
      table (compile env decision)
      fast (assoc-in env [:defs ["W"] :dispatch] table)
      run (fn [scope t]
            (let [fuel (atom 100)]
              [(conversion/whnf (assoc scope :fuel fuel) t) (- 100 @fuel)]))
      subjects [x [:app left p] (conversion/apps right [p y])
                [:app [:lambda p x] (conversion/apps right [p z])]
                left right [:app right p]]]
  (check "derive each field count and lift the caller"
         [3 0 1 {["A"] [0 y] ["B"] [1 [:app y x]]}] table)
  (check "computed major stays ordinary" nil (compile env (conversion/apps r [y x [:app x z]])))
  (check "recursor with trailing arguments" nil (compile env [:app decision x]))
  (check "no compiled open index" nil (compile env (conversion/apps r [y x [:var 3]])))
  (check "single constructor stays ordinary" nil
         (compile (assoc-in env [:defs ["Cases"] :rules] {["A"] [2 y]}) decision))
  (check "large templates stay ordinary" nil
         (compile env (conversion/apps r [(nth (iterate #(vector :app % %) y) 9) x z])))
  (doseq [s subjects a [x [:lambda p x]] b [y [:lambda p [:lambda p y]]] suffix [[] [x z]]]
    (let [t (conversion/apps h (concat [s a b] suffix))]
      (check "same residual, including neutral and partial constructors"
             (first (run env t)) (first (run fast t)))))
  (let [t (conversion/apps h [(conversion/apps right [p y]) p [:lambda p x]])]
    (check "fused application cost" [[y 5] [y 3]] [(run env t) (run fast t)])))

;; A recursive comparison used to exhaust the VM stack after a budget
;; guard was added in the recursive frame. Require the precise verdict.
(let [source (File/read! "tests/fixtures/lean/openprod.ndjson")
      changed (string/replace source "\"natVal\":\"511\"" "\"natVal\":\"510\"")]
  (checked (lean/decode source) {} 30 #{})
  (check "open product has the wrong predecessor" [:unverified 29 :conclusion ["openProduct"]]
         ((juxt :status :checked :reason :declaration) (kernel/replay (lean/decode changed) {}))))

;; The size scan must distinguish bound occurrences from caller slots
;; and from indices beyond the last slot. Include delayed arguments.
(let [p [:sort :zero]
      body (fn [i] [:lambda p [:let p [:var 0] [:shared [["k"] 0] [[:var i]] []]]])
      huge (nth (iterate #(vector :app % %) p) 15)]
  (check "bound under lambda and let" (body 1) (conversion/open (body 1) huge))
  (check "caller variable shifted through two binders" (body 5) (conversion/open (body 2) [:var 3]))
  (check "escape beyond the argument still shifts" (body 2) (conversion/open (body 3) p))
  (check "closed bodies still pay the size limit" :expansion-budget
         (try (conversion/open huge p) :accepted
              (catch Exception e (:reason (ex-data e))))))
