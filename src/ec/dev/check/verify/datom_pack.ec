(ns ^:native ec.dev.check.verify.datom-pack
  (:require [ec.dev.check.verify.model :as model]))

;; ============================================================================
;; ec.dev.check.verify.datom-pack — Production Datom Verification Pack
;;
;; Schema-driven Datom database generation & domain-aware shrinking:
;;   - `gen-db`:        Generates schema-valid small Datom DBs (types, uniqueness,
;;                      :card :one/:many, :required?, acyclic/cyclic refs) and
;;                      shrinks counterexamples to minimal valid datom sets.
;;   - `tx-preserves?`: Verifies that a transaction function preserves BOTH schema
;;                      validity AND a business invariant, with anti-vacuity tracking.
;;   - `reads-sound?`:  Tests both `:db/add` and `:db/retract` mutations outside
;;                      declared `:reads` with varied values & anti-vacuity tracking.
;;   - `query-equiv?`:  Verifies that two queries produce identical results across
;;                      all schema-valid DBs.
;; ============================================================================

(defn- safe-sort-datoms [datoms]
  ;; Avoid throwing on incomparable mixed value types across attributes.
  (vec (sort-by (fn [[e a v]] [e (str a) (pr-str v)]) datoms)))

(defn datoms->tx
  "Convert a DB snapshot into standard Datom `:db/add` transaction data."
  [db]
  (mapv (fn [[e a v]] [:db/add e a v]) (safe-sort-datoms (:datoms db))))

(defn entity
  "Look up entity map `{attr -> val-or-set}` for `eid` in DB snapshot `db`.
   Returns `nil` if `eid` has no datoms (matching real Datom semantics)."
  [db eid]
  (let [schema (:schema db)
        res (reduce
              (fn [m [e a v]]
                (if (= e eid)
                  (if (= :many (get-in schema [a :card]))
                    (update m a (fnil conj #{}) v)
                    (assoc m a v))
                  m))
              {}
              (:datoms db))]
    (when (pos? (count res))
      (assoc res :db/id eid))))

(defn eids-with
  "Return sorted vector of entity IDs that have attribute `attr` in `db`."
  [db attr]
  (vec (sort (set (keep (fn [[e a _]] (when (= a attr) e)) (:datoms db))))))

(defn apply-tx
  "Apply standard Datom tx-ops (`[:db/add e a v]`, `[:db/retract e a v]`,
   `[:db/retractEntity e]`) to `db`, enforcing `:card :one` replacement."
  [db tx-ops]
  (let [schema (:schema db)]
    (reduce
      (fn [d op]
        (case (first op)
          :db/add
          (let [[_ e a v] op
                base (if (= :many (get-in schema [a :card]))
                       (:datoms d)
                       (set (remove (fn [[e0 a0 _]] (and (= e0 e) (= a0 a))) (:datoms d))))]
            (assoc d :datoms (conj base [e a v])))

          :db/retract
          (let [[_ e a v] op]
            (if (= 4 (count op))
              (assoc d :datoms (disj (:datoms d) [e a v]))
              (assoc d :datoms (set (remove (fn [[e0 a0 _]] (and (= e0 e) (= a0 a))) (:datoms d))))))

          :db/retractEntity
          (let [eid (second op)]
            (assoc d :datoms (set (remove (fn [[e0 _ _]] (= e0 eid)) (:datoms d)))))

          d))
      db
      tx-ops)))

;; ── Schema Validation & DB Generator with Minimal-DB Shrinking ──────────────

(defn- valid-val? [aspec v eids]
  (case (:type aspec)
    :int  (and (int? v)
               (if-let [lo (:min aspec)] (>= v lo) true)
               (if-let [hi (:max aspec)] (<= v hi) true))
    :bool (boolean? v)
    :kw   (and (keyword? v)
               (if-let [vs (:values aspec)] (contains? (set vs) v) true))
    :str  (and (string? v)
               (if-let [vs (:values aspec)] (contains? (set vs) v) true))
    :ref  (and (int? v) (contains? eids v))
    true))

(defn- graph-has-cycle? [edges]
  ;; O(V + E) 3-color DFS cycle detection (0=unvisited, 1=visiting, 2=done).
  (let [color (atom {})]
    (letfn [(dfs [u]
              (case (get @color u 0)
                1 true
                2 false
                (do
                  (swap! color assoc u 1)
                  (let [cyc (boolean (some dfs (get edges u #{})))]
                    (swap! color assoc u 2)
                    cyc))))]
      (boolean (some dfs (keys edges))))))

(defn valid-db?
  "Check that `db` respects its schema (types, cardinality :one, uniqueness,
   :required? attributes on present entities, and acyclic ref attributes)."
  [db]
  (and (map? db)
       (map? (:schema db))
       (set? (:datoms db))
       (let [schema (:schema db)
             datoms (:datoms db)
             eids   (set (map first datoms))
             req-attrs (vec (keep (fn [[a s]] (when (:required? s) a)) schema))]
         (and
           ;; 1. Attribute & value type validity
           (every? (fn [[e a v]]
                     (and (int? e)
                          (contains? schema a)
                          (valid-val? (get schema a) v eids)))
                   datoms)
           ;; 2. Required attributes present on every existing entity
           (every? (fn [eid]
                     (let [present (set (keep (fn [[e a _]] (when (= e eid) a)) datoms))]
                       (every? #(contains? present %) req-attrs)))
                   eids)
           ;; 3. Cardinality :one (at most one value per [e a])
           (let [card-one (filter #(not= :many (get-in schema [(second %) :card])) datoms)
                 pairs    (map (fn [[e a _]] [e a]) card-one)]
             (= (count pairs) (count (set pairs))))
           ;; 4. Uniqueness
           (every? (fn [[a aspec]]
                     (if-not (:unique? aspec)
                       true
                       (let [vals-a (keep (fn [[_ a0 v]] (when (= a0 a) v)) datoms)]
                         (= (count vals-a) (count (set vals-a))))))
                   schema)
           ;; 5. Acyclic ref attributes
           (every? (fn [[a aspec]]
                     (if-not (and (= :ref (:type aspec)) (:acyclic? aspec))
                       true
                       (let [edges (reduce (fn [m [e a0 v]]
                                             (if (= a0 a) (update m e (fnil conj #{}) v) m))
                                           {}
                                           datoms)]
                         (not (graph-has-cycle? edges)))))
                   schema)))))

(defn- val-gen-for [aspec eids cur-eid]
  (cond
    (:gen aspec) (:gen aspec)
    :else
    (case (:type aspec)
      :int  (model/gen-int (or (:min aspec) 0) (or (:max aspec) 20))
      :bool (model/gen-bool)
      :kw   (model/gen-elements (or (:values aspec) [:a :b :c]))
      :str  (model/gen-elements (or (:values aspec) ["alpha" "beta" "gamma"]))
      :ref  (let [targets (if (:acyclic? aspec)
                            (filterv #(< % cur-eid) eids)
                            (vec eids))]
              (when (pos? (count targets))
                (model/gen-elements targets)))
      (model/gen-int 0 10))))

(defn gen-db
  "Build a schema-aware Datom DB generator with minimal-datom shrinking.
   Options: `{:max-entities 5}`."
  ([schema] (gen-db schema {}))
  ([schema opts]
   (let [max-ents (or (:max-entities opts) 5)
         non-ref-attrs (vec (sort (remove #(= :ref (get-in schema [% :type])) (keys schema))))
         ref-attrs     (vec (sort (filter #(= :ref (get-in schema [% :type])) (keys schema))))]
     {:kind :datom-db
      :schema schema
      :sample
      (fn [rng]
        (let [[n-ents r0] (model/rand-range rng 1 max-ents)
              eids (vec (range 1 (+ n-ents 1)))
              ;; Pass 1: non-ref attributes (ensures live entities exist before refs!)
              [ds1 uq1 r1]
              (loop [ei 0 r r0 datoms #{} used-uniq {}]
                (if (>= ei n-ents)
                  [datoms used-uniq r]
                  (let [eid (nth eids ei)
                        [datoms2 uniq2 r2]
                        (reduce
                          (fn [[ds uq r-cur] a]
                            (let [aspec (get schema a)
                                  [present r-p] (model/rand-range r-cur 0 1)]
                              (if (and (= present 0) (not (:required? aspec)))
                                [ds uq r-p]
                                (let [[n-vals r-n] (if (= :many (:card aspec))
                                                     (model/rand-range r-p 1 3)
                                                     [1 r-p])
                                      vg (val-gen-for aspec eids eid)]
                                  (if-not vg
                                    [ds uq r-n]
                                    (loop [k 0 d-acc ds u-acc uq rk r-n]
                                      (if (>= k n-vals)
                                        [d-acc u-acc rk]
                                        (let [[v rk2] ((:sample vg) rk)]
                                          (if (and (:unique? aspec) (contains? (get u-acc a #{}) v))
                                            (recur (+ k 1) d-acc u-acc rk2)
                                            (recur (+ k 1)
                                                   (conj d-acc [eid a v])
                                                   (if (:unique? aspec) (update u-acc a (fnil conj #{}) v) u-acc)
                                                   rk2))))))))))
                          [datoms used-uniq r]
                          non-ref-attrs)]
                    (recur (+ ei 1) r2 datoms2 uniq2))))
              ;; Pass 2: ref attributes pointing to actually live entities (supports cyclic when :acyclic? false!)
              live-eids (vec (sort (set (map first ds1))))
              [ds2 _ r2]
              (if (or (empty? ref-attrs) (empty? live-eids))
                [ds1 uq1 r1]
                (loop [rem live-eids r r1 datoms ds1 used-uniq uq1]
                  (if (empty? rem)
                    [datoms used-uniq r]
                    (let [eid (first rem)
                          [d2 u2 r-next]
                          (reduce
                            (fn [[ds uq r-cur] a]
                              (let [aspec (get schema a)
                                    [present r-p] (model/rand-range r-cur 0 1)]
                                (if (and (= present 0) (not (:required? aspec)))
                                  [ds uq r-p]
                                  (if-let [vg (val-gen-for aspec live-eids eid)]
                                    (let [[v r-v] ((:sample vg) r-p)]
                                      (if (and (:unique? aspec) (contains? (get uq a #{}) v))
                                        [ds uq r-v]
                                        [(conj ds [eid a v])
                                         (if (:unique? aspec) (update uq a (fnil conj #{}) v) uq)
                                         r-v]))
                                    [ds uq r-p]))))
                            [datoms used-uniq r]
                            ref-attrs)]
                      (recur (rest rem) r-next d2 u2)))))]
          [{:schema schema :datoms ds2} r2]))
      :in-domain? valid-db?
      :shrink
      (fn [db]
        ;; Shrink by removing one datom OR one whole entity (keeps :required? entities valid!)
        (let [ds (safe-sort-datoms (:datoms db))
              drop-one (mapv (fn [d] (assoc db :datoms (disj (:datoms db) d))) ds)
              eids (vec (sort (set (map first ds))))
              drop-ent (mapv (fn [eid]
                               (assoc db :datoms (set (remove #(= (first %) eid) (:datoms db)))))
                             eids)]
          (filterv valid-db? (into drop-ent drop-one))))})))

;; ── Production Datom Verification Verbs ─────────────────────────────────────

(defn tx-preserves?
  "Verify that transaction function `(tx-fn db arg) -> next-db` preserves BOTH
   schema validity (`valid-db?`) AND `(invariant-fn db) -> bool` on every
   schema-valid DB that initially satisfies `invariant-fn`.
   Refuses vacuous pass when 0 initial DBs satisfied `invariant-fn`!"
  [{:keys [schema arg-gen tx-fn invariant-fn]} opts]
  (let [db-gen   (gen-db schema opts)
        pair-gen (if arg-gen (model/gen-tuple [db-gen arg-gen]) (model/gen-tuple [db-gen (model/gen-const nil)]))
        tested   (atom 0)
        prop     (fn [[db arg]]
                   (if-not (invariant-fn db)
                     true
                     (do
                       (swap! tested inc)
                       (let [db2 (tx-fn db arg)]
                         (and (valid-db? db2) (boolean (invariant-fn db2)))))))
        res      (model/forall pair-gen prop opts)]
    (cond
      (= :refuted (:modality res))
      (let [[min-db min-arg] (:shrunk res)]
        (assoc res
               :engine :datom-tx-preserves
               :valid-initial-tested @tested
               :minimal-db min-db
               :minimal-tx (datoms->tx min-db)
               :arg min-arg))

      (= @tested 0)
      {:modality :unknown
       :engine   :datom-tx-preserves
       :reason   :vacuous-no-valid-initial-db
       :valid-initial-tested 0
       :why      "0 generated DBs satisfied invariant-fn (refused vacuous pass)"}

      :else
      (assoc res :engine :datom-tx-preserves :valid-initial-tested @tested))))

(defn reads-sound?
  "Verify that a view/projection's declared `declared-reads` attribute set
   covers EVERY attribute that can change `(view-fn db)`.
   Tests BOTH `:db/add` (with trial-varied values) and `:db/retract` mutations
   outside `declared-reads`, and refuses vacuous passes with 0 effective mutations."
  [{:keys [schema declared-reads view-fn]} opts]
  (let [other-attrs (vec (remove #(contains? declared-reads %) (sort (keys schema))))]
    (if (empty? other-attrs)
      {:modality :proven
       :engine   :datom-reads-sound
       :why      "declared :reads already covers every attribute in schema"}
      (let [db-gen   (gen-db schema opts)
            attr-g   (model/gen-elements other-attrs)
            op-g     (model/gen-elements [:add :retract])
            eid-g    (model/gen-int 1 (or (:max-entities opts) 5))
            salt-g   (model/gen-int 1 100000)
            pair-g   (model/gen-tuple [db-gen attr-g op-g eid-g salt-g])
            mutated  (atom 0)
            prop     (fn [[db attr op eid salt]]
                       (let [aspec (get schema attr)
                             db2
                             (case op
                               :retract
                               (apply-tx db [[:db/retract eid attr]])

                               :add
                               (let [eids (vec (sort (conj (set (map first (:datoms db))) eid)))
                                     vg   (val-gen-for aspec eids eid)]
                                 (if-not vg
                                   db
                                   (let [[new-v _] ((:sample vg) (model/make-rng salt))]
                                     (apply-tx db [[:db/add eid attr new-v]])))))]
                         (if (or (= db db2) (not (valid-db? db2)))
                           true
                           (do
                             (swap! mutated inc)
                             (= (view-fn db) (view-fn db2))))))
            res      (model/forall pair-g prop opts)]
        (cond
          (= :refuted (:modality res))
          (let [[min-db leaked-attr op eid _] (:shrunk res)]
            (assoc res
                   :engine :datom-reads-sound
                   :undeclared-attr leaked-attr
                   :mutation-op op
                   :eid eid
                   :effective-mutations @mutated
                   :minimal-db min-db))

          (= @mutated 0)
          {:modality :unknown
           :engine   :datom-reads-sound
           :reason   :vacuous-no-effective-mutation
           :effective-mutations 0
           :why      "0 valid mutations outside :reads were generated (refused vacuous pass)"}

          :else
          (assoc res :engine :datom-reads-sound :effective-mutations @mutated))))))

(defn query-equiv?
  "Verify that `(q1-fn db)` and `(q2-fn db)` agree on every schema-valid DB."
  [{:keys [schema q1-fn q2-fn]} opts]
  (let [db-gen (gen-db schema opts)
        res    (model/forall db-gen (fn [db] (= (q1-fn db) (q2-fn db))) opts)]
    (if (= :refuted (:modality res))
      (let [min-db (:shrunk res)]
        (assoc res
               :engine :datom-query-equiv
               :minimal-db min-db
               :minimal-tx (datoms->tx min-db)
               :q1-result (q1-fn min-db)
               :q2-result (q2-fn min-db)))
      (assoc res :engine :datom-query-equiv))))
