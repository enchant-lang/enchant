;; Complete dependency discovery for an engine-owned, closed query fragment.
;; Includes negative, empty, database-builtin (`get-else`, `missing?`), closed
;; pure-value predicate/function clauses, and (when supplied) closed Datalog
;; rule sets. No caller-provided attribute assertion, computed provider,
;; arbitrary host call, or raw database escape is trusted.
(ns compiler.datalog.read-plan
 (:require [compiler.datalog.parse :as parse] [compiler.datalog.relation :as relation]
           [compiler.datalog.agg :as agg]))

(def ^:private PURE-PRED-OPS
  "Closed whitelist of total/pure value predicates and functions that never
   read external state or `$`."
  #{(symbol "=") (symbol "not=") (symbol "<") (symbol "<=") (symbol ">") (symbol ">=")
    (symbol "contains?") (symbol "nil?") (symbol "some?") (symbol "true?") (symbol "false?")
    (symbol "boolean?") (symbol "string?") (symbol "number?") (symbol "int?") (symbol "float?")
    (symbol "keyword?") (symbol "symbol?") (symbol "vector?") (symbol "map?") (symbol "set?")
    (symbol "empty?") (symbol "count") (symbol "first") (symbol "second") (symbol "nth")
    (symbol "get") (symbol "str") (symbol "name") (symbol "namespace")
    (symbol "+") (symbol "-") (symbol "*") (symbol "inc") (symbol "dec")
    (symbol "min") (symbol "max") (symbol "abs") (symbol "and") (symbol "or") (symbol "not")
    (symbol "ground")})

(defn- safe-builtin-arg?
  "True when an argument is a pure variable or ground scalar literal
   (never `$` or a nested call form)."
  [x]
  (or (parse/variable? x)
      (parse/blank? x)
      (nil? x)
      (boolean? x)
      (number? x)
      (string? x)
      (keyword? x)))

(defn- safe-pure-arg?
  "True when an argument to a pure value predicate/function is a variable,
   blank, scalar literal, or a small flat set/vector of scalars/variables."
  [x]
  (or (safe-builtin-arg? x)
      (and (or (set? x) (vector? x))
           (<= (count x) 64)
           (every? safe-builtin-arg? x))))

(defn- safe-out-binding?
  "True when the output binding of a function clause `[(op ...) ?out]` is a
   plain variable, blank, or flat vector of variables/blanks."
  [x]
  (or (parse/variable? x)
      (parse/blank? x)
      (and (vector? x) (<= (count x) 16)
           (every? (fn [el] (or (parse/variable? el) (parse/blank? el))) x))))

(defn- db-builtin-or-pure-pred-attributes
  "Exact attribute set for a closed `get-else`, `missing?`, or whitelisted pure
   predicate/function clause, else nil."
  [clause]
  (when (and (vector? clause) (seq clause) (list? (get clause 0)))
    (let [form (into [] (get clause 0))
          op (get form 0)]
      (cond
        ;; [(get-else $ ?e :attr default) ?v]
        (and (= op (symbol "get-else"))
             (= 2 (count clause))
             (= 5 (count form))
             (= (symbol "$") (get form 1))
             (safe-builtin-arg? (get form 2))
             (keyword? (get form 3))
             (nil? (relation/relation (get form 3)))
             (safe-builtin-arg? (get form 4))
             (safe-builtin-arg? (get clause 1)))
          #{(get form 3)}
        ;; [(missing? $ ?e :attr)]
        (and (= op (symbol "missing?"))
             (= 1 (count clause))
             (= 4 (count form))
             (= (symbol "$") (get form 1))
             (safe-builtin-arg? (get form 2))
             (keyword? (get form 3))
             (nil? (relation/relation (get form 3))))
          #{(get form 3)}
        ;; [(pure-op arg1 ...)] or [(pure-op arg1 ...) ?out]
        (and (contains? PURE-PRED-OPS op)
             (<= 1 (count clause) 2)
             (<= 2 (count form) 16)
             (every? safe-pure-arg? (rest form))
             (or (= 1 (count clause)) (safe-out-binding? (get clause 1))))
          #{}
        :else nil))))

(defn- rule-index
  "Group a closed rule vector `[[(name ?a ...) body...] ...]` into
   `{name-sym -> [body-clauses ...]}` or nil if malformed."
  [rules]
  (when (and (vector? rules) (<= 1 (count rules) 64))
    (reduce
      (fn [acc rule]
        (when acc
          (when (and (vector? rule) (>= (count rule) 2) (list? (first rule)))
            (let [head (into [] (first rule))
                  rname (get head 0)
                  params (rest head)
                  body (vec (rest rule))]
              (when (and (symbol? rname)
                         (every? safe-builtin-arg? params)
                         (seq body))
                (update acc rname (fnil into []) body))))))
      {} rules)))

(defn- clause-attributes* [clause depth rmap seen-rules]
  (when (< depth 32)
    (cond
      ;; Rule invocation `(rule-name ?a ...)` when a closed rule map is provided
      (and (map? rmap) (list? clause) (seq clause) (symbol? (first clause)))
        (let [rname (first clause)
              args (rest clause)]
          (when (and (contains? rmap rname) (every? safe-builtin-arg? args))
            (if (contains? seen-rules rname)
              #{}
              (let [seen2 (conj seen-rules rname)
                    reads (mapv (fn [c] (clause-attributes* c (inc depth) rmap seen2))
                                (get rmap rname))]
                (when (every? some? reads) (reduce into #{} reads))))))

      (and (vector? clause) (<= 1 (count clause) 64))
        (cond
          (parse/pattern-clause? clause)
            (when (and (<= 3 (count clause) 4) (keyword? (get clause 1))
                       (nil? (relation/relation (get clause 1))))
              #{(get clause 1)})
          (contains? #{:and :or :not :or-join :not-join} (first clause))
            (let [join? (contains? #{:or-join :not-join} (first clause))
                  variables (when join? (get clause 1))
                  children (vec (drop (if join? 2 1) clause))]
              (when (and (seq children)
                         (or (not join?) (and (vector? variables) (every? parse/variable? variables))))
                (let [reads (mapv (fn [c] (clause-attributes* c (inc depth) rmap seen-rules)) children)]
                  (when (every? some? reads) (reduce into #{} reads)))))
          ;; Wrapped rule invocation `[(rule-name ?a ...)]`
          (and (map? rmap) (= 1 (count clause)) (list? (get clause 0))
               (symbol? (first (get clause 0)))
               (contains? rmap (first (get clause 0))))
            (clause-attributes* (get clause 0) depth rmap seen-rules)
          :else (db-builtin-or-pure-pred-attributes clause))
      :else nil)))

(defn clause-attributes [clause depth]
  (clause-attributes* clause depth nil #{}))

(defn attributes-with-rules
  "Complete attribute set for a closed query fragment, optionally resolving
   closed Datalog rules supplied via `%`. Returns a sorted vector of attribute
   keywords, or nil (fail closed)."
  [parsed rules]
  (let [clauses (:where parsed)
        kind (parse/find-kind parsed)
        elements (case kind :scalar [(first (:find parsed))]
                            :collection [(first (first (:find parsed)))]
                            :tuple (first (:find parsed))
                            (:find parsed))
        in-forms (parse/input-forms parsed)
        has-rules-in? (some parse/rules-var? in-forms)
        rmap (when has-rules-in? (rule-index rules))]
    (when (and (<= 1 (count clauses) 64)
               (or (not has-rules-in?) (some? rmap))
               (every? (fn [x] (or (parse/variable? x) (agg/aggregate-form? x))) elements)
               (every? (fn [f] (or (parse/variable? f)
                                   (parse/collection-binding? f)
                                   (and (some? rmap) (parse/rules-var? f))))
                       in-forms))
      (let [reads (mapv (fn [c] (clause-attributes* c 0 rmap #{})) clauses)]
        (when (every? some? reads)
          (let [all (reduce into #{} reads)]
            (when (seq all) (vec (sort all)))))))))

(defn attributes [parsed]
  (attributes-with-rules parsed nil))
