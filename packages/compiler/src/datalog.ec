;; compiler/datalog.ec — the least-fixpoint kernel for recursive rules.
;;
;; `compiler.datalog.fixpoint` lowers a rule program over integer-interned
;; predicates and constants to the wire format below, and this file runs it to
;; a fixpoint. It used to run in a Rust crate behind a native binding; it is
;; Enchant now, with the same wire format, results and order.
;;
;; The asymptotic axes (magic sets, PreM) are rule rewrites over rule DATA and
;; live in `datom.query.magic` / `prem`; this file is only the evaluator.

(ns compiler.datalog)

;; ── the wire encoding ───────────────────────────────────────────────
;;
;; A term is {0 slot} (variable) or {1 const} (constant). An atom is
;; {pred [terms...]}. A rule is {head [body-items...]}. Predicates and
;; constants are integers the CALLER interns; this file never sees a symbol.

(defn var-term [slot] (ec.core.collections.tuple/from-list (to-list [0 slot])))
(defn const-term [c] (ec.core.collections.tuple/from-list (to-list [1 c])))

(defn atom
  "An atom {pred [terms]}."
  [pred terms]
  (ec.core.collections.tuple/from-list (to-list [pred (to-list terms)])))

;; ── body items (tagged: atom vs computed) ───────────────────────────
;; A rule body is a list of items. Each is either a relation-atom or a
;; computed value (arithmetic/comparison over already-bound variables).

(defn atom-item
  "A body item wrapping an atom: {0 {pred [terms]}}."
  [a]
  (ec.core.collections.tuple/from-list (to-list [0 a])))

(def OP-CODES
  {:+ 0 :- 1 :* 2 :min 3 :max 4
   :< 10 :<= 11 :> 12 :>= 13 :== 14 :!= 15})

(defn computed-item
  "A body item computing `op` over `args` into `out`:
   {1 op-code [args] out}. `op` is a keyword from OP-CODES."
  [op args out]
  (let [code (get OP-CODES op)]
    (when (nil? code) (throw (ex-info "unknown computed op" {:op op})))
    (ec.core.collections.tuple/from-list (to-list [1 code (to-list args) out]))))

(defn rule
  "A rule {head [body-items]}."
  [head body]
  (ec.core.collections.tuple/from-list (to-list [head (to-list body)])))

(defn edb-relation
  "An EDB entry {pred arity flat-tuples}. `tuples` is a seq of int vectors;
   they are flattened row-major."
  [pred arity tuples]
  (let [flat (reduce (fn [acc t] (into acc (to-list t))) [] (to-list tuples))]
    (ec.core.collections.tuple/from-list (to-list [pred arity (to-list flat)]))))

;; ── reading the wire ────────────────────────────────────────────────
;; A parsed term is [:var slot] or [:const c].

(defn- parse-term [t]
  (if (= 0 (nth t 0)) [:var (nth t 1)] [:const (nth t 1)]))

(defn- parse-atom [a]
  {:pred (nth a 0) :terms (mapv parse-term (nth a 1))})

(defn- parse-rule [r]
  {:head (parse-atom (nth r 0))
   :body (mapv (fn [item]
                 (if (= 0 (nth item 0))
                   {:rel (parse-atom (nth item 1))}
                   {:op (nth item 1) :args (mapv parse-term (nth item 2))
                    :out (parse-term (nth item 3))}))
               (nth r 1))})

(defn- load-edb
  "Fold EDB entries into [rels arities]: pred -> #{row}, pred -> arity."
  [rels arities edb]
  (reduce (fn [acc entry]
            (let [pred (nth entry 0)
                  arity (max 0 (nth entry 1))
                  rows (if (pos? arity) (mapv vec (partition arity (vec (nth entry 2)))) [])]
              [(update (nth acc 0) pred (fnil into #{}) rows)
               (assoc (nth acc 1) pred arity)]))
          [rels arities]
          edb))

;; ── evaluation ──────────────────────────────────────────────────────

(defn- term-val [env t]
  (if (= :const (nth t 0)) (nth t 1) (get env (nth t 1))))

(defn- compute [op a b]
  (cond
    (= op 0) (+ a b)
    (= op 1) (- a b)
    (= op 2) (* a b)
    (= op 3) (min a b)
    (= op 4) (max a b)
    (= op 10) (if (< a b) 1 0)
    (= op 11) (if (<= a b) 1 0)
    (= op 12) (if (> a b) 1 0)
    (= op 13) (if (>= a b) 1 0)
    (= op 14) (if (= a b) 1 0)
    (= op 15) (if (not= a b) 1 0)
    :else nil))

(defn- unify-row
  "`env` extended so the atom's terms match `row`, or nil."
  [env terms row]
  (when (= (count terms) (count row))
    (loop [i 0 env env]
      (if (= i (count terms))
        env
        (let [t (nth terms i) fv (nth row i)]
          (if (= :const (nth t 0))
            (when (= (nth t 1) fv) (recur (inc i) env))
            (let [slot (nth t 1) bound (get env slot)]
              (cond
                (nil? bound) (recur (inc i) (assoc env slot fv))
                (= bound fv) (recur (inc i) env)
                :else nil))))))))

(defn- eval-body
  "Head rows of `rule` derivable from `rels`, depth-first over body items."
  [rule idx env rels out]
  (let [body (:body rule)]
    (if (= idx (count body))
      (let [row (mapv (fn [t] (term-val env t)) (:terms (:head rule)))]
        (if (some nil? row) out (conj out row)))
      (let [item (nth body idx)]
        (if-let [a (:rel item)]
          (reduce (fn [out row]
                    (if-let [env2 (unify-row env (:terms a) row)]
                      (eval-body rule (inc idx) env2 rels out)
                      out))
                  out
                  (get rels (:pred a)))
          (let [vals (mapv (fn [t] (term-val env t)) (:args item))]
            (if (or (not= 2 (count vals)) (some nil? vals))
              out
              (let [v (compute (:op item) (nth vals 0) (nth vals 1))
                    o (:out item)]
                (cond
                  (nil? v) out
                  (= :const (nth o 0)) (if (= v (nth o 1)) (eval-body rule (inc idx) env rels out) out)
                  :else (let [bound (get env (nth o 1))]
                          (cond
                            (nil? bound) (eval-body rule (inc idx) (assoc env (nth o 1) v) rels out)
                            (= bound v) (eval-body rule (inc idx) env rels out)
                            :else out)))))))))))

(defn- fixpoint
  "Apply every rule to the relations until no rule derives a new row."
  [rules rels]
  (loop [rels rels]
    (let [derived (mapv (fn [r] [(:pred (:head r)) (eval-body r 0 {} rels [])]) rules)
          step (reduce (fn [acc d]
                         (let [pred (nth d 0)
                               before (get (nth acc 0) pred #{})
                               after (into before (nth d 1))]
                           [(assoc (nth acc 0) pred after)
                            (or (nth acc 1) (not= (count before) (count after)))]))
                       [rels false]
                       derived)]
      (if (nth step 1) (recur (nth step 0)) (nth step 0)))))

(defn- run
  "[arity flat-rows] for `query-pred` after the fixpoint over `edbs`, rows in
   ascending order; with `seed`, only rows whose first column is `seed`."
  [rules edbs query-pred seed]
  (let [rules (mapv parse-rule rules)
        loaded (reduce (fn [acc edb] (load-edb (nth acc 0) (nth acc 1) edb)) [{} {}] edbs)
        arities (reduce (fn [a r] (if (contains? a (:pred (:head r)))
                                    a
                                    (assoc a (:pred (:head r)) (count (:terms (:head r))))))
                        (nth loaded 1) rules)
        rows (get (fixpoint rules (nth loaded 0)) query-pred #{})
        rows (if (some? seed) (filter (fn [r] (= seed (first r))) rows) rows)]
    [(get arities query-pred 0) (vec (apply concat (sort rows)))]))

;; ── strategies ──────────────────────────────────────────────────────

(defn eval
  "Run `rules` (a seq of rule tuples) over `edb` (a seq of edb-relation
   tuples), returning the `query-pred` relation as `[arity flat-tuples]`.
   `idb` and `strategy` are accepted for the wire contract; every strategy
   computes the same least fixpoint."
  [rules _idb edb query-pred _strategy]
  (run rules [edb] query-pred nil))

(defn eval-magic
  "The fixpoint for a query whose first argument is `seed`."
  [rules _idb edb query-pred seed]
  (run rules [edb] query-pred seed))

(defn eval-incremental
  "The fixpoint after adding `new-edb` base facts to `edb-before`."
  [rules _idb edb-before new-edb query-pred]
  (run rules [edb-before new-edb] query-pred nil))

(defn tuples
  "Decode an `[arity flat]` result into a vector of int tuples."
  [result]
  (let [arity (get result 0)
        flat (into [] (get result 1))
        n (if (= arity 0) 0 (quot (count flat) arity))]
    (mapv (fn [i]
            (mapv (fn [j] (get flat (+ (* i arity) j))) (range arity)))
          (range n))))
