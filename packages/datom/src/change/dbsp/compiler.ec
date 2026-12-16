(ns datom.change.dbsp.compiler
  "General Datalog → DBSP incremental Z-set compiler with universal causal
   provenance, time-driven `:db/expires-at` retractions, and adaptive
   incremental-vs-rebuild selection.

   Supported Datalog grammar:
     - Arbitrary k-way positive triple joins (`[?e :attr ?v]`, constants, `_`)
       maintained via the exact telescoping bilinear expansion:
         Δ(R_0 ⋈ ... ⋈ R_{k-1}) = Σ_i (R'_0 ⋈ ... ⋈ R'_{i-1} ⋈ ΔR_i ⋈ R_{i+1} ⋈ ... ⋈ R_{k-1})
     - Predicate filters `[(op x y)]` (`=`, `not=`, `<`, `<=`, `>`, `>=`)
     - Single-clause negation `(not [?e :attr ?v])` / `[:not [?e :attr ?v]]` AND
       multi-clause existential anti-joins `(not-join [?v ...] c1 c2 ...)`
     - Disjunctive unions `(or ...)` and `(or-join [?v ...] ...)` with `(and ...)`
       branches, branch-local hygiene, aggregates, and per-branch provenance
     - Stratified recursive rules (`%` via `:rules` option) maintained via
       semi-naive insertion + DRed (Delete & Rederive) incremental retraction
       with full recursive derivation provenance
     - Incremental hybrid search clauses:
         `[(text-match :attr \"query\" [min-score]) [?e ?score]]`
         `[(similar-to :attr [v1 ...] k [min-score]) [?e ?score]]`
     - Grouping & aggregates (`count`, `sum`, `min`, `max`, `count-distinct`)
       with `:with` support and multiset retention so retractions of the
       current minimum/maximum promote the next candidate in O(log G)
     - Time-driven `:db/expires-at` retractions (`advance-time`) with zero
       required Datom writes
     - Universal provenance: `(explain view row)` returns every supporting
       binding, base datom `[e a v]`, branch ID, and recursive derivation chain
     - Serializable `checkpoint` / `restore` & SHA-256 WAL-tail disk checkpoints
     - Adaptive Enzyme-style cost selector (`:incremental` vs `:rebuild`)
       verified differentially against full `datom/q`."
  (:require [compiler.datalog.agg :as agg]
            [compiler.datalog.parse :as parse]
            [datom :as d]
            [datom.change.dbsp.extended :as ext]
            [datom.codec.safe-edn :as safe-edn]
            [datom.index :as idx]))

(def ^:private pred-ops
  {'= = 'not= not= '< < '<= <= '> > '>= >=})

;; ── Clause classification & normalization ───────────────────────────────────

(defn- pattern-vars [pat]
  (vec (distinct (filter parse/variable? pat))))

(defn- seq-head [c]
  (when (and (or (list? c) (vector? c)) (seq c))
    (first c)))

(defn- triple-pattern? [c]
  (and (vector? c) (= 3 (count c)) (keyword? (second c))))

(defn- normalize-single-negation [clause]
  (let [h (seq-head clause)]
    (when (and (or (= h :not) (= h 'not))
               (= 2 (count clause))
               (triple-pattern? (second clause)))
      (second clause))))

(defn- parse-not-join [clause]
  (let [h (seq-head clause)]
    (cond
      (and (or (= h :not-join) (= h 'not-join))
           (>= (count clause) 3)
           (vector? (second clause)))
      {:kind :not-join
       :vars (vec (second clause))
       :clauses (vec (drop 2 clause))}

      (and (or (= h :not) (= h 'not))
           (>= (count clause) 2)
           (not (and (= 2 (count clause)) (triple-pattern? (second clause)))))
      {:kind :not-multi
       :vars nil
       :clauses (vec (rest clause))}

      :else nil)))

(defn- parse-or-clause [clause]
  (let [h (seq-head clause)]
    (cond
      (and (or (= h :or) (= h 'or)) (>= (count clause) 2))
      {:kind :or :join-vars nil :branches (vec (rest clause))}

      (and (or (= h :or-join) (= h 'or-join))
           (>= (count clause) 3)
           (vector? (second clause)))
      {:kind :or-join :join-vars (vec (second clause)) :branches (vec (drop 2 clause))}

      :else nil)))

(defn- unwrap-and-branch [branch]
  (let [h (seq-head branch)]
    (if (or (= h :and) (= h 'and))
      (vec (rest branch))
      [branch])))

(defn- parse-search-clause [clause]
  (when (and (vector? clause) (= 2 (count clause))
             (or (list? (first clause)) (seq? (first clause)))
             (vector? (second clause)))
    (let [call (vec (first clause))
          op (first call)
          out-vars (vec (second clause))]
      (cond
        (and (= op 'text-match) (>= (count call) 3) (keyword? (nth call 1)) (string? (nth call 2)))
        {:kind :text-match
         :attr (nth call 1)
         :query (nth call 2)
         :min-score (if (> (count call) 3) (double (nth call 3)) 0.15)
         :out-vars out-vars
         :vars (vec (distinct (filter parse/variable? out-vars)))}

        (and (= op 'similar-to) (>= (count call) 4) (keyword? (nth call 1)))
        {:kind :similar-to
         :attr (nth call 1)
         :query-vec (vec (nth call 2))
         :k (int (nth call 3))
         :min-score (if (> (count call) 4) (double (nth call 4)) -1.0)
         :out-vars out-vars
         :vars (vec (distinct (filter parse/variable? out-vars)))}

        :else nil))))

(defn- parse-rule-call [clause rule-names]
  (when (seq rule-names)
    (let [call (cond
                 (and (list? clause) (contains? rule-names (first clause))) clause
                 (and (vector? clause) (= 1 (count clause)) (list? (first clause))
                      (contains? rule-names (first (first clause)))) (first clause)
                 :else nil)]
      (when call
        (let [args (vec (rest call))]
          {:kind :rule-call
           :pred (first call)
           :args args
           :vars (vec (distinct (filter parse/variable? args)))})))))

(defn- alpha-rename-form [form keep-set suffix]
  (cond
    (parse/variable? form)
    (if (contains? keep-set form)
      form
      (symbol (str (name form) suffix)))
    (vector? form) (mapv #(alpha-rename-form % keep-set suffix) form)
    (list? form) (apply list (map #(alpha-rename-form % keep-set suffix) form))
    :else form))

(defn- expand-or-where
  "Expand top-level `(or ...)` / `(or-join [?v ...] ...)` clauses in `where`
   into DNF branch clause vectors, alpha-renaming branch-local `or-join` vars."
  [where]
  (reduce
    (fn [acc-branches clause]
      (if-let [orc (parse-or-clause clause)]
        (let [keep-set (when (= :or-join (:kind orc)) (set (:join-vars orc)))]
          (vec
            (mapcat
              (fn [prefix]
                (map-indexed
                  (fn [bi raw-branch]
                    (let [bclauses (unwrap-and-branch raw-branch)
                          renamed (if keep-set
                                    (mapv #(alpha-rename-form % keep-set (str "__oj" bi)) bclauses)
                                    bclauses)]
                      (into prefix renamed)))
                  (:branches orc)))
              acc-branches)))
        (mapv #(conj % clause) acc-branches)))
    [[]]
    where))

;; ── Query compilation ───────────────────────────────────────────────────────

(declare compile-query)

(defn- compile-single-plan
  "Compile a conjunction (no top-level `or`/`or-join`) into a DBSP operator plan."
  [query parsed opts]
  (let [{:keys [where find with in]} parsed
        rules-vec (:rules opts)
        compiled-rules (when (seq rules-vec) (ext/compile-rules rules-vec))
        rule-names (or (:rule-names compiled-rules) #{})
        classified
        (reduce
          (fn [acc clause]
            (cond
              (some? (normalize-single-negation clause))
              (update acc :neg conj (normalize-single-negation clause))

              (some? (parse-not-join clause))
              (update acc :not-joins conj (parse-not-join clause))

              (some? (parse-search-clause clause))
              (update acc :pos conj (parse-search-clause clause))

              (some? (parse-rule-call clause rule-names))
              (update acc :pos conj (parse-rule-call clause rule-names))

              (parse/predicate-clause? clause)
              (update acc :filters conj clause)

              (triple-pattern? clause)
              (update acc :pos conj {:kind :pattern
                                     :pattern clause
                                     :attr (second clause)
                                     :vars (pattern-vars clause)
                                     :e-term (nth clause 0)
                                     :v-term (nth clause 2)})

              :else
              (throw (ex-info "Query clause outside supported DBSP fragment"
                              {:kind :unsupported-query :query query :clause clause}))))
          {:pos [] :neg [] :not-joins [] :filters []}
          where)
        pos-specs (vec (map-indexed (fn [i sp] (assoc sp :idx i)) (:pos classified)))
        neg-specs (vec (map-indexed (fn [i pat]
                                      {:idx i :pattern pat :attr (second pat)
                                       :vars (pattern-vars pat)
                                       :e-term (nth pat 0) :v-term (nth pat 2)})
                                    (:neg classified)))
        pos-vars (set (mapcat :vars pos-specs))
        not-join-specs
        (vec
          (map-indexed
            (fn [j nj]
              (let [jvars (if (seq (:vars nj))
                            (:vars nj)
                            (vec (distinct (filter pos-vars (mapcat parse/all-variables (:clauses nj))))))
                    _ (when-not (and (seq jvars) (every? pos-vars jvars))
                        (throw (ex-info "not-join variables must be bound by outer positive clauses"
                                        {:kind :unsupported-query :query query :not-join nj})))
                    sub-q (into (into [:find] jvars)
                                (into (if (seq rules-vec) [:in '$ '% :where] [:where])
                                      (:clauses nj)))
                    sub-plan (compile-query sub-q opts)]
                {:idx j :vars jvars :sub-query sub-q :sub-plan sub-plan}))
            (:not-joins classified)))
        filters (:filters classified)]
    (when-not (and (seq pos-specs)
                   (every? (fn [sp] (every? pos-vars (:vars sp))) neg-specs)
                   (every? (fn [f]
                             (and (= 1 (count f))
                                  (let [expr (first f)]
                                    (and (or (list? expr) (seq? expr))
                                         (= 3 (count expr))
                                         (contains? pred-ops (first expr))
                                         (every? pos-vars (parse/all-variables f))))))
                           filters))
      (throw (ex-info "Query clause outside supported DBSP fragment"
                      {:kind :unsupported-query :query query})))
    (let [filter-specs (mapv (fn [f]
                               (let [[op a b] (first f)]
                                 {:op op :lhs a :rhs b}))
                             filters)
          group-vars (vec (agg/grouping-variables find))
          agg? (agg/has-aggregates? find)
          find-specs (mapv (fn [item]
                             (if (agg/aggregate-form? item)
                               {:kind :agg :op (first item) :var (second item)}
                               {:kind :var :var item}))
                           find)
          pos-pat-attrs (set (keep #(when (= :pattern (:kind %)) (:attr %)) pos-specs))
          search-attrs (set (keep #(when (or (= :text-match (:kind %)) (= :similar-to (:kind %))) (:attr %)) pos-specs))
          rule-pos-attrs (or (:pos-attrs compiled-rules) #{})
          rule-neg-attrs (or (:neg-attrs compiled-rules) #{})
          neg-pat-attrs (set (map :attr neg-specs))
          nj-attrs (reduce (fn [s nj] (into s (disj (:attrs (:sub-plan nj)) :db/expires-at))) #{} not-join-specs)
          pos-attrs (into pos-pat-attrs (concat search-attrs rule-pos-attrs))
          neg-attrs (into neg-pat-attrs (concat rule-neg-attrs nj-attrs))
          attrs (into #{:db/expires-at} (concat pos-attrs neg-attrs))]
      {:kind :conjunction
       :query query
       :rules rules-vec
       :compiled-rules compiled-rules
       :pos pos-specs
       :neg neg-specs
       :not-joins not-join-specs
       :filters filter-specs
       :find find
       :find-specs find-specs
       :with (vec (or with []))
       :group-vars group-vars
       :aggregate? agg?
       :pos-attrs pos-attrs
       :neg-attrs neg-attrs
       :attrs attrs
       :by-attr-pos (reduce (fn [m sp]
                              (if (= :pattern (:kind sp))
                                (update m (:attr sp) (fnil conj []) (:idx sp))
                                m))
                            {} pos-specs)
       :by-attr-neg (reduce (fn [m sp] (update m (:attr sp) (fnil conj []) (:idx sp))) {} neg-specs)
       :by-pred-pos (reduce (fn [m sp]
                              (if (= :rule-call (:kind sp))
                                (update m (:pred sp) (fnil conj []) (:idx sp))
                                m))
                            {} pos-specs)
       :search-idxs (vec (keep #(when (or (= :text-match (:kind %)) (= :similar-to (:kind %))) (:idx %)) pos-specs))})))

(defn compile-query
  "Compile a Datalog query vector into a DBSP operator plan map.
   Optional `opts`: `{:rules rules-vec}` for stratified recursive rules (`%`)."
  ([query] (compile-query query {}))
  ([query opts]
   (let [{:keys [where find with in] :as parsed} (parse/parse query)
         rules-vec (:rules opts)
         valid-in? (or (= in '[$]) (and (= in '[$ %]) (seq rules-vec)))
         _ (when-not (and valid-in? (seq where) (seq find) (empty? (parse/validate parsed)))
             (throw (ex-info "Unsupported Datalog query for DBSP compiler"
                             {:kind :unsupported-query :query query})))
         has-or? (boolean (some parse-or-clause where))]
     (if-not has-or?
       (compile-single-plan query parsed opts)
       (let [group-vars (vec (agg/grouping-variables find))
             agg? (agg/has-aggregates? find)
             find-specs (mapv (fn [item]
                                (if (agg/aggregate-form? item)
                                  {:kind :agg :op (first item) :var (second item)}
                                  {:kind :var :var item}))
                              find)
             branch-wheres (expand-or-where where)
             ;; For aggregate queries over `or`, each branch emits deduplicated tuples
             ;; over `group-vars ++ agg-vars ++ with-vars` so union deduplicates BEFORE aggregating!
             proj-vars (when agg?
                         (vec (distinct (concat group-vars
                                                (keep #(when (= :agg (:kind %)) (:var %)) find-specs)
                                                (or with [])))))
             branch-queries (mapv (fn [bw]
                                    (let [f-part (if agg? (into [:find] proj-vars) (into [:find] find))
                                          i-part (if (seq rules-vec) [:in '$ '%] [])
                                          w-part (if (and (not agg?) (seq with)) (into [:with] with) [])]
                                      (-> f-part (into i-part) (into w-part) (conj :where) (into bw))))
                                  branch-wheres)
             branch-plans (mapv #(compile-query % opts) branch-queries)
             pos-attrs (reduce (fn [s bp] (into s (:pos-attrs bp))) #{} branch-plans)
             neg-attrs (reduce (fn [s bp] (into s (:neg-attrs bp))) #{} branch-plans)
             attrs (into #{:db/expires-at} (concat pos-attrs neg-attrs))]
         {:kind :union
          :query query
          :rules rules-vec
          :find find
          :find-specs find-specs
          :with (vec (or with []))
          :group-vars group-vars
          :aggregate? agg?
          :proj-vars proj-vars
          :branch-queries branch-queries
          :branch-plans branch-plans
          :pos-attrs pos-attrs
          :neg-attrs neg-attrs
          :attrs attrs})))))

;; ── Indexed relation helpers (triple + generalized n-ary virtual relations) ─

(defn- empty-rel
  ([] {:kind :pattern :tuples #{} :by-e {} :by-v {}})
  ([kind]
   (if (= kind :pattern)
     {:kind :pattern :tuples #{} :by-e {} :by-v {}}
     {:kind kind :tuples #{} :by-arg {} :prov-datoms {}})))

(defn- match-pattern? [spec [e a v]]
  (let [et (:e-term spec)
        vt (:v-term spec)]
    (and (= a (:attr spec))
         (or (parse/variable? et) (parse/blank? et) (= et e))
         (or (parse/variable? vt) (parse/blank? vt) (= vt v))
         (if (and (parse/variable? et) (= et vt)) (= e v) true))))

(defn- rel-add
  ([rel tuple] (rel-add rel tuple nil))
  ([rel tuple base-datom]
   (if (= :pattern (:kind rel))
     (if (contains? (:tuples rel) tuple)
       rel
       (let [[e _ v] tuple]
         {:kind :pattern
          :tuples (conj (:tuples rel) tuple)
          :by-e (update (:by-e rel) e (fnil conj #{}) tuple)
          :by-v (update (:by-v rel) v (fnil conj #{}) tuple)}))
     (let [r1 (if base-datom
                (update-in rel [:prov-datoms tuple] (fnil conj #{}) base-datom)
                rel)]
       (if (contains? (:tuples r1) tuple)
         r1
         (let [r2 (update r1 :tuples conj tuple)]
           (loop [i 0 acc r2]
             (if (< i (count tuple))
               (recur (inc i) (update-in acc [:by-arg i (nth tuple i)] (fnil conj #{}) tuple))
               acc))))))))

(defn- rel-remove
  ([rel tuple] (rel-remove rel tuple nil))
  ([rel tuple base-datom]
   (if (= :pattern (:kind rel))
     (if-not (contains? (:tuples rel) tuple)
       rel
       (let [[e _ v] tuple
             es (disj (get (:by-e rel) e #{}) tuple)
             vs (disj (get (:by-v rel) v #{}) tuple)]
         {:kind :pattern
          :tuples (disj (:tuples rel) tuple)
          :by-e (if (seq es) (assoc (:by-e rel) e es) (dissoc (:by-e rel) e))
          :by-v (if (seq vs) (assoc (:by-v rel) v vs) (dissoc (:by-v rel) v))}))
     (let [r1 (if base-datom
                (let [s2 (disj (get-in rel [:prov-datoms tuple] #{}) base-datom)]
                  (if (seq s2)
                    (assoc-in rel [:prov-datoms tuple] s2)
                    (update rel :prov-datoms dissoc tuple)))
                rel)]
       (if (or (not (contains? (:tuples r1) tuple))
               (and base-datom (seq (get-in r1 [:prov-datoms tuple]))))
         r1
         (let [r2 (update r1 :tuples disj tuple)]
           (loop [i 0 acc r2]
             (if (< i (count tuple))
               (let [v (nth tuple i)
                     s2 (disj (get-in acc [:by-arg i v] #{}) tuple)]
                 (recur (inc i)
                        (if (seq s2)
                          (assoc-in acc [:by-arg i v] s2)
                          (update-in acc [:by-arg i] dissoc v))))
               acc))))))))

(defn- unify-term [binding term val]
  (cond
    (parse/variable? term)
    (if (contains? binding term)
      (when (= (get binding term) val) binding)
      (assoc binding term val))
    (parse/blank? term) binding
    (= term val) binding
    :else nil))

(defn- unify-tuple [binding spec tuple]
  (case (:kind spec)
    :pattern
    (let [[e _ v] tuple]
      (when-let [b1 (unify-term binding (:e-term spec) e)]
        (unify-term b1 (:v-term spec) v)))

    :rule-call
    (let [args (:args spec)]
      (when (= (count args) (count tuple))
        (loop [i 0 b binding]
          (if (< i (count args))
            (if-let [b2 (unify-term b (nth args i) (nth tuple i))]
              (recur (inc i) b2)
              nil)
            b))))

    (:text-match :similar-to)
    (let [ov (:out-vars spec)]
      (loop [i 0 b binding]
        (if (and (< i (count ov)) (< i (count tuple)))
          (if-let [b2 (unify-term b (nth ov i) (nth tuple i))]
            (recur (inc i) b2)
            nil)
          b)))

    ;; Negation specs (legacy map without :kind)
    (let [[e _ v] tuple]
      (when-let [b1 (unify-term binding (:e-term spec) e)]
        (unify-term b1 (:v-term spec) v)))))

(defn- probe-rel [rel spec binding]
  (case (:kind spec)
    :pattern
    (let [et (:e-term spec)
          vt (:v-term spec)
          e-bound (cond
                    (parse/variable? et) (get binding et ::unbound)
                    (parse/blank? et) ::unbound
                    :else et)
          v-bound (cond
                    (parse/variable? vt) (get binding vt ::unbound)
                    (parse/blank? vt) ::unbound
                    :else vt)]
      (cond
        (not= e-bound ::unbound) (get (:by-e rel) e-bound #{})
        (not= v-bound ::unbound) (get (:by-v rel) v-bound #{})
        :else (:tuples rel)))

    :rule-call
    (let [args (:args spec)
          hit (first (keep-indexed
                       (fn [i a]
                         (let [v (cond
                                   (parse/variable? a) (get binding a ::unbound)
                                   (parse/blank? a) ::unbound
                                   :else a)]
                           (when (not= v ::unbound) [i v])))
                       args))]
      (if hit
        (get-in rel [:by-arg (first hit) (second hit)] #{})
        (:tuples rel)))

    (:text-match :similar-to)
    (let [ov (:out-vars spec)
          e-term (first ov)
          eb (if (parse/variable? e-term) (get binding e-term ::unbound)
                 (if (parse/blank? e-term) ::unbound e-term))]
      (if (not= eb ::unbound)
        (get-in rel [:by-arg 0 eb] #{})
        (:tuples rel)))

    ;; Negation specs (legacy map without :kind)
    (let [et (:e-term spec)
          vt (:v-term spec)
          e-bound (cond
                    (parse/variable? et) (get binding et ::unbound)
                    (parse/blank? et) ::unbound
                    :else et)
          v-bound (cond
                    (parse/variable? vt) (get binding vt ::unbound)
                    (parse/blank? vt) ::unbound
                    :else vt)]
      (cond
        (not= e-bound ::unbound) (get (:by-e rel) e-bound #{})
        (not= v-bound ::unbound) (get (:by-v rel) v-bound #{})
        :else (:tuples rel)))))

(defn- prov-tag [spec rel tup]
  (case (:kind spec)
    :pattern tup
    :rule-call [::rule (:pred spec) tup]
    (:text-match :similar-to)
    (or (first (get-in rel [:prov-datoms tup])) [::search (:kind spec) (:attr spec) tup])
    tup))

(defn- eval-filters? [filters binding]
  (every? (fn [{:keys [op lhs rhs]}]
            (let [lv (if (parse/variable? lhs) (get binding lhs) lhs)
                  rv (if (parse/variable? rhs) (get binding rhs) rhs)
                  f (get pred-ops op)]
              (boolean (f lv rv))))
          filters))

;; ── Exact k-way telescoping join delta ──────────────────────────────────────

(defn- extend-join [seed-rows specs rels idx-order]
  (reduce
    (fn [rows rel-idx]
      (let [sp (nth specs rel-idx)
            rel (nth rels rel-idx)]
        (reduce
          (fn [acc {:keys [binding datoms]}]
            (let [cands (probe-rel rel sp binding)]
              (reduce
                (fn [acc2 tup]
                  (if-let [b2 (unify-tuple binding sp tup)]
                    (conj acc2 {:binding b2 :datoms (conj datoms (prov-tag sp rel tup))})
                    acc2))
                acc
                cands)))
          []
          rows)))
    seed-rows
    idx-order))

(defn- join-delta-term
  "Compute R'_0 ⋈ ... ⋈ R'_{i-1} ⋈ ΔR_i ⋈ R_{i+1} ⋈ ... ⋈ R_{k-1}
   yielding signed weighted binding rows `[{:binding b :datoms [...] :w +1|-1}]`."
  [plan rels-before rels-after i delta-tuples]
  (if (empty? delta-tuples)
    []
    (let [pos-specs (:pos plan)
          k (count pos-specs)
          sp-i (nth pos-specs i)
          rel-i-before (nth rels-before i)
          rel-i-after (nth rels-after i)
          mixed-rels (vec (map-indexed (fn [j _] (if (< j i) (nth rels-after j) (nth rels-before j)))
                                       pos-specs))
          other-idxs (filterv #(not= % i) (range k))
          seeds (reduce
                  (fn [acc entry]
                    (let [tup (first entry)
                          w (second entry)
                          bd (when (> (count entry) 2) (nth entry 2))
                          pt (or bd (prov-tag sp-i (if (> w 0) rel-i-after rel-i-before) tup))]
                      (if-let [b (unify-tuple {} sp-i tup)]
                        (conj acc {:binding b :datoms [pt] :w w})
                        acc)))
                  []
                  delta-tuples)]
      (if (empty? seeds)
        []
        (reduce
          (fn [rows rel-idx]
            (let [sp (nth pos-specs rel-idx)
                  rel (nth mixed-rels rel-idx)]
              (reduce
                (fn [acc {:keys [binding datoms w]}]
                  (let [cands (probe-rel rel sp binding)]
                    (reduce
                      (fn [acc2 tup]
                        (if-let [b2 (unify-tuple binding sp tup)]
                          (conj acc2 {:binding b2 :datoms (conj datoms (prov-tag sp rel tup)) :w w})
                          acc2))
                      acc
                      cands)))
                []
                rows)))
          seeds
          other-idxs)))))

;; ── Negation (triple + multi-clause not-join), aggregation & provenance ─────

(defn- count-neg-hits [neg-specs neg-rels binding]
  (reduce-kv
    (fn [acc i sp]
      (let [rel (nth neg-rels i)
            cands (probe-rel rel sp binding)
            hits (count (filter #(some? (unify-tuple binding sp %)) cands))]
        (+ acc hits)))
    0
    neg-specs))

(defn- count-not-join-hits [not-joins binding]
  (reduce (fn [acc nj]
            (let [jk (mapv #(get binding %) (:vars nj))]
              (if (contains? (:rows (:sub-view nj)) jk) (inc acc) acc)))
          0
          not-joins))

(defn- agg-entry-add [entry plan binding]
  (reduce
    (fn [e sp]
      (if (= :agg (:kind sp))
        (let [op (:op sp)
              v (get binding (:var sp))]
          (case op
            count (update e :count (fnil inc 0))
            sum   (update e :sum (fnil + 0) v)
            min   (update-in e [:vals (:var sp) v] (fnil inc 0))
            max   (update-in e [:vals (:var sp) v] (fnil inc 0))
            count-distinct (update-in e [:vals (:var sp) v] (fnil inc 0))
            e))
        e))
    (update entry :support (fnil inc 0))
    (:find-specs plan)))

(defn- agg-entry-remove [entry plan binding]
  (let [next-sup (dec (or (:support entry) 0))]
    (if (<= next-sup 0)
      nil
      (reduce
        (fn [e sp]
          (if (= :agg (:kind sp))
            (let [op (:op sp)
                  v (get binding (:var sp))]
              (case op
                count (update e :count dec)
                sum   (update e :sum - v)
                (min max count-distinct)
                (let [cur (get-in e [:vals (:var sp) v] 0)]
                  (if (<= cur 1)
                    (update-in e [:vals (:var sp)] dissoc v)
                    (assoc-in e [:vals (:var sp) v] (dec cur))))
                e))
            e))
        (assoc entry :support next-sup)
        (:find-specs plan)))))

(defn- agg-entry->row [plan gk entry]
  (when (and entry (pos? (or (:support entry) 0)))
    (let [gmap (zipmap (:group-vars plan) gk)]
      (mapv (fn [sp]
              (if (= :var (:kind sp))
                (get gmap (:var sp))
                (case (:op sp)
                  count (:count entry)
                  sum   (:sum entry)
                  min   (apply min (keys (get-in entry [:vals (:var sp)])))
                  max   (apply max (keys (get-in entry [:vals (:var sp)])))
                  count-distinct (count (get-in entry [:vals (:var sp)])))))
            (:find-specs plan)))))

(defn- binding->group-key [plan binding]
  (mapv #(get binding %) (:group-vars plan)))

(defn- binding->dedup-key [plan binding]
  (let [vars (into (vec (distinct (concat (:group-vars plan)
                                          (keep #(when (= :agg (:kind %)) (:var %)) (:find-specs plan))
                                          (:with plan)))))]
    (mapv #(get binding %) vars)))

(defn- apply-visible-delta
  "Apply signed visible binding changes `[{:binding b :datoms [...] :w +1|-1}]`
   to the output rows, aggregate groups, and universal provenance map."
  [state binding-deltas cause]
  (let [plan (:plan state)]
    (if (:aggregate? plan)
      (let [res (reduce
                  (fn [st {:keys [binding datoms w]}]
                    (let [gk (binding->group-key plan binding)
                          dk (binding->dedup-key plan binding)
                          ds (set datoms)
                          old-cnt (get-in st [:dedup-counts dk] 0)
                          new-cnt (+ old-cnt w)
                          st1 (cond-> st
                                (> w 0) (update-in [:binding-prov dk] (fnil conj #{}) ds)
                                (< w 0) (update-in [:binding-prov dk] (fn [s] (let [s2 (disj (or s #{}) ds)] (if (seq s2) s2 nil))))
                                (> new-cnt 0) (assoc-in [:dedup-counts dk] new-cnt)
                                (<= new-cnt 0) (update :dedup-counts dissoc dk))
                          crossed-in? (and (= old-cnt 0) (> new-cnt 0))
                          crossed-out? (and (> old-cnt 0) (<= new-cnt 0))]
                      (cond
                        crossed-in?
                        (let [old-e (get-in st1 [:groups gk])
                              old-row (agg-entry->row plan gk old-e)
                              new-e (agg-entry-add (or old-e {}) plan binding)
                              new-row (agg-entry->row plan gk new-e)]
                          (-> st1
                              (assoc-in [:groups gk] new-e)
                              (update-in [:group-dks gk] (fnil conj #{}) dk)
                              (cond->
                                (and old-row (not= old-row new-row))
                                (-> (update :rows disj old-row)
                                    (update :removed conj old-row)
                                    (assoc-in [:last-retracted old-row] cause))
                                (and new-row (not= old-row new-row))
                                (-> (update :rows conj new-row)
                                    (update :added conj new-row)
                                    (update :last-retracted dissoc new-row)))))
                        crossed-out?
                        (let [old-e (get-in st1 [:groups gk])
                              old-row (agg-entry->row plan gk old-e)
                              new-e (agg-entry-remove old-e plan binding)
                              new-row (agg-entry->row plan gk new-e)]
                          (-> st1
                              (cond->
                                new-e (assoc-in [:groups gk] new-e)
                                (nil? new-e) (update :groups dissoc gk))
                              (update-in [:group-dks gk] (fn [s] (disj (or s #{}) dk)))
                              (cond->
                                (and old-row (not= old-row new-row))
                                (-> (update :rows disj old-row)
                                    (update :removed conj old-row)
                                    (assoc-in [:last-retracted old-row] cause))
                                (and new-row (not= old-row new-row))
                                (-> (update :rows conj new-row)
                                    (update :added conj new-row)
                                    (update :last-retracted dissoc new-row)))))
                        :else st1)))
                  (assoc state :added #{} :removed #{})
                  binding-deltas)]
        (let [both (filterv #(contains? (:added res) %) (:removed res))]
          (if (empty? both)
            res
            (-> res
                (update :added #(reduce disj % both))
                (update :removed #(reduce disj % both))))))
      (let [res (reduce
                  (fn [st {:keys [binding datoms w]}]
                    (let [row (mapv #(get binding (:var %)) (:find-specs plan))
                          ds (set datoms)
                          old-m (get-in st [:row-mult row] 0)
                          new-m (+ old-m w)
                          prov-entry {:binding binding :datoms ds}
                          st1 (if (> w 0)
                                (update-in st [:row-prov row] (fnil conj #{}) prov-entry)
                                (update-in st [:row-prov row] (fn [s] (let [s2 (disj (or s #{}) prov-entry)]
                                                                        (if (seq s2) s2 nil)))))]
                      (cond
                        (and (= old-m 0) (> new-m 0))
                        (-> st1
                            (assoc-in [:row-mult row] new-m)
                            (update :rows conj row)
                            (update :added conj row)
                            (update :last-retracted dissoc row))
                        (and (> old-m 0) (<= new-m 0))
                        (-> st1
                            (update :row-mult dissoc row)
                            (update :row-prov dissoc row)
                            (update :rows disj row)
                            (update :removed conj row)
                            (assoc-in [:last-retracted row] cause))
                        (> new-m 0)
                        (assoc-in st1 [:row-mult row] new-m)
                        :else st1)))
                  (assoc state :added #{} :removed #{})
                  binding-deltas)]
        (let [both (filterv #(contains? (:added res) %) (:removed res))]
          (if (empty? both)
            res
            (-> res
                (update :added #(reduce disj % both))
                (update :removed #(reduce disj % both)))))))))

;; ── Build & incremental step ────────────────────────────────────────────────

(defn- current-attr-tuples [db attr]
  (mapv (fn [dt] [(idx/-e dt) (idx/-a dt) (idx/-v dt)])
        (d/datoms db :aevt attr)))

(defn- read-expiries [db]
  (reduce (fn [m dt]
            (let [e (idx/-e dt) v (idx/-v dt)]
              (if (int? v) (assoc m e v) m)))
          {}
          (d/datoms db :aevt :db/expires-at)))

(declare materialize advance advance-time explain)

(defn- union-apply-branch-deltas
  "Merge branch row additions/removals into a `:union` view (both plain & aggregate)."
  [uview branch-deltas cause]
  (let [plan (:plan uview)]
    (if (:aggregate? plan)
      ;; Convert branch projected rows into binding maps and feed `apply-visible-delta`
      (let [pvars (:proj-vars plan)
            bds (mapv (fn [{:keys [branch row w]}]
                        {:binding (zipmap pvars row)
                         :datoms [[::branch branch row]]
                         :w w})
                      branch-deltas)]
        (apply-visible-delta uview bds cause))
      (let [res (reduce
                  (fn [st {:keys [branch row w]}]
                    (let [old-bs (get-in st [:row-branches row] #{})
                          new-bs (if (> w 0) (conj old-bs branch) (disj old-bs branch))]
                      (cond
                        (and (empty? old-bs) (seq new-bs))
                        (-> st
                            (assoc-in [:row-branches row] new-bs)
                            (update :rows conj row)
                            (update :added conj row)
                            (update :last-retracted dissoc row))

                        (and (seq old-bs) (empty? new-bs))
                        (-> st
                            (update :row-branches dissoc row)
                            (update :rows disj row)
                            (update :removed conj row)
                            (assoc-in [:last-retracted row] cause))

                        :else
                        (assoc-in st [:row-branches row] new-bs))))
                  (assoc uview :added #{} :removed #{})
                  branch-deltas)]
        (let [both (filterv #(contains? (:added res) %) (:removed res))]
          (if (empty? both)
            res
            (-> res
                (update :added #(reduce disj % both))
                (update :removed #(reduce disj % both)))))))))

(defn- materialize-conjunction [db query plan opts]
  (let [now (:now opts)
        expiries (read-expiries db)
        expired-eids (if (int? now)
                       (set (keep (fn [[e exp]] (when (<= exp now) e)) expiries))
                       #{})
        ;; Initialize recursive rules if present
        rule-state (when-let [cr (:compiled-rules plan)]
                     (let [init-tups (vec (mapcat (fn [a]
                                                    (filter #(not (contains? expired-eids (first %)))
                                                            (current-attr-tuples db a)))
                                                  (:attrs cr)))]
                       (ext/init-rules cr init-tups)))
        ;; Initialize search operators & positive relations
        [pos-rels search-states]
        (reduce
          (fn [[rels sstates] sp]
            (case (:kind sp)
              :pattern
              (let [rel (reduce (fn [r tup]
                                  (if (and (match-pattern? sp tup)
                                           (not (contains? expired-eids (first tup))))
                                    (rel-add r tup)
                                    r))
                                (empty-rel :pattern)
                                (current-attr-tuples db (:attr sp)))]
                [(conj rels rel) sstates])

              :rule-call
              (let [tups (get-in rule-state [:derived (:pred sp) :tuples] #{})
                    rel (reduce rel-add (empty-rel :rule-call) tups)]
                [(conj rels rel) sstates])

              :text-match
              (let [idx0 (ext/make-text-index (:attr sp) (:query sp) (:min-score sp))
                    tups (keep (fn [t] (when-not (contains? expired-eids (first t)) [t 1]))
                               (current-attr-tuples db (:attr sp)))
                    [idx1 ds] (ext/text-index-apply idx0 tups)
                    rel (reduce (fn [r {:keys [tuple base-datom]}] (rel-add r tuple base-datom))
                                (empty-rel :text-match) ds)]
                [(conj rels rel) (assoc sstates (:idx sp) idx1)])

              :similar-to
              (let [idx0 (ext/make-vec-index (:attr sp) (:query-vec sp) (:k sp) (:min-score sp))
                    tups (keep (fn [t] (when-not (contains? expired-eids (first t)) [t 1]))
                               (current-attr-tuples db (:attr sp)))
                    [idx1 ds] (ext/vec-index-apply idx0 tups)
                    rel (reduce (fn [r {:keys [tuple base-datom]}] (rel-add r tuple base-datom))
                                (empty-rel :similar-to) ds)]
                [(conj rels rel) (assoc sstates (:idx sp) idx1)])))
          [[] {}]
          (:pos plan))
        neg-rels (mapv (fn [sp]
                         (reduce (fn [r tup]
                                   (if (and (match-pattern? sp tup)
                                            (not (contains? expired-eids (first tup))))
                                     (rel-add r tup)
                                     r))
                                 (empty-rel :pattern)
                                 (current-attr-tuples db (:attr sp))))
                       (:neg plan))
        ;; Materialize multi-clause not-join sub-views
        not-joins (mapv (fn [nj]
                          (assoc nj :sub-view (materialize db (:sub-query nj) opts)))
                        (:not-joins plan))
        ;; Initial full join across positive relations
        init-joined (let [sp0 (nth (:pos plan) 0)
                          r0 (nth pos-rels 0)
                          seeds (keep (fn [tup]
                                        (when-let [b (unify-tuple {} sp0 tup)]
                                          {:binding b :datoms [(prov-tag sp0 r0 tup)]}))
                                      (:tuples r0))]
                      (extend-join (vec seeds) (:pos plan) pos-rels (vec (range 1 (count (:pos plan))))))
        filtered (filterv #(eval-filters? (:filters plan) (:binding %)) init-joined)
        ;; Track positive bindings, negation support counts & not-join indices
        [pos-store neg-idx nj-idx vis-deltas]
        (reduce
          (fn [[pstore nidx njx vds] {:keys [binding datoms]}]
            (let [bkey [binding (set datoms)]
                  blocked (+ (count-neg-hits (:neg plan) neg-rels binding)
                             (count-not-join-hits not-joins binding))
                  pstore2 (assoc pstore bkey {:binding binding :datoms (set datoms) :blocked blocked})
                  nidx2 (reduce (fn [ni sp]
                                  (reduce (fn [ni2 v]
                                            (update-in ni2 [(:idx sp) v (get binding v)] (fnil conj #{}) bkey))
                                          ni (:vars sp)))
                                nidx (:neg plan))
                  njx2 (reduce (fn [nx nj]
                                 (let [jk (mapv #(get binding %) (:vars nj))]
                                   (update-in nx [(:idx nj) jk] (fnil conj #{}) bkey)))
                               njx not-joins)]
              [pstore2 nidx2 njx2 (if (= 0 blocked)
                                    (conj vds {:binding binding :datoms datoms :w 1})
                                    vds)]))
          [{} {} {} []]
          filtered)
        base-state {:plan plan
                    :query query
                    :rules (:rules opts)
                    :basis (d/basis-t db)
                    :now now
                    :expiries expiries
                    :expired-eids expired-eids
                    :rule-state rule-state
                    :search-states search-states
                    :pos-rels pos-rels
                    :neg-rels neg-rels
                    :not-joins not-joins
                    :pos-store pos-store
                    :neg-idx neg-idx
                    :nj-idx nj-idx
                    :rows #{}
                    :added #{}
                    :removed #{}
                    :row-mult {}
                    :row-prov {}
                    :groups {}
                    :group-dks {}
                    :dedup-counts {}
                    :binding-prov {}
                    :last-retracted {}
                    :rebuild-threshold (or (:rebuild-threshold opts) 0.35)
                    :stats {:mode :materialize :delta-tuples 0 :join-work (count filtered)}}]
    (apply-visible-delta base-state vis-deltas {:kind :materialize})))

(defn materialize
  "Compile `query` and materialize its initial DBSP view over immutable `db`.
   Optional `opts`:
     :rules               vector of Datalog rules for `%` stratified recursion
     :now                 initial logical clock ms for `:db/expires-at` filtering
     :rebuild-threshold   delta/total ratio above which `advance` rebuilds (default 0.35)"
  ([db query] (materialize db query {}))
  ([db query opts]
   (let [plan (compile-query query opts)]
     (if (= :union (:kind plan))
       (let [branches (mapv #(materialize db % opts) (:branch-queries plan))
             init-deltas (vec (mapcat (fn [bi bv]
                                        (map (fn [r] {:branch bi :row r :w 1}) (:rows bv)))
                                      (range (count branches)) branches))
             u0 {:plan plan
                 :query query
                 :rules (:rules opts)
                 :basis (d/basis-t db)
                 :now (:now opts)
                 :branches branches
                 :row-branches {}
                 :rows #{}
                 :added #{}
                 :removed #{}
                 :groups {}
                 :group-dks {}
                 :dedup-counts {}
                 :binding-prov {}
                 :last-retracted {}
                 :rebuild-threshold (or (:rebuild-threshold opts) 0.35)
                 :stats {:mode :materialize :branches (count branches)}}]
         (union-apply-branch-deltas u0 init-deltas {:kind :materialize}))
       (materialize-conjunction db query plan opts)))))

(defn- apply-raw-deltas
  "Core pure DBSP step applying signed base tuple deltas `[[[e a v] +1|-1] ...]`
   and optional `not-join` signed join-key deltas, returning the next view state."
  ([view tuple-deltas cause] (apply-raw-deltas view tuple-deltas {} cause))
  ([view tuple-deltas nj-deltas cause]
   (let [plan (:plan view)
         pos-specs (:pos plan)
         neg-specs (:neg plan)
         pos-before (:pos-rels view)
         neg-before (:neg-rels view)
         ;; 0a. Advance recursive rules if present
         [rule-state2 rule-deltas]
         (if (:rule-state view)
           (ext/advance-rules (:rule-state view) tuple-deltas)
           [nil {}])
         ;; 0b. Advance hybrid search indices (`text-match` / `similar-to`) if present
         [search-states2 search-pos-d]
         (reduce
           (fn [[ssts pd] idx]
             (let [sp (nth pos-specs idx)
                   s0 (get ssts idx)
                   [s1 ds] (if (= :text-match (:kind sp))
                             (ext/text-index-apply s0 tuple-deltas)
                             (ext/vec-index-apply s0 tuple-deltas))
                   entries (mapv (fn [{:keys [tuple base-datom w]}] [tuple w base-datom]) ds)]
               [(assoc ssts idx s1)
                (if (seq entries) (assoc pd idx entries) pd)]))
           [(:search-states view) {}]
           (:search-idxs plan))
         ;; 0c. Partition base pattern deltas + rule deltas + search deltas
         [pos-d0 neg-d]
         (reduce
           (fn [[pd nd] [tup w]]
             (let [a (nth tup 1)
                   p-idxs (get (:by-attr-pos plan) a)
                   n-idxs (get (:by-attr-neg plan) a)
                   pd2 (reduce (fn [m i]
                                 (let [sp (nth pos-specs i)]
                                   (if (match-pattern? sp tup)
                                     (let [rel (nth pos-before i)
                                           exists? (contains? (:tuples rel) tup)]
                                       (if (or (and (> w 0) (not exists?))
                                               (and (< w 0) exists?))
                                         (update m i (fnil conj []) [tup w])
                                         m))
                                     m)))
                               pd p-idxs)
                   nd2 (reduce (fn [m i]
                                 (let [sp (nth neg-specs i)]
                                   (if (match-pattern? sp tup)
                                     (let [rel (nth neg-before i)
                                           exists? (contains? (:tuples rel) tup)]
                                       (if (or (and (> w 0) (not exists?))
                                               (and (< w 0) exists?))
                                         (update m i (fnil conj []) [tup w])
                                         m))
                                     m)))
                               nd n-idxs)]
               [pd2 nd2]))
           [search-pos-d {}]
           tuple-deltas)
         pos-d (reduce-kv
                 (fn [pd pred ds]
                   (reduce (fn [m i]
                             (update m i (fnil into []) ds))
                           pd (get-in plan [:by-pred-pos pred] [])))
                 pos-d0 rule-deltas)
         ;; Update indexed relations
         apply-rel (fn [rel ds]
                     (reduce (fn [r entry]
                               (let [tup (first entry)
                                     w (second entry)
                                     bd (when (> (count entry) 2) (nth entry 2))]
                                 (if (> w 0) (rel-add r tup bd) (rel-remove r tup bd))))
                             rel ds))
         pos-after (if (empty? pos-d)
                     pos-before
                     (vec (map-indexed (fn [i r]
                                         (if-let [ds (get pos-d i)]
                                           (apply-rel r ds)
                                           r))
                                       pos-before)))
         neg-after (if (empty? neg-d)
                     neg-before
                     (vec (map-indexed (fn [i r]
                                         (if-let [ds (get neg-d i)]
                                           (apply-rel r ds)
                                           r))
                                       neg-before)))
         ;; 1. Exact telescoping k-way positive join delta
         raw-join-deltas (if (empty? pos-d)
                           []
                           (vec (mapcat (fn [i]
                                          (join-delta-term plan pos-before pos-after i (get pos-d i [])))
                                        (range (count pos-specs)))))
         filt-deltas (filterv #(eval-filters? (:filters plan) (:binding %)) raw-join-deltas)
         ;; 2. Update pos-store, neg-idx, nj-idx from positive join deltas (against neg-before + old not-joins)
         old-njs (:old-not-joins view (:not-joins view))
         [pstore1 nidx1 njx1 vis1]
         (reduce
           (fn [[ps ni njx vds] {:keys [binding datoms w]}]
             (let [ds (set datoms)
                   bkey [binding ds]]
               (if (> w 0)
                 (if (contains? ps bkey)
                   [ps ni njx vds]
                   (let [blocked (+ (count-neg-hits neg-specs neg-before binding)
                                    (count-not-join-hits old-njs binding))
                         ps2 (assoc ps bkey {:binding binding :datoms ds :blocked blocked})
                         ni2 (reduce (fn [m sp]
                                       (reduce (fn [m2 v]
                                                 (update-in m2 [(:idx sp) v (get binding v)] (fnil conj #{}) bkey))
                                               m (:vars sp)))
                                     ni neg-specs)
                         njx2 (reduce (fn [m nj]
                                        (let [jk (mapv #(get binding %) (:vars nj))]
                                          (update-in m [(:idx nj) jk] (fnil conj #{}) bkey)))
                                      njx (:not-joins view))]
                     [ps2 ni2 njx2 (if (= 0 blocked)
                                     (conj vds {:binding binding :datoms datoms :w 1})
                                     vds)]))
                 (if-let [old (get ps bkey)]
                   (let [ps2 (dissoc ps bkey)
                         ni2 (reduce (fn [m sp]
                                       (reduce (fn [m2 v]
                                                 (let [k (get binding v)
                                                       s2 (disj (get-in m2 [(:idx sp) v k] #{}) bkey)]
                                                   (if (seq s2)
                                                     (assoc-in m2 [(:idx sp) v k] s2)
                                                     (update-in m2 [(:idx sp) v] dissoc k))))
                                               m (:vars sp)))
                                     ni neg-specs)
                         njx2 (reduce (fn [m nj]
                                        (let [jk (mapv #(get binding %) (:vars nj))
                                              s2 (disj (get-in m [(:idx nj) jk] #{}) bkey)]
                                          (if (seq s2)
                                            (assoc-in m [(:idx nj) jk] s2)
                                            (update-in m [(:idx nj)] dissoc jk))))
                                      njx (:not-joins view))]
                     [ps2 ni2 njx2 (if (= 0 (:blocked old))
                                     (conj vds {:binding binding :datoms datoms :w -1})
                                     vds)])
                   [ps ni njx vds]))))
           [(:pos-store view) (:neg-idx view) (:nj-idx view) []]
           filt-deltas)
         ;; 3a. Propagate single-clause negation deltas (zero-crossing!)
         [pstore2 vis2]
         (reduce
           (fn [[ps vds] [ni-idx ds]]
             (let [sp (nth neg-specs ni-idx)]
               (reduce
                 (fn [[ps-a vds-a] [tup w]]
                   (let [et (:e-term sp)
                         vt (:v-term sp)
                         cand-bkeys (cond
                                      (parse/variable? et) (get-in nidx1 [ni-idx et (nth tup 0)] #{})
                                      (parse/variable? vt) (get-in nidx1 [ni-idx vt (nth tup 2)] #{})
                                      :else (set (keys ps-a)))]
                     (reduce
                       (fn [[ps-b vds-b] bkey]
                         (if-let [entry (get ps-b bkey)]
                           (if (some? (unify-tuple (:binding entry) sp tup))
                             (let [old-blk (:blocked entry)
                                   new-blk (max 0 (+ old-blk w))
                                   ps-c (assoc-in ps-b [bkey :blocked] new-blk)
                                   vds-c (cond
                                           (and (= old-blk 0) (> new-blk 0))
                                           (conj vds-b {:binding (:binding entry) :datoms (vec (:datoms entry)) :w -1})
                                           (and (> old-blk 0) (= new-blk 0))
                                           (conj vds-b {:binding (:binding entry) :datoms (vec (:datoms entry)) :w 1})
                                           :else vds-b)]
                               [ps-c vds-c])
                             [ps-b vds-b])
                           [ps-b vds-b]))
                       [ps-a vds-a]
                       cand-bkeys)))
                 [ps vds]
                 ds)))
           [pstore1 vis1]
           neg-d)
         ;; 3b. Propagate multi-clause not-join deltas (zero-crossing!)
         [pstore3 vis3]
         (reduce
           (fn [[ps vds] [nj-idx ds]]
             (reduce
               (fn [[ps-a vds-a] [jk w]]
                 (let [cand-bkeys (get-in njx1 [nj-idx jk] #{})]
                   (reduce
                     (fn [[ps-b vds-b] bkey]
                       (if-let [entry (get ps-b bkey)]
                         (let [old-blk (:blocked entry)
                               new-blk (max 0 (+ old-blk w))
                               ps-c (assoc-in ps-b [bkey :blocked] new-blk)
                               vds-c (cond
                                       (and (= old-blk 0) (> new-blk 0))
                                       (conj vds-b {:binding (:binding entry) :datoms (vec (:datoms entry)) :w -1})
                                       (and (> old-blk 0) (= new-blk 0))
                                       (conj vds-b {:binding (:binding entry) :datoms (vec (:datoms entry)) :w 1})
                                       :else vds-b)]
                           [ps-c vds-c])
                         [ps-b vds-b]))
                     [ps-a vds-a]
                     cand-bkeys)))
               [ps vds]
               ds))
           [pstore2 vis2]
           nj-deltas)
         updated (-> view
                     (dissoc :old-not-joins)
                     (assoc :rule-state rule-state2
                            :search-states search-states2
                            :pos-rels pos-after
                            :neg-rels neg-after
                            :pos-store pstore3
                            :neg-idx nidx1
                            :nj-idx njx1
                            :stats {:mode :incremental
                                    :delta-tuples (count tuple-deltas)
                                    :join-work (count raw-join-deltas)}))]
     (apply-visible-delta updated vis3 cause))))

(defn advance
  "Advance compiled DBSP `view` by one Datom transaction `report`
   (`{:db-after :tx-datoms :tx}`). Automatically selects `:incremental` vs
   `:rebuild` using the adaptive Enzyme-style fanout threshold."
  ([view report] (advance view report {}))
  ([view report opts]
   (let [plan (:plan view)]
     (if (= :union (:kind plan))
       ;; Advance each union branch independently and merge net row deltas
       (let [tx (or (:tx report) (when (:db-after report) (d/basis-t (:db-after report))) (inc (:basis view)))
             now (if (contains? opts :now) (:now opts) (:now view))
             [branches2 bdeltas]
             (reduce
               (fn [[bs ds] bi]
                 (let [b0 (nth (:branches view) bi)
                       b1 (advance b0 report opts)
                       adds (map (fn [r] {:branch bi :row r :w 1}) (:added b1))
                       rems (map (fn [r] {:branch bi :row r :w -1}) (:removed b1))]
                   [(conj bs b1) (into (into ds rems) adds)]))
               [[] []]
               (range (count (:branches view))))
             u1 (assoc view :basis tx :now now :branches branches2
                       :stats {:mode (if (empty? bdeltas) :noop :incremental)
                               :branches (count branches2)
                               :branch-deltas (count bdeltas)})]
         (if (empty? bdeltas)
           (assoc u1 :added #{} :removed #{})
           (union-apply-branch-deltas u1 bdeltas {:kind :tx :tx tx})))
       ;; Conjunction plan
       (let [tx-datoms (:tx-datoms report)
             db-after (:db-after report)
             tx (or (:tx report) (when db-after (d/basis-t db-after)) (inc (:basis view)))
             attrs (:attrs plan)
             now (if (contains? opts :now) (:now opts) (:now view))
             [expiries2 expired2]
             (reduce
               (fn [[exps ex-set] dt]
                 (if (= :db/expires-at (idx/-a dt))
                   (let [e (idx/-e dt) v (idx/-v dt) added? (boolean (idx/-op dt))]
                     (if added?
                       [(assoc exps e v)
                        (if (and (int? now) (<= v now)) (conj ex-set e) (disj ex-set e))]
                       [(dissoc exps e) (disj ex-set e)]))
                   [exps ex-set]))
               [(:expiries view) (:expired-eids view)]
               tx-datoms)
             relevant (reduce (fn [acc dt]
                                (let [e (idx/-e dt) a (idx/-a dt) v (idx/-v dt) added? (boolean (idx/-op dt))]
                                  (if (and (contains? attrs a)
                                           (not= a :db/expires-at)
                                           (not (contains? expired2 e)))
                                    (conj acc [[e a v] (if added? 1 -1)])
                                    acc)))
                              []
                              tx-datoms)
             ;; Advance not-join sub-views
             old-njs (:not-joins view)
             [new-njs nj-deltas]
             (reduce
               (fn [[njs ndm] nj]
                 (let [sv1 (advance (:sub-view nj) report opts)
                       adds (mapv (fn [r] [r 1]) (:added sv1))
                       rems (mapv (fn [r] [r -1]) (:removed sv1))
                       both (into rems adds)]
                   [(conj njs (assoc nj :sub-view sv1))
                    (if (seq both) (assoc ndm (:idx nj) both) ndm)]))
               [[] {}]
               old-njs)
             total-indexed (reduce + 0 (map #(count (:tuples %)) (:pos-rels view)))
             ratio (if (pos? total-indexed) (/ (double (count relevant)) (double total-indexed)) 0.0)
             use-rebuild? (and db-after
                               (or (:force-rebuild? opts)
                                   (and (> total-indexed 64) (> ratio (:rebuild-threshold view)))))]
         (cond
           use-rebuild?
           (let [rebuilt (materialize db-after (:query view)
                                      (cond-> {:now now :rebuild-threshold (:rebuild-threshold view)}
                                        (:rules view) (assoc :rules (:rules view))))
                 old-rows (:rows view)
                 new-rows (:rows rebuilt)]
             (assoc rebuilt
                    :added (reduce disj new-rows old-rows)
                    :removed (reduce disj old-rows new-rows)
                    :stats {:mode :rebuild
                            :delta-tuples (count relevant)
                            :join-work (get-in rebuilt [:stats :join-work])}))

           (and (empty? relevant) (empty? nj-deltas))
           (assoc view :basis tx :now now :expiries expiries2 :expired-eids expired2
                  :not-joins new-njs :added #{} :removed #{}
                  :stats {:mode :noop :delta-tuples 0 :join-work 0})

           :else
           (let [retracted-datoms (mapv first (filter #(< (second %) 0) relevant))
                 v1 (assoc view :basis tx :now now :expiries expiries2 :expired-eids expired2
                           :old-not-joins old-njs :not-joins new-njs)]
             (apply-raw-deltas v1 relevant nj-deltas
                               {:kind :tx :tx tx :retracted-datoms retracted-datoms}))))))))

(defn advance-time
  "Advance the logical clock of `view` to `now` (WITHOUT any Datom write!),
   emitting synthetic `-1` DBSP retractions for every entity whose `:db/expires-at`
   crossed `<= now`. Updates rows, aggregates, rules, search, not-joins, and provenance atomically."
  [view now]
  (when-not (int? now)
    (throw (ex-info "advance-time requires an integer millisecond timestamp" {:now now})))
  (let [plan (:plan view)]
    (if (= :union (:kind plan))
      (let [[branches2 bdeltas]
            (reduce
              (fn [[bs ds] bi]
                (let [b0 (nth (:branches view) bi)
                      b1 (advance-time b0 now)
                      adds (map (fn [r] {:branch bi :row r :w 1}) (:added b1))
                      rems (map (fn [r] {:branch bi :row r :w -1}) (:removed b1))]
                  [(conj bs b1) (into (into ds rems) adds)]))
              [[] []]
              (range (count (:branches view))))
            u1 (assoc view :now now :branches branches2
                      :stats {:mode (if (empty? bdeltas) :time-noop :time-retraction)})]
        (if (empty? bdeltas)
          (assoc u1 :added #{} :removed #{})
          (union-apply-branch-deltas u1 bdeltas {:kind :expiry :now now})))
      (let [already (:expired-eids view)
            newly-expired (vec (keep (fn [[e exp]]
                                       (when (and (<= exp now) (not (contains? already e))) e))
                                     (:expiries view)))
            ;; Advance not-join sub-views in time too
            old-njs (:not-joins view)
            [new-njs nj-deltas]
            (reduce
              (fn [[njs ndm] nj]
                (let [sv1 (advance-time (:sub-view nj) now)
                      adds (mapv (fn [r] [r 1]) (:added sv1))
                      rems (mapv (fn [r] [r -1]) (:removed sv1))
                      both (into rems adds)]
                  [(conj njs (assoc nj :sub-view sv1))
                   (if (seq both) (assoc ndm (:idx nj) both) ndm)]))
              [[] {}]
              old-njs)]
        (if (and (empty? newly-expired) (empty? nj-deltas))
          (assoc view :now now :not-joins new-njs :added #{} :removed #{}
                 :stats {:mode :time-noop :expired-eids 0})
          (let [ex-set (into already newly-expired)
                ;; Gather base triples owned by newly-expired entities across pattern rels, rule base, and search indices
                pat-retrs (mapcat (fn [rel]
                                    (if (= :pattern (:kind rel))
                                      (mapcat (fn [e] (map (fn [tup] [tup -1]) (get (:by-e rel) e #{})))
                                              newly-expired)
                                      []))
                                  (concat (:pos-rels view) (:neg-rels view)))
                rule-retrs (if-let [rs (:rule-state view)]
                             (mapcat (fn [[_ brel]]
                                       (mapcat (fn [e] (map (fn [tup] [tup -1]) (get-in brel [:by-e e] #{})))
                                               newly-expired))
                                     (:base rs))
                             [])
                search-retrs (mapcat (fn [[_ ss]]
                                       (let [a (:attr ss)
                                             ks (keys (or (:docs ss) (:entries ss) {}))]
                                         (keep (fn [[e v]]
                                                 (when (contains? ex-set e) [[e a v] -1]))
                                               ks)))
                                     (:search-states view))
                retractions (vec (distinct (concat pat-retrs rule-retrs search-retrs)))
                v1 (assoc view :now now :expired-eids ex-set :old-not-joins old-njs :not-joins new-njs)]
            (-> (apply-raw-deltas v1 retractions nj-deltas
                                  {:kind :expiry :now now :expired-eids newly-expired})
                (assoc-in [:stats :mode] :time-retraction)
                (assoc-in [:stats :expired-eids] (count newly-expired)))))))))

;; ── Universal provenance & movable checkpoints ──────────────────────────────

(defn- expand-prov-datoms
  "Unwind any `[::rule pred tup]` tags inside `datoms` using `rule-state`,
   returning `{:datoms [...] :derivations [...]}`."
  [rule-state datoms]
  (reduce
    (fn [{:keys [base derivs]} d]
      (if (and (vector? d) (= ::rule (first d)) rule-state)
        (let [ex (ext/explain-derived rule-state (nth d 1) (nth d 2))]
          {:base (into base (:base-datoms ex))
           :derivs (conj derivs ex)})
        {:base (conj base d)
         :derivs derivs}))
    {:base #{} :derivs []}
    datoms))

(defn explain
  "Explain why output `row` is currently present in `view` (returning all
   supporting bindings, base datoms `[e a v]`, branch IDs, and recursive rule
   derivation chains), or why it was recently retracted."
  [view row]
  (let [plan (:plan view)]
    (if (= :union (:kind plan))
      (if (contains? (:rows view) row)
        (if (:aggregate? plan)
          (let [gk (vec (keep-indexed (fn [i sp] (when (= :var (:kind sp)) (nth row i)))
                                      (:find-specs plan)))
                dks (get-in view [:group-dks gk] #{})
                supports (vec (mapcat (fn [dk]
                                        (mapcat (fn [ds]
                                                  (map (fn [tag]
                                                         (let [[_ bi brow] tag
                                                               bex (explain (nth (:branches view) bi) brow)]
                                                           {:branch bi :dedup-key dk :branch-row brow
                                                            :datoms (vec (distinct (mapcat :datoms (:supports bex))))
                                                            :supports (:supports bex)}))
                                                       ds))
                                                (get-in view [:binding-prov dk] #{})))
                                      dks))]
            {:row row :present? true :multiplicity (count supports) :supports supports})
          (let [bs (sort (get-in view [:row-branches row] #{}))
                supports (vec (mapcat (fn [bi]
                                        (let [bex (explain (nth (:branches view) bi) row)]
                                          (map #(assoc % :branch bi) (:supports bex))))
                                      bs))]
            {:row row :present? true :branches (vec bs) :multiplicity (count supports) :supports supports}))
        (if-let [cause (get-in view [:last-retracted row])]
          {:row row :present? false :cause cause}
          {:row row :present? false :cause {:kind :never-derived}}))
      ;; Conjunction plan
      (if (contains? (:rows view) row)
        (if (:aggregate? plan)
          (let [gk (vec (keep-indexed (fn [i sp] (when (= :var (:kind sp)) (nth row i)))
                                      (:find-specs plan)))
                dks (get-in view [:group-dks gk] #{})
                supports (vec (mapcat (fn [dk]
                                        (map (fn [ds]
                                               (let [{:keys [base derivs]} (expand-prov-datoms (:rule-state view) ds)]
                                                 (cond-> {:dedup-key dk :datoms (vec (sort-by pr-str base))}
                                                   (seq derivs) (assoc :derivations derivs))))
                                             (get-in view [:binding-prov dk] #{})))
                                      dks))]
            {:row row :present? true :multiplicity (count supports) :supports supports})
          (let [sup (mapv (fn [entry]
                            (let [{:keys [base derivs]} (expand-prov-datoms (:rule-state view) (:datoms entry))]
                              (cond-> {:binding (:binding entry)
                                       :datoms (vec (sort-by pr-str base))}
                                (seq derivs) (assoc :derivations derivs))))
                          (sort-by pr-str (get-in view [:row-prov row] #{})))]
            {:row row :present? true :multiplicity (get-in view [:row-mult row] (count sup)) :supports sup}))
        (if-let [cause (get-in view [:last-retracted row])]
          {:row row :present? false :cause cause}
          {:row row :present? false :cause {:kind :never-derived}})))))

(defn checkpoint
  "Serialize a compiled DBSP `view` into a portable, pure-EDN checkpoint map
   that can move across fibers, processes, or hosts."
  [view]
  (let [plan (:plan view)]
    (if (= :union (:kind plan))
      {:format :datom.dbsp.compiler/v2-union
       :query (:query view)
       :rules (:rules view)
       :basis (:basis view)
       :now (:now view)
       :branches (mapv checkpoint (:branches view))
       :rows (:rows view)
       :rebuild-threshold (:rebuild-threshold view)}
      (let [has-ext? (or (some? (:rule-state view))
                         (seq (:search-states view))
                         (seq (:not-joins view)))]
        (if-not has-ext?
          ;; Preserve exact v1 checkpoint format for core queries!
          {:format :datom.dbsp.compiler/v1
           :query (:query view)
           :basis (:basis view)
           :now (:now view)
           :expiries (:expiries view)
           :expired-eids (:expired-eids view)
           :pos-tuples (mapv (fn [r] (vec (:tuples r))) (:pos-rels view))
           :neg-tuples (mapv (fn [r] (vec (:tuples r))) (:neg-rels view))
           :rows (:rows view)
           :rebuild-threshold (:rebuild-threshold view)}
          {:format :datom.dbsp.compiler/v2
           :query (:query view)
           :rules (:rules view)
           :basis (:basis view)
           :now (:now view)
           :expiries (:expiries view)
           :expired-eids (:expired-eids view)
           :pos-tuples (mapv (fn [sp r]
                               (if (= :pattern (:kind sp)) (vec (:tuples r)) []))
                             (:pos plan) (:pos-rels view))
           :rule-base-tuples (when-let [rs (:rule-state view)]
                               (vec (mapcat (fn [[_ brel]] (:tuples brel)) (:base rs))))
           :search-base-tuples (into {} (map (fn [[idx ss]]
                                               [idx (mapv (fn [[e v]] [e (:attr ss) v])
                                                          (keys (or (:docs ss) (:entries ss) {})))])
                                             (:search-states view)))
           :neg-tuples (mapv (fn [r] (vec (:tuples r))) (:neg-rels view))
           :not-joins (mapv (fn [nj] (checkpoint (:sub-view nj))) (:not-joins view))
           :rows (:rows view)
           :rebuild-threshold (:rebuild-threshold view)})))))

(defn restore
  "Restore a portable DBSP `checkpoint` produced by `checkpoint` without needing
   access to the original database."
  [ckpt]
  (case (:format ckpt)
    :datom.dbsp.compiler/v2-union
    (let [opts (cond-> {:now (:now ckpt) :rebuild-threshold (:rebuild-threshold ckpt)}
                 (:rules ckpt) (assoc :rules (:rules ckpt)))
          plan (compile-query (:query ckpt) opts)
          branches (mapv restore (:branches ckpt))
          init-deltas (vec (mapcat (fn [bi bv]
                                     (map (fn [r] {:branch bi :row r :w 1}) (:rows bv)))
                                   (range (count branches)) branches))
          u0 {:plan plan
              :query (:query ckpt)
              :rules (:rules ckpt)
              :basis (:basis ckpt)
              :now (:now ckpt)
              :branches branches
              :row-branches {}
              :rows #{}
              :added #{}
              :removed #{}
              :groups {}
              :group-dks {}
              :dedup-counts {}
              :binding-prov {}
              :last-retracted {}
              :rebuild-threshold (or (:rebuild-threshold ckpt) 0.35)
              :stats {:mode :restore :branches (count branches)}}]
      (union-apply-branch-deltas u0 init-deltas {:kind :restore}))

    (:datom.dbsp.compiler/v1 :datom.dbsp.compiler/v2)
    (let [opts (cond-> {} (:rules ckpt) (assoc :rules (:rules ckpt)))
          plan (compile-query (:query ckpt) opts)
          rule-state (when-let [cr (:compiled-rules plan)]
                       (ext/init-rules cr (or (:rule-base-tuples ckpt) [])))
          [pos-rels search-states]
          (reduce
            (fn [[rels sstates] sp]
              (let [i (:idx sp)]
                (case (:kind sp)
                  :pattern
                  [(conj rels (reduce rel-add (empty-rel :pattern) (nth (:pos-tuples ckpt) i))) sstates]

                  :rule-call
                  (let [tups (get-in rule-state [:derived (:pred sp) :tuples] #{})]
                    [(conj rels (reduce rel-add (empty-rel :rule-call) tups)) sstates])

                  :text-match
                  (let [idx0 (ext/make-text-index (:attr sp) (:query sp) (:min-score sp))
                        btups (mapv (fn [t] [t 1]) (get-in ckpt [:search-base-tuples i] []))
                        [idx1 ds] (ext/text-index-apply idx0 btups)
                        rel (reduce (fn [r {:keys [tuple base-datom]}] (rel-add r tuple base-datom))
                                    (empty-rel :text-match) ds)]
                    [(conj rels rel) (assoc sstates i idx1)])

                  :similar-to
                  (let [idx0 (ext/make-vec-index (:attr sp) (:query-vec sp) (:k sp) (:min-score sp))
                        btups (mapv (fn [t] [t 1]) (get-in ckpt [:search-base-tuples i] []))
                        [idx1 ds] (ext/vec-index-apply idx0 btups)
                        rel (reduce (fn [r {:keys [tuple base-datom]}] (rel-add r tuple base-datom))
                                    (empty-rel :similar-to) ds)]
                    [(conj rels rel) (assoc sstates i idx1)]))))
            [[] {}]
            (:pos plan))
          neg-rels (mapv #(reduce rel-add (empty-rel :pattern) %) (:neg-tuples ckpt))
          not-joins (vec (map-indexed (fn [j nj]
                                        (assoc nj :sub-view (restore (nth (:not-joins ckpt) j))))
                                      (:not-joins plan)))
          sp0 (nth (:pos plan) 0)
          r0 (nth pos-rels 0)
          seeds (vec (keep (fn [tup]
                             (when-let [b (unify-tuple {} sp0 tup)]
                               {:binding b :datoms [(prov-tag sp0 r0 tup)]}))
                           (:tuples r0)))
          joined (extend-join seeds (:pos plan) pos-rels (vec (range 1 (count (:pos plan)))))
          filtered (filterv #(eval-filters? (:filters plan) (:binding %)) joined)
          [pos-store neg-idx nj-idx vis-deltas]
          (reduce
            (fn [[pstore nidx njx vds] {:keys [binding datoms]}]
              (let [bkey [binding (set datoms)]
                    blocked (+ (count-neg-hits (:neg plan) neg-rels binding)
                               (count-not-join-hits not-joins binding))
                    pstore2 (assoc pstore bkey {:binding binding :datoms (set datoms) :blocked blocked})
                    nidx2 (reduce (fn [ni sp]
                                    (reduce (fn [ni2 v]
                                              (update-in ni2 [(:idx sp) v (get binding v)] (fnil conj #{}) bkey))
                                            ni (:vars sp)))
                                  nidx (:neg plan))
                    njx2 (reduce (fn [nx nj]
                                   (let [jk (mapv #(get binding %) (:vars nj))]
                                     (update-in nx [(:idx nj) jk] (fnil conj #{}) bkey)))
                                 njx not-joins)]
                [pstore2 nidx2 njx2 (if (= 0 blocked) (conj vds {:binding binding :datoms datoms :w 1}) vds)]))
            [{} {} {} []]
            filtered)
          base {:plan plan
                :query (:query ckpt)
                :rules (:rules ckpt)
                :basis (:basis ckpt)
                :now (:now ckpt)
                :expiries (:expiries ckpt)
                :expired-eids (:expired-eids ckpt)
                :rule-state rule-state
                :search-states search-states
                :pos-rels pos-rels
                :neg-rels neg-rels
                :not-joins not-joins
                :pos-store pos-store
                :neg-idx neg-idx
                :nj-idx nj-idx
                :rows #{}
                :added #{}
                :removed #{}
                :row-mult {}
                :row-prov {}
                :groups {}
                :group-dks {}
                :dedup-counts {}
                :binding-prov {}
                :last-retracted {}
                :rebuild-threshold (or (:rebuild-threshold ckpt) 0.35)
                :stats {:mode :restore :delta-tuples 0 :join-work (count filtered)}}]
      (apply-visible-delta base vis-deltas {:kind :restore}))

    (throw (ex-info "Invalid DBSP checkpoint format"
                    {:kind :invalid-checkpoint :format (:format ckpt)}))))

;; ── Persistent disk checkpoints + WAL-tail resume ───────────────────────────

(defn save-checkpoint!
  "Persist a CRC/SHA-256 verified DBSP checkpoint atomically to `path` via
   temp-file + rename so crashes never leave a half-written checkpoint."
  [view path]
  (let [ckpt (checkpoint view)
        body (safe-edn/encode ckpt {:max-depth 128})
        dig (ec.io.crypto/hex-encode (ec.io.crypto/sha256 body) :lower)
        envelope (safe-edn/encode {:magic "ECDC/1" :sha256 dig :body body} {:max-depth 16})
        tmp (str path ".tmp." (ec.sys/unique-id))]
    (ec.io.files/write tmp envelope)
    (ec.io.files/rename tmp path)
    {:path path :basis (:basis view) :sha256 dig :bytes (ec.data.bytes/size envelope)}))

(defn load-checkpoint
  "Load and verify a persisted DBSP checkpoint from `path` using `safe-edn/decode`.
   Fails closed on bad magic, SHA-256 tamper, or unsafe reader forms."
  [path]
  (let [raw (ec.io.files/read path)
        env (safe-edn/decode raw {:max-bytes 67108864 :max-depth 16})]
    (when-not (and (map? env) (= "ECDC/1" (:magic env)) (string? (:body env)) (string? (:sha256 env)))
      (throw (ex-info "Invalid DBSP checkpoint envelope" {:kind :invalid-checkpoint :path path})))
    (let [actual (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (:body env)) :lower)]
      (when-not (ec.io.crypto/ct-eq actual (:sha256 env))
        (throw (ex-info "DBSP checkpoint SHA-256 verification failed"
                        {:kind :checkpoint-corrupted :path path :expected (:sha256 env) :actual actual})))
      (restore (safe-edn/decode (:body env) {:max-bytes 67108864 :max-depth 128})))))

(defn resume-from-checkpoint!
  "Load persisted DBSP checkpoint at `path` (basis B0) and catch up to `db`
   (basis B1 >= B0) by replaying ONLY transactions strictly after B0 across
   the query's attributes — avoiding a full-database scan on restart."
  ([db path] (resume-from-checkpoint! db path {}))
  ([db path opts]
   (let [v0 (load-checkpoint path)
         b0 (:basis v0)
         b1 (d/basis-t db)]
     (cond
       (> b0 b1)
       (throw (ex-info "Checkpoint basis is ahead of target database"
                       {:kind :checkpoint-ahead :checkpoint-basis b0 :db-basis b1}))

       (= b0 b1)
       (assoc-in v0 [:stats :mode] :checkpoint-exact)

       :else
       (let [hist (d/history db)
             attrs (:attrs (:plan v0))
             new-by-tx
             (reduce
               (fn [by-tx a]
                 (reduce
                   (fn [m dt]
                     (let [t (idx/-tx dt)]
                       (if (and (> t b0) (<= t b1))
                         (update m t (fnil conj []) dt)
                         m)))
                   by-tx
                   (d/datoms hist :aevt a)))
               {}
               attrs)
             tx-ids (sort (keys new-by-tx))
             resumed (reduce
                       (fn [v tx]
                         (advance v {:tx tx :tx-datoms (get new-by-tx tx) :db-after db} opts))
                       v0
                       tx-ids)]
         (-> resumed
             (assoc :basis b1)
             (assoc-in [:stats :mode] :checkpoint-resumed)
             (assoc-in [:stats :replayed-txs] (count tx-ids))))))))

;; ── Extended CRM query ergonomics: cursor pagination, defaults, union views ─

(defn query-page
  "Sorted cursor pagination over any compiled or epistemic DBSP view."
  ([view] (query-page view {}))
  ([view opts]
   (let [rows (or (:present-rows view) (:rows view) #{})
         ob (:order-by opts)
         key-fn (cond
                  (int? ob) (fn [r] [(nth r ob) r])
                  (fn? ob)  (fn [r] [(ob r) r])
                  :else     identity)
         desc? (= :desc (:dir opts))
         sorted (let [s (vec (sort-by key-fn rows))]
                  (if desc? (vec (rseq s)) s))
         after (:after opts)
         sliced (if (some? after)
                  (let [ak (key-fn after)]
                    (vec (drop-while (fn [r]
                                       (let [c (compare (key-fn r) ak)]
                                         (if desc? (>= c 0) (<= c 0))))
                                     sorted)))
                  sorted)
         lim (max 1 (or (:limit opts) 50))
         page (vec (take lim sliced))
         more? (> (count sliced) lim)]
     {:rows page
      :total (count sorted)
      :more? more?
      :next-cursor (when (and more? (seq page)) (peek page))})))

(defn project-with-defaults
  "Left-outer `get-else` enrichment over `rows`."
  [db rows eid-col attr-defaults]
  (let [attrs (mapv first attr-defaults)]
    (mapv (fn [row]
            (let [eid (nth row eid-col)
                  pulled (d/pull db attrs eid)
                  extras (mapv (fn [[a dflt]]
                                 (if (contains? pulled a) (get pulled a) dflt))
                               attr-defaults)]
              (into (vec row) extras)))
          rows)))

(defn union-views
  "Combine multiple compiled or epistemic DBSP views (`or`-union semantics)
   into a deduplicated row set, preserving source attribution."
  [views]
  (let [rows (reduce (fn [acc v] (into acc (or (:present-rows v) (:rows v) #{}))) #{} views)
        unknowns (reduce (fn [acc v] (merge acc (or (:unknown-rows v) {}))) {} views)
        net-unknowns (apply dissoc unknowns (seq rows))]
    {:rows rows
     :present-rows rows
     :unknown-rows net-unknowns
     :view-status (if (empty? net-unknowns) :complete :degraded)}))
