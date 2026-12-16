(ns dev.verify.law
  (:require [logic.lean :as lean] [logic.kernel :as kernel]
            [logic.proof.identity :as identity] [dev.verify.replay :as replay]
            [datom :as d] [datom.store.ec :as disk]))

;; Durable certificates must match the entire reconstructed proof before reuse.
(def schema
  [{:db/ident :law/key :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :law/source :db/valueType :db.type/string :db/index true}
   {:db/ident :law/library :db/valueType :db.type/string}
   {:db/ident :law/profile :db/valueType :db.type/string}
   {:db/ident :law/dependencies :db/valueType :db.type/string}
   {:db/ident :law/depends-on :db/valueType :db.type/string :db/cardinality :db.cardinality/many :db/index true}
   {:db/ident :law/proof :db/valueType :db.type/string}
   {:db/ident :law/theorem :db/valueType :db.type/string}])

(defn open [path]
  (if path (d/connect-with (disk/open path) schema) (d/connect schema)))

(defn- module-digest [modules]
  (identity/hash
    (mapv (fn [module] (identity/hash (File/read! (ec.sys/source-path module)))) modules)))

(def ^:private kernel-modules
  ["logic.kernel" "logic.kernel.conversion" "logic.kernel.division"
   "logic.kernel.bundle" "logic.kernel.window" "logic.kernel.level"
   "logic.kernel.typing" "logic.kernel.quotient" "logic.kernel.inductive"
   "logic.kernel.memo" "logic.kernel.decimal" "logic.kernel.product"
   "logic.lean" "logic.lean.content" "logic.proof.identity"])

(defn kernel-revision
  "Hash all trusted kernel, Lean decoder, and content-identity modules."
  []
  (module-digest kernel-modules))

(defn verifier-revision
  "Hash the kernel modules plus the live verification adapters and optimizer."
  []
  (module-digest
    (into kernel-modules
          ["logic.proof.reconstruction" "compiler.optimize"
           "dev.verify.replay" "dev.verify.law" "dev.verify.affine"])))

(defn resolve-callable
  "Resolve an unqualified, aliased (`ec.ns/alias-target`), or qualified symbol `op`
   from `namespace` into `[target-ns var-name]`. Rejects unresolved targets."
  ([namespace op] (resolve-callable namespace op #{}))
  ([namespace op core-helpers]
   (let [s (str op)
         slash (ec.str/index-of s "/")]
     (if (some? slash)
       (let [prefix (subs s 0 slash)
             vname (subs s (inc slash))
             target-ns (or (ec.ns/alias-target namespace prefix) prefix)]
         (when-not (and (seq target-ns) (seq vname) (nil? (ec.str/index-of vname "/"))
                        (ec.ns/has-var? target-ns vname))
           (throw (ex-info "Unresolved qualified helper" {:reason :operation})))
         [target-ns vname])
       (cond
         (ec.ns/has-var? namespace s) [namespace s]
         (contains? core-helpers op) ["core" s]
         :else (throw (ex-info "Unresolved helper" {:reason :operation})))))))

(defn dependents
  "Return sorted cached proof targets in `conn` whose recorded dependencies
   include `target` (excluding `target` itself)."
  [conn target]
  (if-not (and conn (string? target) (seq target))
    []
    (->> (d/q [:find '?src :where ['?e :law/depends-on target] ['?e :law/source '?src]]
              (d/db conn))
         (map first)
         (remove #(= % target))
         distinct
         sort
         vec)))

;; Only a successful check in this exact binding generation can skip re-checking.
;; Datom rows on disk are never trusted without replaying on a fresh process.
(def ^:private verified-memory (atom {:generation nil :entries {}}))

(defn- stored-deps [stored]
  (let [v (:law/depends-on stored)]
    (cond
      (nil? v) #{}
      (set? v) v
      (sequential? v) (set v)
      :else #{v})))

(defn- repair-tx [stored scalar-row deps-set]
  (let [eid (or (:db/id stored) -1)
        old-deps (stored-deps stored)
        retracts (mapv (fn [d] [:db/retract eid :law/depends-on d])
                       (remove #(contains? deps-set %) old-deps))
        adds (mapv (fn [d] [:db/add eid :law/depends-on d])
                   (remove #(contains? old-deps %) deps-set))]
    (into (conj retracts (assoc scalar-row :db/id eid)) adds)))

(defn record-verified!
  "Check `compute-fn` against a content-addressed K10 Datom ledger and a
   generation-scoped in-process memory cache. `compute-fn` returns `[ok? result]`.
   Tampered or missing rows always re-run `compute-fn` and repair only on `ok?`."
  [conn {:keys [key source library theorem profile dependencies depends-on proof stamp]} compute-fn]
  (let [deps-set (set (or depends-on #{source}))
        scalar-row {:law/key key :law/source source :law/library library :law/theorem theorem
                    :law/profile profile :law/dependencies dependencies :law/proof proof}
        stored (when conn (d/entity (d/db conn) [:law/key key]))
        cached? (and stored
                     (= scalar-row (select-keys stored (keys scalar-row)))
                     (= deps-set (stored-deps stored)))
        generation (ec.env/binding-generation)
        mem-key [key proof stamp]
        snap @verified-memory
        prior (when (and cached? (= generation (:generation snap)))
                (get (:entries snap) mem-key))]
    (if prior
      [prior :memory cached?]
      (let [[ok? result] (compute-fn)]
        (when ok?
          (swap! verified-memory
                 (fn [cur]
                   (let [entries (if (= generation (:generation cur)) (:entries cur) {})
                         next-entries (if (>= (count entries) 64) {mem-key result} (assoc entries mem-key result))]
                     {:generation generation :entries next-entries})))
          (when (and conn (not cached?))
            (d/transact! conn (repair-tx stored scalar-row deps-set))))
        [result (if (and ok? cached?) :verified :miss) (and ok? cached?)]))))

(declare expand)

(defn- expand-expr [expr parameter namespace name stack budget definitions]
  (loop [x expr depth 0 definitions definitions]
    (when (or (> depth 128) (neg? (swap! budget dec)))
      (throw (ex-info "List expression too deep" {:reason :depth})))
    (cond
      (= x parameter) [depth definitions]
      (and (list? x) (= 2 (count x)) (= 'reverse (first x)))
      (recur (second x) (inc depth) definitions)
      (and (list? x) (= 2 (count x)) (symbol? (first x)) (not= parameter (first x)))
      (let [[target-ns helper] (resolve-callable namespace (first x))
            [calls deps] (expand (ec.ns/fetch target-ns helper) target-ns helper
                                 (conj stack (str namespace "/" name)) budget)]
        (recur (second x) (+ depth calls) (into definitions deps)))
      :else (throw (ex-info "Unsupported list expression" {:reason :expression})))))

(defn- expand [function namespace name stack budget]
  (let [qname (str namespace "/" name)]
    (when (or (contains? stack qname) (>= (count stack) 32))
      (throw (ex-info "Recursive list expression" {:reason :recursion})))
    ;; Read actual evaluator forms. A printed defn omits the defining
    ;; namespace, lexical environment and clause guards.
    (let [definition (ec.fn/definition function '[reverse])
          clauses (:clauses definition)
          {:keys [params body guarded? variadic?]} (first clauses)
          parameter (first params)]
      (when (:captured? definition)
        (throw (ex-info "Lexical environment present" {:reason :captured-definition})))
      (when-not (and (= namespace (:ns definition)) (= name (:name definition))
                     (not (:macro? definition)) (= 1 (count clauses))
                     (not guarded?) (not variadic?) (= 1 (count params))
                     (symbol? parameter) (not= 'reverse parameter)
                     (= 1 (count body)))
        (throw (ex-info "Expected a closed unary definition" {:reason :source-shape})))
      (when (or (seq (:bound definition)) (= name "reverse"))
        (throw (ex-info "Shadowed reverse" {:reason :shadowed-primitive})))
      (expand-expr (first body) parameter namespace name stack budget
                   [[qname (str parameter) (pr-str (first body))]]))))

(defn- normalized [function namespace name]
  (let [[depth deps] (expand function namespace name #{} (atom 256))]
    [depth (reduce (fn [form _] [:reverse form]) [:argument] (range depth)) deps false]))

(defn- normalized-target [function namespace name]
  (let [definition (ec.fn/definition function '[reverse])
        clauses (:clauses definition)
        {:keys [params body guarded? variadic?]} (first clauses)
        parameter (first params)
        expr (first body)]
    (if (and (not (:captured? definition))
             (= namespace (:ns definition)) (= name (:name definition))
             (not (:macro? definition)) (= 1 (count clauses))
             (not guarded?) (not variadic?) (= 1 (count params))
             (symbol? parameter) (not= 'reverse parameter) (not= '= parameter)
             (= 1 (count body))
             (list? expr) (= 3 (count expr)) (= '= (first expr))
             (or (= parameter (second expr)) (= parameter (nth expr 2))))
      (let [eq-def (ec.fn/definition function '[reverse =])]
        (when (or (seq (:bound eq-def)) (= name "reverse") (= name "="))
          (throw (ex-info "Shadowed primitive" {:reason :shadowed-primitive})))
        (let [target (if (= parameter (second expr)) (nth expr 2) (second expr))
              [depth deps] (expand-expr target parameter namespace name #{} (atom 256)
                                        [[(str namespace "/" name) (str parameter) (pr-str expr)]])]
          [depth (reduce (fn [form _] [:reverse form]) [:argument] (range depth)) deps true]))
      (normalized function namespace name))))

(defn- unchanged? [namespace name function source]
  (and (identical? function (ec.ns/fetch namespace name))
       (= source (if (nth source 3 false)
                   (normalized-target function namespace name)
                   (normalized function namespace name)))))

(def ^:private runtime-theorem ["Enchant" "NativeList" "restore"])

(def ^:private program-theorem ["Enchant" "Program" "sound"])

(defn- program-constant [family name]
  [:const ["Enchant" "Program" family name] []])

(defn- call [head & args]
  (reduce (fn [f x] [:app f x]) head args))

;; Read every constructor for the statement. Build the witness separately
;; from the pair count. Preserves is indexed by the actual syntax.
(defn- encode-form [form]
  (loop [t form size 0 out (program-constant "Form" "argument")]
    (cond
      (= [:argument] t) [size out]
      (and (vector? t) (= 2 (count t)) (= :reverse (first t)))
      (recur (second t) (inc size) (call (program-constant "Form" "reverse") out))
      :else (throw (ex-info "Unknown program constructor" {:reason :expression})))))

(defn- pairs [pair-count]
  (let [rev (program-constant "Form" "reverse") step (program-constant "Preserves" "pair")]
    (loop [n pair-count t (program-constant "Form" "argument")
           proof (program-constant "Preserves" "argument")]
      (if (zero? n) proof
        (recur (dec n) (call rev (call rev t)) (call step t proof))))))

(defn program-proposal
  "Build a candidate for replay. The kernel checks the proposed number
   of pairs against the resolved program. No execution authority follows."
  [graph form pair-count]
  (when-not (and (int? pair-count) (<= 0 pair-count))
    (throw (ex-info "Expected a natural number of pairs" {:reason :pair-count})))
  (let [u [:param ["u_1"]] [size t] (encode-form form)
        _ (when (> pair-count size)
            (throw (ex-info "Witness exceeds program size" {:reason :pair-count})))
        a [:var 1] xs [:var 0]
        lists [:const ["List"] [u]]
        result (call [:const ["Enchant" "Program" "run"] [u]] a t [:nat "0"] xs)
        goal [:pi [:sort [:succ u]] [:pi (call lists [:var 0])
              (call [:const ["Eq"] [[:succ u]]] (call lists a) result xs)]]
        proof [:lambda [:sort [:succ u]]
               (call [:const program-theorem [u]] [:var 0] t (pairs pair-count))]]
    (lean/propose graph ["Enchant" "preservesList"] [["u_1"]] goal proof)))

(defn- question [depth u runtime?]
  (let [a [:var 1] xs [:var 0] list-type [:const ["List"] [u]]
        rev [:const (if runtime? ["Enchant" "NativeList" "native"] ["List" "reverse"]) [u]]
        result (reduce (fn [v _] [:app [:app rev a] v]) xs (range depth))]
    [:pi [:sort [:succ u]] [:pi [:app list-type [:var 0]]
      [:app [:app [:app [:const ["Eq"] [[:succ u]]] [:app list-type a]] result] xs]]]))

;; Apply restore to the pair count. Keep every primitive application in
;; the separate goal so the kernel must unfold the pair interpreter.
(defn- witness [depth u candidate runtime?]
  (if runtime?
    [:lambda [:sort [:succ u]]
     [:app [:app [:const candidate [u]] [:var 0]] [:nat (str (quot depth 2))]]]
    [:const candidate [u]]))

(def ^:private program-library "c7800347ef54cf122ce26135ab97a17354076a6199c756eb40b5c6ac726d25ad")

;; Encode magnitude followed by a sign digit, with zero represented
;; by zero. No negation or multiplication can overflow at either bound.
(defn- label [v]
  (let [s (str v)]
    [:nat (cond (zero? v) "0" (neg? v) (str (subs s 1) "1") :else (str s "0"))]))

(defn- integers [xs]
  (loop [tail xs out []]
    (cond
      (not (list? tail)) (throw (ex-info "Expected a proper list" {:reason :domain}))
      (empty? tail) out
      (not (int? (first tail))) (throw (ex-info "Expected integers" {:reason :domain}))
      :else (recur (rest tail) (conj out (first tail))))))

(defn observation-proposal
  "Propose a single input/output equation. The same label denotes
   the same integer on both sides. Replay before relying on the equation."
  [graph form input output]
  (let [xs (integers input) ys (integers output)
        nat [:const ["Nat"] []]
        lists (call [:const ["List"] [:zero]] nat)
        encode (fn [values]
                 (reduce (fn [tail v]
                           (call [:const ["List" "cons"] [:zero]] nat (label v) tail))
                         (call [:const ["List" "nil"] [:zero]] nat) (rseq values)))
        t (second (encode-form form))
        actual (encode ys)
        result (call [:const ["Enchant" "Program" "run"] [:zero]] nat t [:nat "0"] (encode xs))
        goal (call [:const ["Eq"] [[:succ :zero]]] lists result actual)
        proof (call [:const ["Eq" "refl"] [[:succ :zero]]] lists actual)]
    (lean/propose graph ["Enchant" "observedList"] [] goal proof)))

(defn observe
  "Compare a resolved execution on one integer list with the pinned
   program model. A match says nothing about other inputs or later edits."
  [namespace name text input]
  (try
    (when-not (= program-library (identity/hash text))
      (throw (ex-info "Expected the program model" {:reason :unreviewed-library})))
    (integers input)
    (let [generation (ec.env/binding-generation)
          function (ec.ns/fetch namespace name)
          [_ form :as source] (normalized function namespace name)
          _ (when-not (unchanged? namespace name function source)
              (throw (ex-info "Definition changed" {:reason :definition-changed})))
          output (function input)
          graph (observation-proposal (lean/decode text) form input output)
          report (kernel/replay graph {})]
      (when-not (and (unchanged? namespace name function source)
                     (= generation (ec.env/binding-generation)))
        (throw (ex-info "Definition changed" {:reason :definition-changed})))
      {:status (if (= :checked (:status report)) :matched :unknown)
       :scope :single-execution :input input :observed output :form form :model report
       :compiler-proof-authority false})
    (catch Exception e
      {:status :unknown :reason (or (:reason (ex-data e)) :execution)
       :scope :single-execution :compiler-proof-authority false})))

(defn check!
  "Check whether the current unary definition preserves each integer list.
   Use a local pinned declaration library and reopen the same ledger to replay.
   An optional fifth argument fixes the kernel axiom policy explicitly."
  ([conn namespace name text] (check! conn namespace name text nil))
  ([conn namespace name text explicit-policy]
   (try
     (let [function (ec.ns/fetch namespace name)
           [depth form deps predicate? :as source] (normalized-target function namespace name)
           library (identity/hash text)
           program? (= library program-library)
           runtime? (or program? (= library "52a122911cf2aa4006ef5cd31e28e0be444accc35215ebe06d1dce0388add89f"))
           theorem (if program? program-theorem runtime-theorem)
           policy (if (some? explicit-policy) explicit-policy (if runtime? {} kernel/propext))
           profile (replay/profile-id (kernel-revision) policy 30000)
           dependencies (identity/hash [deps library])
           key (identity/hash [(if predicate? :list-law-eq-v4 :list-law-v4)
                               namespace name form dependencies profile])
           input '(1 2)
           _ (when-not (unchanged? namespace name function source)
               (throw (ex-info "Definition changed" {:reason :definition-changed})))
           ;; Loading the library and opening Datom can populate other
           ;; namespaces. Only require a stable world across execution.
           generation (ec.env/binding-generation)
           observed (function input)]
       (cond
         (or (not= generation (ec.env/binding-generation))
             (not (unchanged? namespace name function source)))
         {:status :unknown :reason :definition-changed}
         (if predicate? (not= true observed) (not= input observed))
         (if predicate?
           {:status :refuted :input input :expected true :observed observed :counterexample [input]}
           {:status :refuted :input input :observed observed})
         (and (not runtime?)
              (not= "9b965329450f4cc233e84c7aa8cd1c07f9e3722ae4895788f20cc33b3f238aba" library))
         {:status :unknown :reason :unreviewed-library}
         :else
         (let [graph (lean/decode text) u [:param ["u_1"]] goal (when-not program? (question depth u runtime?))
               matches (cond
                         runtime? [theorem]
                         :else (lean/candidates graph goal))
               candidate (first matches)]
           (if-not (and (= 1 (count matches)) (or (not runtime?) (= candidate theorem))
                        (= :thm (get-in graph [:declarations candidate :kind])))
             {:status :unknown :reason :no-unique-theorem}
             (let [proposal (if program? (program-proposal graph form (quot depth 2))
                              (lean/propose graph ["Enchant" "preservesList"] [["u_1"]] goal
                                            (witness depth u candidate runtime?)))
                   proof (identity/hash (lean/encode proposal))
                   depends-on (set (map first deps))
                   [report cache cached?]
                   (record-verified! conn
                     {:key key :source (str namespace "/" name) :library library
                      :theorem (ec.data.json/encode candidate) :profile profile
                      :dependencies dependencies :depends-on depends-on :proof proof
                      :stamp [policy (:records proposal)]}
                     (fn []
                       (let [r (kernel/replay proposal policy)]
                         [(and (= :checked (:status r)) (unchanged? namespace name function source)) r])))]
               (cond
                 (not= :checked (:status report)) report
                 (not (unchanged? namespace name function source))
                 {:status :unknown :reason :definition-changed}
                 :else
                 {:status :conditional :model report :theorem candidate
                  :search (if cached? :replayed :discovered) :key key
                  :cache cache :profile profile :dependencies dependencies :proof proof
                  :reverse-calls depth
                  :form form
                  :semantics (cond program? :resolved-list-program runtime? :proper-list-buffer :else :list-reversal)
                  :assumptions [(if runtime? :runtime-implements-buffer-model :native-reverse-is-list-reversal)
                                (if program? :resolved-forms-follow-call-semantics :source-agrees-with-execution)
                                :integer-list-equality-is-structural]
                  :compiler-proof-authority false}))))))
     (catch Exception e {:status :unknown :reason (or (:reason (ex-data e)) :execution)
                         :message (str e)}))))

(defn prover
  "Create a namespace-scoped prover for the integer-list identity question.
   It interprets the quoted law in the explicit namespace on every invocation."
  [conn namespace text]
  (fn [plan]
    (let [[op bindings expr :as goal] (:goal plan)
          x (first bindings)
          call (when (list? expr) (second expr))]
      (if (and (= op :forall) (symbol? x) (list? call) (symbol? (first call))
               (not= x (first call)) (not= x '=)
               (= (list :forall [x '(list-of int?)] (list '= (list (first call) x) x)) goal))
        (check! conn namespace (str (first call)) text)
        {:status :unknown :reason :unsupported-goal}))))

;; Dihedral group D4 normalization for ARC 2D grid symmetries and invariants.
;; Every element is [rot flip?] = rot90^rot o (if flip? flip-h id), with rot in 0..3.
(def ^:private symmetry-primitives '[mapv vec reverse apply vector count first = *])

(defn- mod4 [n]
  (let [r (rem n 4)] (if (neg? r) (+ r 4) r)))

(defn- d4-compose [[r2 f2] [r1 f1]]
  (if f2 [(mod4 (- r2 r1)) (not f1)] [(mod4 (+ r2 r1)) f1]))

(defn- grid-flip-h [g] (mapv (fn [row] (vec (reverse row))) g))
(defn- grid-transpose [g] (apply mapv vector g))
(defn- grid-rot90 [g] (grid-flip-h (grid-transpose g)))

(defn- apply-d4 [[rot flip?] g]
  (let [base (if flip? (grid-flip-h g) g)]
    (loop [i 0 acc base] (if (= i rot) acc (recur (inc i) (grid-rot90 acc))))))

;; A 2x3 asymmetric grid separates every distinct pair of elements in D4
;; as well as height vs. width projections.
(def ^:private symmetry-witness [[1 2 3] [4 5 6]])

(defn- read-symmetry-fn [namespace name]
  (let [function (ec.ns/fetch namespace name)
        definition (ec.fn/definition function symmetry-primitives)
        clauses (:clauses definition)
        {:keys [params body guarded? variadic?]} (first clauses)
        parameter (first params)]
    (when (:captured? definition)
      (throw (ex-info "Lexical environment present" {:reason :captured-definition})))
    (when-not (and (= namespace (:ns definition)) (= name (:name definition))
                   (not (:macro? definition)) (= 1 (count clauses))
                   (not guarded?) (not variadic?) (= 1 (count params))
                   (symbol? parameter) (= 1 (count body)))
      (throw (ex-info "Expected a closed unary symmetry definition" {:reason :source-shape})))
    (when (or (seq (:bound definition))
              (contains? (set symmetry-primitives) parameter)
              (contains? (set (map str symmetry-primitives)) name))
      (throw (ex-info "Shadowed symmetry primitive" {:reason :shadowed-primitive})))
    {:function function :parameter parameter :body (first body)}))

(defn- flip-row-fn? [form]
  (and (list? form) (= 3 (count form)) (or (= 'fn (first form)) (= 'fn* (first form)))
       (let [[_ params body] form
             p (when (and (vector? params) (= 1 (count params)) (symbol? (first params)))
                 (first params))]
         (and p (not= p 'vec) (not= p 'reverse)
              (= body (list 'vec (list 'reverse p)))))))

(declare eval-grid-expr)

(defn- expand-grid-helper [namespace name stack budget nonempty? deps]
  (let [qname (str namespace "/" name)]
    (when (or (contains? stack qname) (>= (count stack) 32))
      (throw (ex-info "Recursive symmetry definition" {:reason :recursion})))
    (let [{:keys [parameter body]} (read-symmetry-fn namespace name)]
      (swap! deps conj [qname (str parameter) (pr-str body)])
      (eval-grid-expr namespace {parameter [:grid [0 false]]} body (conj stack qname) budget nonempty? deps))))

(defn- eval-grid-let [namespace locals bindings body stack budget nonempty? deps]
  (when-not (and (vector? bindings) (even? (count bindings)))
    (throw (ex-info "Expected flat let bindings" {:reason :expression})))
  (let [env (reduce (fn [acc [pat init]]
                      (when-not (and (symbol? pat) (not (contains? (set symmetry-primitives) pat)))
                        (throw (ex-info "Expected symbol binding in symmetry let" {:reason :expression})))
                      (assoc acc pat (eval-grid-expr namespace acc init stack budget nonempty? deps)))
                    locals (partition 2 bindings))]
    (eval-grid-expr namespace env body stack budget nonempty? deps)))

(defn- eval-grid-expr [namespace locals form stack budget nonempty? deps]
  (when (neg? (swap! budget dec))
    (throw (ex-info "Symmetry expression too deep" {:reason :depth})))
  (cond
    (symbol? form)
    (or (get locals form) (throw (ex-info "Unbound symmetry input" {:reason :free-name})))

    (and (list? form) (seq form))
    (let [op (first form)]
      (cond
        (and (= op 'let) (= 3 (count form)))
        (eval-grid-let namespace locals (second form) (nth form 2) stack budget nonempty? deps)

        (and (= op 'vec) (= 2 (count form))
             (list? (second form)) (= 2 (count (second form))) (= 'reverse (first (second form))))
        (let [[tag g] (eval-grid-expr namespace locals (second (second form)) stack budget nonempty? deps)]
          (when-not (= :grid tag) (throw (ex-info "Expected grid expression" {:reason :expression})))
          [:grid (d4-compose [2 true] g)])

        (and (= op 'mapv) (= 3 (count form)) (flip-row-fn? (second form)))
        (let [[tag g] (eval-grid-expr namespace locals (nth form 2) stack budget nonempty? deps)]
          (when-not (= :grid tag) (throw (ex-info "Expected grid expression" {:reason :expression})))
          [:grid (d4-compose [0 true] g)])

        (and (= op 'apply) (= 4 (count form)) (= 'mapv (second form)) (= 'vector (nth form 2)))
        (let [[tag g] (eval-grid-expr namespace locals (nth form 3) stack budget nonempty? deps)]
          (when-not (= :grid tag) (throw (ex-info "Expected grid expression" {:reason :expression})))
          (reset! nonempty? true)
          [:grid (d4-compose [3 true] g)])

        (and (= op 'count) (= 2 (count form)))
        (let [inner (second form)]
          (if (and (list? inner) (= 2 (count inner)) (= 'first (first inner)))
            (let [[tag [rot _]] (eval-grid-expr namespace locals (second inner) stack budget nonempty? deps)]
              (when-not (= :grid tag) (throw (ex-info "Expected grid expression" {:reason :expression})))
              (reset! nonempty? true)
              [:dim (if (even? rot) :width :height)])
            (let [[tag [rot _]] (eval-grid-expr namespace locals inner stack budget nonempty? deps)]
              (when-not (= :grid tag) (throw (ex-info "Expected grid expression" {:reason :expression})))
              [:dim (if (even? rot) :height :width)])))

        (and (= op '*) (= 3 (count form)))
        (let [[t1 d1] (eval-grid-expr namespace locals (second form) stack budget nonempty? deps)
              [t2 d2] (eval-grid-expr namespace locals (nth form 2) stack budget nonempty? deps)]
          (when-not (and (= :dim t1) (= :dim t2))
            (throw (ex-info "Expected grid dimensions" {:reason :expression})))
          [:dim-prod (vec (sort [d1 d2]))])

        (and (= 2 (count form)) (symbol? op) (not (contains? locals op)))
        (let [[target-ns helper] (resolve-callable namespace op)
              [tag arg-g] (eval-grid-expr namespace locals (second form) stack budget nonempty? deps)
              [htag h-g] (expand-grid-helper target-ns helper stack budget nonempty? deps)]
          (when-not (and (= :grid tag) (= :grid htag))
            (throw (ex-info "Expected unary grid transform" {:reason :expression})))
          [:grid (d4-compose h-g arg-g)])

        :else (throw (ex-info "Unsupported symmetry expression" {:reason :expression}))))

    :else (throw (ex-info "Unsupported symmetry expression" {:reason :expression}))))

(defn- eval-symmetry-witness [[tag v]]
  (case tag
    :grid (apply-d4 v symmetry-witness)
    :dim (if (= :height v) (count symmetry-witness) (count (first symmetry-witness)))
    :dim-prod (reduce * 1 (map #(if (= :height %) (count symmetry-witness) (count (first symmetry-witness))) v))))

(defn- check-symmetry-pred [namespace locals form stack budget nonempty? deps]
  (cond
    ;; Handle unexpanded (and p1 p2 ...) as well as macroexpanded (let [t a] (if t b t))
    (and (list? form) (<= 2 (count form)) (= 'and (first form)))
    (do
      (when (or (contains? locals 'and) (ec.ns/has-var? namespace "and"))
        (throw (ex-info "Shadowed symmetry primitive" {:reason :shadowed-primitive})))
      (loop [ps (rest form) last-r {:status :conditional}]
        (if (empty? ps)
          last-r
          (let [r (check-symmetry-pred namespace locals (first ps) stack budget nonempty? deps)]
            (if (= :refuted (:status r)) r (recur (rest ps) r))))))

    ;; Recognize macroexpanded (and a b) -> (let [t a] (if t b t))
    (and (list? form) (= 3 (count form)) (= 'let (first form))
         (vector? (second form)) (= 2 (count (second form)))
         (let [[tmp init] (second form) body (nth form 2)]
           (and (symbol? tmp) (list? body) (= 4 (count body)) (= 'if (first body))
                (= tmp (second body)) (= tmp (nth body 3)))))
    (let [[_ [_ init] [_ _ rhs _]] form
          r1 (check-symmetry-pred namespace locals init stack budget nonempty? deps)]
      (if (= :refuted (:status r1)) r1
        (check-symmetry-pred namespace locals rhs stack budget nonempty? deps)))

    (and (list? form) (= 3 (count form)) (= 'let (first form)))
    (let [[_ bindings body] form]
      (when-not (and (vector? bindings) (even? (count bindings)))
        (throw (ex-info "Expected flat let bindings" {:reason :expression})))
      (let [env (reduce (fn [acc [pat init]]
                          (when-not (and (symbol? pat) (not (contains? (set symmetry-primitives) pat)))
                            (throw (ex-info "Expected symbol binding" {:reason :expression})))
                          (assoc acc pat (eval-grid-expr namespace acc init stack budget nonempty? deps)))
                        locals (partition 2 bindings))]
        (check-symmetry-pred namespace env body stack budget nonempty? deps)))

    (and (list? form) (= 3 (count form)) (= '= (first form)))
    (let [lhs (eval-grid-expr namespace locals (second form) stack budget nonempty? deps)
          rhs (eval-grid-expr namespace locals (nth form 2) stack budget nonempty? deps)]
      (when-not (= (first lhs) (first rhs))
        (throw (ex-info "Mismatched symmetry comparison" {:reason :expression})))
      (if (= lhs rhs)
        {:status :conditional :left-element lhs :right-element rhs}
        {:status :refuted :counterexample [symmetry-witness]
         :left (eval-symmetry-witness lhs) :right (eval-symmetry-witness rhs)}))

    :else
    (let [[tag g :as res] (eval-grid-expr namespace locals form stack budget nonempty? deps)]
      (when-not (= :grid tag)
        (throw (ex-info "Expected grid symmetry law" {:reason :expression})))
      (if (= [0 false] g)
        {:status :conditional :left-element res :right-element [:grid [0 false]]}
        {:status :refuted :counterexample [symmetry-witness]
         :expected symmetry-witness :observed (eval-symmetry-witness res)}))))

(defn check-symmetry
  "Verify a 2D grid dihedral (D4) symmetry or dimension-invariance law
   natively by group normalization. Refutations report a 2x3 witness grid.
   Pass an optional Datom `conn` to record and verify content-addressed K10 entries."
  ([namespace name] (check-symmetry namespace name nil))
  ([namespace name conn]
   (try
     (let [generation (ec.env/binding-generation)
           {:keys [function parameter body]} (read-symmetry-fn namespace name)
           source (str namespace "/" name)
           nonempty? (atom false)
           budget (atom 512)
           deps (atom [[source (str parameter) (pr-str body)]])
           result (check-symmetry-pred namespace {parameter [:grid [0 false]]} body #{source} budget nonempty? deps)]
       (when-not (and (= generation (ec.env/binding-generation))
                      (identical? function (ec.ns/fetch namespace name)))
         (throw (ex-info "Definition changed" {:reason :definition-changed})))
       (let [base (merge {:scope :grid-symmetry :method :dihedral-normalization
                          :assumptions [(if @nonempty? :nonempty-rectangular-grid :rectangular-grid)
                                        :faithful-reflection]
                          :compiler-proof-authority false}
                         (dissoc result :left-element :right-element))]
         (if (and conn (= :conditional (:status base)))
           (let [dep-list (vec (distinct @deps))
                 dependencies (identity/hash dep-list)
                 profile (replay/profile-id (verifier-revision) {} 0)
                 key (identity/hash [:grid-symmetry-v1 source dependencies profile])
                 proof (identity/hash [:dihedral-normalization (:assumptions base) dep-list])
                 [verdict cache _]
                 (record-verified! conn
                   {:key key :source source :library "" :theorem "\"dihedral-normalization\""
                    :profile profile :dependencies dependencies
                    :depends-on (set (map first dep-list)) :proof proof
                    :stamp [:grid-symmetry (:assumptions base)]}
                   (fn [] [true base]))]
             (assoc verdict :key key :profile profile :dependencies dependencies :proof proof :cache cache))
           base)))
     (catch Exception e
       {:status :unknown :reason (or (:reason (ex-data e)) :resolution)
        :compiler-proof-authority false}))))
