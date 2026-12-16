(ns dev.verify.law
  (:require [logic.lean :as lean] [logic.kernel :as kernel]
            [logic.proof.identity :as identity]
            [datom :as d] [datom.store.ec :as disk]))

;; Persist search hints only. Never turn a database row into proof authority.
(def schema
  [{:db/ident :law/key :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :law/source :db/valueType :db.type/string :db/index true}
   {:db/ident :law/library :db/valueType :db.type/string}
   {:db/ident :law/theorem :db/valueType :db.type/string}])

(defn open [path]
  (if path (d/connect-with (disk/open path) schema) (d/connect schema)))

(defn- lookup [db key]
  (ffirst (d/q '[:find ?name :in $ ?key
                 :where [?e :law/key ?key] [?e :law/theorem ?name]] db key)))

(defn- normalized [function namespace name]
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
    (loop [x (first body) depth 0 form [:argument]]
      (cond
        (= x parameter) [depth form]
        (and (list? x) (= 2 (count x)) (= 'reverse (first x)))
        (recur (second x) (inc depth) [:reverse form])
        :else (throw (ex-info "Unsupported list expression" {:reason :expression}))))))

(defn- unchanged? [namespace name function source]
  (and (identical? function (ec.ns/fetch namespace name))
       (= source (normalized function namespace name))))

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
   Use a local pinned declaration library and reopen the same ledger to replay."
  [conn namespace name text]
  (try
    (let [function (ec.ns/fetch namespace name)
          [depth form :as source] (normalized function namespace name)
          library (identity/hash text)
          program? (= library program-library)
          runtime? (or program? (= library "52a122911cf2aa4006ef5cd31e28e0be444accc35215ebe06d1dce0388add89f"))
          theorem (if program? program-theorem runtime-theorem)
          key (identity/hash (if program? [:resolved-list-v1 namespace name form library]
                               [:reverse-list-v3 namespace name depth library]))
          cached (lookup (d/db conn) key)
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
        (not= input observed) {:status :refuted :input input :observed observed}
        (and (not runtime?)
             (not= "9b965329450f4cc233e84c7aa8cd1c07f9e3722ae4895788f20cc33b3f238aba" library))
        {:status :unknown :reason :unreviewed-library}
        :else
        (let [graph (lean/decode text) u [:param ["u_1"]] goal (when-not program? (question depth u runtime?))
              matches (cond
                        cached [(ec.data.json/decode cached)]
                        runtime? [theorem]
                        :else (lean/candidates graph goal))
              candidate (first matches)]
          (if-not (and (= 1 (count matches)) (or (not runtime?) (= candidate theorem))
                       (= :thm (get-in graph [:declarations candidate :kind])))
            {:status :unknown :reason :no-unique-theorem}
            (let [proposal (if program? (program-proposal graph form (quot depth 2))
                             (lean/propose graph ["Enchant" "preservesList"] [["u_1"]] goal
                                           (witness depth u candidate runtime?)))
                  report (kernel/replay proposal (if runtime? {} kernel/propext))]
              (cond
                (not= :checked (:status report)) report
                (not (unchanged? namespace name function source))
                {:status :unknown :reason :definition-changed}
                :else
                (do
                  (when-not cached
                    (d/transact! conn [{:db/id -1 :law/key key :law/source (str namespace "/" name)
                                        :law/library library :law/theorem (ec.data.json/encode candidate)}]))
                  (when-not (unchanged? namespace name function source)
                    (throw (ex-info "Definition changed" {:reason :definition-changed})))
                  {:status :conditional :model report :theorem candidate
                   :search (if cached :replayed :discovered) :key key
                   :reverse-calls depth
                   :form form
                   :semantics (cond program? :resolved-list-program runtime? :proper-list-buffer :else :list-reversal)
                   :assumptions [(if runtime? :runtime-implements-buffer-model :native-reverse-is-list-reversal)
                                 (if program? :resolved-forms-follow-call-semantics :source-agrees-with-execution)
                                 :integer-list-equality-is-structural]
                   :compiler-proof-authority false})))))))
    (catch Exception e {:status :unknown :reason (or (:reason (ex-data e)) :execution)
                        :message (str e)})))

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
