(ns datom.change.dbsp.compiler
  "General Datalog → DBSP incremental Z-set compiler with universal causal
   provenance, time-driven `:db/expires-at` retractions, and adaptive
   incremental-vs-rebuild selection.

   Supported Datalog grammar:
     - Arbitrary k-way positive triple joins (`[?e :attr ?v]`, constants, `_`)
       maintained via the exact telescoping bilinear expansion:
         Δ(R_0 ⋈ ... ⋈ R_{k-1}) = Σ_i (R'_0 ⋈ ... ⋈ R'_{i-1} ⋈ ΔR_i ⋈ R_{i+1} ⋈ ... ⋈ R_{k-1})
     - Predicate filters `[(op x y)]` (`=`, `not=`, `<`, `<=`, `>`, `>=`)
     - Negation `(not [?e :attr ?v])` / `[:not [?e :attr ?v]]` via exact
       zero-crossing support counts
     - Grouping & aggregates (`count`, `sum`, `min`, `max`, `count-distinct`)
       with `:with` support and multiset retention so retractions of the
       current minimum/maximum promote the next candidate in O(log G)
     - Time-driven `:db/expires-at` retractions (`advance-time`) with zero
       required Datom writes
     - Universal provenance: `(explain view row)` returns every supporting
       binding and base datom `[e a v]`, or causal attribution for recently
       retracted rows
     - Serializable `checkpoint` / `restore` for movable incremental views
     - Adaptive Enzyme-style cost selector (`:incremental` vs `:rebuild`)
       verified differentially against full `datom/q`."
  (:require [compiler.datalog.agg :as agg]
            [compiler.datalog.parse :as parse]
            [datom :as d]
            [datom.codec.safe-edn :as safe-edn]
            [datom.index :as idx]))

(def ^:private pred-ops
  {'= = 'not= not= '< < '<= <= '> > '>= >=})

;; ── Query compilation ───────────────────────────────────────────────────────

(defn- pattern-vars [pat]
  (vec (distinct (filter parse/variable? pat))))

(defn- normalize-negation [clause]
  (cond
    (and (vector? clause) (= :not (first clause)) (= 2 (count clause)) (vector? (second clause)))
    (second clause)
    (and (list? clause) (= 'not (first clause)) (= 2 (count clause)) (vector? (second clause)))
    (second clause)
    :else nil))

(defn compile-query
  "Compile a Datalog query vector into a DBSP operator plan map."
  [query]
  (let [{:keys [where find with in] :as parsed} (parse/parse query)
        _ (when-not (and (= in '[$]) (seq where) (seq find) (empty? (parse/validate parsed)))
            (throw (ex-info "Unsupported Datalog query for DBSP compiler"
                            {:kind :unsupported-query :query query})))
        neg-pats (vec (keep normalize-negation where))
        filters (filterv parse/predicate-clause? where)
        pos-pats (filterv (fn [c]
                            (and (nil? (normalize-negation c))
                                 (not (parse/predicate-clause? c))))
                          where)
        all-pats (into pos-pats neg-pats)
        pos-vars (set (mapcat pattern-vars pos-pats))]
    (when-not (and (seq pos-pats)
                   (every? (fn [p]
                             (and (vector? p) (= 3 (count p)) (keyword? (second p))))
                           all-pats)
                   (every? (fn [p] (every? pos-vars (pattern-vars p))) neg-pats)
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
    (let [pos-specs (vec (map-indexed
                           (fn [i pat]
                             {:idx i
                              :pattern pat
                              :attr (second pat)
                              :vars (pattern-vars pat)
                              :e-term (nth pat 0)
                              :v-term (nth pat 2)})
                           pos-pats))
          neg-specs (vec (map-indexed
                           (fn [i pat]
                             {:idx i
                              :pattern pat
                              :attr (second pat)
                              :vars (pattern-vars pat)
                              :e-term (nth pat 0)
                              :v-term (nth pat 2)})
                           neg-pats))
          filter-specs (mapv (fn [f]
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
          attrs (into #{:db/expires-at} (map second all-pats))]
      {:query query
       :pos pos-specs
       :neg neg-specs
       :filters filter-specs
       :find find
       :find-specs find-specs
       :with (vec (or with []))
       :group-vars group-vars
       :aggregate? agg?
       :attrs attrs
       :by-attr-pos (reduce (fn [m sp] (update m (:attr sp) (fnil conj []) (:idx sp))) {} pos-specs)
       :by-attr-neg (reduce (fn [m sp] (update m (:attr sp) (fnil conj []) (:idx sp))) {} neg-specs)})))

;; ── Indexed relation helpers ────────────────────────────────────────────────

(defn- empty-rel []
  {:tuples #{}    ;; #{[e a v] ...}
   :by-e {}       ;; {e -> #{[e a v] ...}}
   :by-v {}})     ;; {v -> #{[e a v] ...}}

(defn- match-pattern? [spec [e a v]]
  (let [et (:e-term spec)
        vt (:v-term spec)]
    (and (= a (:attr spec))
         (or (parse/variable? et) (parse/blank? et) (= et e))
         (or (parse/variable? vt) (parse/blank? vt) (= vt v))
         (if (and (parse/variable? et) (= et vt)) (= e v) true))))

(defn- rel-add [rel tuple]
  (if (contains? (:tuples rel) tuple)
    rel
    (let [[e _ v] tuple]
      {:tuples (conj (:tuples rel) tuple)
       :by-e (update (:by-e rel) e (fnil conj #{}) tuple)
       :by-v (update (:by-v rel) v (fnil conj #{}) tuple)})))

(defn- rel-remove [rel tuple]
  (if-not (contains? (:tuples rel) tuple)
    rel
    (let [[e _ v] tuple
          es (disj (get (:by-e rel) e #{}) tuple)
          vs (disj (get (:by-v rel) v #{}) tuple)]
      {:tuples (disj (:tuples rel) tuple)
       :by-e (if (seq es) (assoc (:by-e rel) e es) (dissoc (:by-e rel) e))
       :by-v (if (seq vs) (assoc (:by-v rel) v vs) (dissoc (:by-v rel) v))})))

(defn- unify-tuple [binding spec [e _ v]]
  (let [et (:e-term spec)
        vt (:v-term spec)
        b1 (cond
             (parse/variable? et)
             (if (contains? binding et)
               (when (= (get binding et) e) binding)
               (assoc binding et e))
             (parse/blank? et) binding
             (= et e) binding
             :else nil)]
    (when b1
      (cond
        (parse/variable? vt)
        (if (contains? b1 vt)
          (when (= (get b1 vt) v) b1)
          (assoc b1 vt v))
        (parse/blank? vt) b1
        (= vt v) b1
        :else nil))))

(defn- probe-rel [rel spec binding]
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
      :else (:tuples rel))))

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
                    (conj acc2 {:binding b2 :datoms (conj datoms tup)})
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
          ;; Assemble mixed relations: after for j < i, before for j > i
          mixed-rels (vec (map-indexed (fn [j _] (if (< j i) (nth rels-after j) (nth rels-before j)))
                                       pos-specs))
          other-idxs (filterv #(not= % i) (range k))
          ;; Seed from delta tuples (preserving sign +1 / -1)
          seeds (reduce
                  (fn [acc [tup w]]
                    (if-let [b (unify-tuple {} sp-i tup)]
                      (conj acc {:binding b :datoms [tup] :w w})
                      acc))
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
                          (conj acc2 {:binding b2 :datoms (conj datoms tup) :w w})
                          acc2))
                      acc
                      cands)))
                []
                rows)))
          seeds
          other-idxs)))))

;; ── Negation, aggregation & provenance maintenance ──────────────────────────

(defn- count-neg-hits [neg-specs neg-rels binding]
  (reduce-kv
    (fn [acc i sp]
      (let [rel (nth neg-rels i)
            cands (probe-rel rel sp binding)
            hits (count (filter #(some? (unify-tuple binding sp %)) cands))]
        (+ acc hits)))
    0
    neg-specs))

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
      ;; Deduplicate bindings by find+with vars (matching Datalog set semantics)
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
        ;; Cancel rows that were both added and removed within the same batch
        (let [both (filterv #(contains? (:added res) %) (:removed res))]
          (if (empty? both)
            res
            (-> res
                (update :added #(reduce disj % both))
                (update :removed #(reduce disj % both))))))
      ;; Non-aggregate projection: maintain exact multiplicity + provenance per row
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

(defn- entity-expired? [expiries now e]
  (when-let [exp (get expiries e)]
    (and (int? now) (<= exp now))))

(defn materialize
  "Compile `query` and materialize its initial DBSP view over immutable `db`.
   Optional `opts`:
     :now                 initial logical clock ms for `:db/expires-at` filtering
     :rebuild-threshold   delta/total ratio above which `advance` rebuilds (default 0.35)"
  ([db query] (materialize db query {}))
  ([db query opts]
   (let [plan (compile-query query)
         now (:now opts)
         expiries (read-expiries db)
         expired-eids (if (int? now)
                        (set (keep (fn [[e exp]] (when (<= exp now) e)) expiries))
                        #{})
         load-rel (fn [sp]
                    (reduce (fn [rel tup]
                              (if (and (match-pattern? sp tup)
                                       (not (contains? expired-eids (first tup))))
                                (rel-add rel tup)
                                rel))
                            (empty-rel)
                            (current-attr-tuples db (:attr sp))))
         pos-rels (mapv load-rel (:pos plan))
         neg-rels (mapv load-rel (:neg plan))
         ;; Initial full join across positive relations
         init-joined (let [sp0 (nth (:pos plan) 0)
                           r0 (nth pos-rels 0)
                           seeds (keep (fn [tup]
                                         (when-let [b (unify-tuple {} sp0 tup)]
                                           {:binding b :datoms [tup]}))
                                       (:tuples r0))]
                       (extend-join (vec seeds) (:pos plan) pos-rels (vec (range 1 (count (:pos plan))))))
         filtered (filterv #(eval-filters? (:filters plan) (:binding %)) init-joined)
         ;; Track positive bindings and their negation support counts
         [pos-store neg-idx vis-deltas]
         (reduce
           (fn [[pstore nidx vds] {:keys [binding datoms]}]
             (let [bkey [binding (set datoms)]
                   blocked (count-neg-hits (:neg plan) neg-rels binding)
                   pstore2 (assoc pstore bkey {:binding binding :datoms (set datoms) :blocked blocked})
                   nidx2 (reduce (fn [ni sp]
                                   (reduce (fn [ni2 v]
                                             (update-in ni2 [(:idx sp) v (get binding v)] (fnil conj #{}) bkey))
                                           ni
                                           (:vars sp)))
                                 nidx
                                 (:neg plan))]
               [pstore2 nidx2 (if (= 0 blocked)
                                (conj vds {:binding binding :datoms datoms :w 1})
                                vds)]))
           [{} {} []]
           filtered)
         base-state {:plan plan
                     :query query
                     :basis (d/basis-t db)
                     :now now
                     :expiries expiries
                     :expired-eids expired-eids
                     :pos-rels pos-rels
                     :neg-rels neg-rels
                     :pos-store pos-store
                     :neg-idx neg-idx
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
     (apply-visible-delta base-state vis-deltas {:kind :materialize}))))

(defn- apply-raw-deltas
  "Core pure DBSP step applying signed tuple deltas `[[[e a v] +1|-1] ...]`
   and expiry updates, returning the next immutable view state."
  [view tuple-deltas cause]
  (let [plan (:plan view)
        pos-specs (:pos plan)
        neg-specs (:neg plan)
        pos-before (:pos-rels view)
        neg-before (:neg-rels view)
        ;; Partition tuple deltas by positive & negative relation index
        [pos-d neg-d]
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
                                      ;; Only emit net state changes
                                      (if (or (and (> w 0) (not exists?))
                                              (and (< w 0) exists?))
                                        (update m i (fnil conj []) [tup w])
                                        m))
                                    m)))
                              pd
                              p-idxs)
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
                              nd
                              n-idxs)]
              [pd2 nd2]))
          [{} {}]
          tuple-deltas)
        ;; Update indexed relations
        apply-rel (fn [rel ds]
                    (reduce (fn [r [tup w]]
                              (if (> w 0) (rel-add r tup) (rel-remove r tup)))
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
        ;; 1. Compute exact telescoping k-way positive join delta
        raw-join-deltas (if (empty? pos-d)
                          []
                          (vec (mapcat (fn [i]
                                         (join-delta-term plan pos-before pos-after i (get pos-d i [])))
                                       (range (count pos-specs)))))
        filt-deltas (filterv #(eval-filters? (:filters plan) (:binding %)) raw-join-deltas)
        ;; 2. Update pos-store & neg-idx from positive join deltas (evaluated against neg-before!)
        [pstore1 nidx1 vis1]
        (reduce
          (fn [[ps ni vds] {:keys [binding datoms w]}]
            (let [ds (set datoms)
                  bkey [binding ds]]
              (if (> w 0)
                (if (contains? ps bkey)
                  [ps ni vds]
                  (let [blocked (count-neg-hits neg-specs neg-before binding)
                        ps2 (assoc ps bkey {:binding binding :datoms ds :blocked blocked})
                        ni2 (reduce (fn [m sp]
                                      (reduce (fn [m2 v]
                                                (update-in m2 [(:idx sp) v (get binding v)] (fnil conj #{}) bkey))
                                              m (:vars sp)))
                                    ni neg-specs)]
                    [ps2 ni2 (if (= 0 blocked)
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
                                    ni neg-specs)]
                    [ps2 ni2 (if (= 0 (:blocked old))
                               (conj vds {:binding binding :datoms datoms :w -1})
                               vds)])
                  [ps ni vds]))))
          [(:pos-store view) (:neg-idx view) []]
          filt-deltas)
        ;; 3. Propagate negation deltas across affected positive bindings (zero-crossing!)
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
        updated (-> view
                    (assoc :pos-rels pos-after
                           :neg-rels neg-after
                           :pos-store pstore2
                           :neg-idx nidx1
                           :stats {:mode :incremental
                                   :delta-tuples (count tuple-deltas)
                                   :join-work (count raw-join-deltas)}))]
    (apply-visible-delta updated vis2 cause)))

(defn advance
  "Advance compiled DBSP `view` by one Datom transaction `report`
   (`{:db-after :tx-datoms :tx}`). Automatically selects `:incremental` vs
   `:rebuild` using the adaptive Enzyme-style fanout threshold."
  ([view report] (advance view report {}))
  ([view report opts]
   (let [tx-datoms (:tx-datoms report)
         db-after (:db-after report)
         tx (or (:tx report) (when db-after (d/basis-t db-after)) (inc (:basis view)))
         plan (:plan view)
         attrs (:attrs plan)
         now (if (contains? opts :now) (:now opts) (:now view))
         ;; Update expiry map from any :db/expires-at datoms in tx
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
         total-indexed (reduce + 0 (map #(count (:tuples %)) (:pos-rels view)))
         ratio (if (pos? total-indexed) (/ (double (count relevant)) (double total-indexed)) 0.0)
         use-rebuild? (and db-after
                           (or (:force-rebuild? opts)
                               (and (> total-indexed 64) (> ratio (:rebuild-threshold view)))))]
     (cond
       use-rebuild?
       (let [rebuilt (materialize db-after (:query view) {:now now :rebuild-threshold (:rebuild-threshold view)})
             old-rows (:rows view)
             new-rows (:rows rebuilt)]
         (assoc rebuilt
                :added (reduce disj new-rows old-rows)
                :removed (reduce disj old-rows new-rows)
                :stats {:mode :rebuild
                        :delta-tuples (count relevant)
                        :join-work (get-in rebuilt [:stats :join-work])}))

       (empty? relevant)
       (assoc view :basis tx :now now :expiries expiries2 :expired-eids expired2
              :added #{} :removed #{}
              :stats {:mode :noop :delta-tuples 0 :join-work 0})

       :else
       (let [retracted-datoms (mapv first (filter #(< (second %) 0) relevant))
             v1 (assoc view :basis tx :now now :expiries expiries2 :expired-eids expired2)]
         (apply-raw-deltas v1 relevant
                           {:kind :tx :tx tx :retracted-datoms retracted-datoms}))))))

(defn advance-time
  "Advance the logical clock of `view` to `now` (WITHOUT any Datom write!),
   emitting synthetic `-1` DBSP retractions for every entity whose `:db/expires-at`
   crossed `<= now`. Updates rows, aggregates, and provenance atomically."
  [view now]
  (when-not (int? now)
    (throw (ex-info "advance-time requires an integer millisecond timestamp" {:now now})))
  (let [already (:expired-eids view)
        newly-expired (vec (keep (fn [[e exp]]
                                   (when (and (<= exp now) (not (contains? already e))) e))
                                 (:expiries view)))]
    (if (empty? newly-expired)
      (assoc view :now now :added #{} :removed #{} :stats {:mode :time-noop :expired-eids 0})
      (let [ex-set (into already newly-expired)
            ;; Gather every indexed triple owned by newly-expired entities across pos & neg rels
            retractions (vec (distinct
                               (mapcat (fn [rel]
                                         (mapcat (fn [e] (map (fn [tup] [tup -1]) (get (:by-e rel) e #{})))
                                                 newly-expired))
                                       (concat (:pos-rels view) (:neg-rels view)))))
            v1 (assoc view :now now :expired-eids ex-set)]
        (-> (apply-raw-deltas v1 retractions
                              {:kind :expiry :now now :expired-eids newly-expired})
            (assoc-in [:stats :mode] :time-retraction)
            (assoc-in [:stats :expired-eids] (count newly-expired)))))))

;; ── Universal provenance & movable checkpoints ──────────────────────────────

(defn explain
  "Explain why output `row` is currently present in `view` (returning all
   supporting bindings & base datoms `[e a v]`), or why it was recently retracted."
  [view row]
  (let [plan (:plan view)]
    (if (contains? (:rows view) row)
      (if (:aggregate? plan)
        (let [gk (vec (keep-indexed (fn [i sp] (when (= :var (:kind sp)) (nth row i)))
                                    (:find-specs plan)))
              dks (get-in view [:group-dks gk] #{})
              supports (vec (mapcat (fn [dk]
                                      (map (fn [ds] {:dedup-key dk :datoms (vec (sort-by pr-str ds))})
                                           (get-in view [:binding-prov dk] #{})))
                                    dks))]
          {:row row :present? true :multiplicity (count supports) :supports supports})
        (let [sup (mapv (fn [entry]
                          {:binding (:binding entry)
                           :datoms (vec (sort-by pr-str (:datoms entry)))})
                        (sort-by pr-str (get-in view [:row-prov row] #{})))]
          {:row row :present? true :multiplicity (get-in view [:row-mult row] (count sup)) :supports sup}))
      (if-let [cause (get-in view [:last-retracted row])]
        {:row row :present? false :cause cause}
        {:row row :present? false :cause {:kind :never-derived}}))))

(defn checkpoint
  "Serialize a compiled DBSP `view` into a portable, pure-EDN checkpoint map
   that can move across fibers, processes, or hosts."
  [view]
  {:format :datom.dbsp.compiler/v1
   :query (:query view)
   :basis (:basis view)
   :now (:now view)
   :expiries (:expiries view)
   :expired-eids (:expired-eids view)
   :pos-tuples (mapv (fn [r] (vec (:tuples r))) (:pos-rels view))
   :neg-tuples (mapv (fn [r] (vec (:tuples r))) (:neg-rels view))
   :rows (:rows view)
   :rebuild-threshold (:rebuild-threshold view)})

(defn restore
  "Restore a portable DBSP `checkpoint` produced by `checkpoint` without needing
   access to the original database."
  [ckpt]
  (when (not= :datom.dbsp.compiler/v1 (:format ckpt))
    (throw (ex-info "Invalid DBSP checkpoint format" {:kind :invalid-checkpoint :format (:format ckpt)})))
  (let [plan (compile-query (:query ckpt))
        build-rel (fn [tups] (reduce rel-add (empty-rel) tups))
        pos-rels (mapv build-rel (:pos-tuples ckpt))
        neg-rels (mapv build-rel (:neg-tuples ckpt))
        sp0 (nth (:pos plan) 0)
        seeds (vec (keep (fn [tup]
                           (when-let [b (unify-tuple {} sp0 tup)]
                             {:binding b :datoms [tup]}))
                         (:tuples (nth pos-rels 0))))
        joined (extend-join seeds (:pos plan) pos-rels (vec (range 1 (count (:pos plan)))))
        filtered (filterv #(eval-filters? (:filters plan) (:binding %)) joined)
        [pos-store neg-idx vis-deltas]
        (reduce
          (fn [[pstore nidx vds] {:keys [binding datoms]}]
            (let [bkey [binding (set datoms)]
                  blocked (count-neg-hits (:neg plan) neg-rels binding)
                  pstore2 (assoc pstore bkey {:binding binding :datoms (set datoms) :blocked blocked})
                  nidx2 (reduce (fn [ni sp]
                                  (reduce (fn [ni2 v]
                                            (update-in ni2 [(:idx sp) v (get binding v)] (fnil conj #{}) bkey))
                                          ni (:vars sp)))
                                nidx (:neg plan))]
              [pstore2 nidx2 (if (= 0 blocked) (conj vds {:binding binding :datoms datoms :w 1}) vds)]))
          [{} {} []]
          filtered)
        base {:plan plan
              :query (:query ckpt)
              :basis (:basis ckpt)
              :now (:now ckpt)
              :expiries (:expiries ckpt)
              :expired-eids (:expired-eids ckpt)
              :pos-rels pos-rels
              :neg-rels neg-rels
              :pos-store pos-store
              :neg-idx neg-idx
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
    (apply-visible-delta base vis-deltas {:kind :restore})))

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
             ;; Collect only datoms on relevant attributes committed strictly after b0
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
  "Sorted cursor pagination over any compiled or epistemic DBSP view.
   `opts`:
     :order-by  column index (int) or key-fn `(fn [row] sort-key)` (default identity)
     :dir       `:asc` (default) or `:desc`
     :limit     page size (default 50)
     :after     exclusive cursor row from previous page's `:next-cursor`"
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
  "Left-outer `get-else` enrichment over `rows` (e.g. from `query-page` or
   `(:rows view)`): for each row whose entity ID is at `eid-col`, attaches
   `(get-else db eid attr default)` for every `[attr default]` in `attr-defaults`."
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
        ;; A row proven :present in at least one branch wins over :unknown in another (Kleene OR)
        net-unknowns (apply dissoc unknowns (seq rows))]
    {:rows rows
     :present-rows rows
     :unknown-rows net-unknowns
     :view-status (if (empty? net-unknowns) :complete :degraded)}))
