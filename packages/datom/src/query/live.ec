(ns datom.query.live
  "Materialize ordinary stored triples from trusted transaction reports.
   Re-evaluate only bindings reached by an edit. The caller owns the
   immutable view and can discard it at any time."
  (:require [datom :as d] [datom.db :as db] [datom.store :as store] [compiler.datalog.parse :as parse]
            [compiler.datalog.agg :as agg] [datom.query.engine :as engine]
            [datom.query.plan :as planner] [compiler.datalog.relation :as rel]))

(defn- check [condition reason]
  (when-not condition (throw (ex-info "Cannot maintain query" {:reason reason}))))

(defn- variables [pattern] (set (filter parse/variable? pattern)))

(def ^:private comparisons {'= = 'not= not= '< < '<= <= '> > '>= >=})

(defn- compile-query [query]
  (let [{:keys [where find with in] :as q} (parse/parse query)
        negative (filterv #(and (vector? %) (= :not (first %))) where)
        filters (filterv parse/predicate-clause? where)
        positive (filterv #(not (or (parse/predicate-clause? %) (some #{%} negative))) where)
        excluded (mapv second negative)
        patterns (into positive excluded)
        attrs (set (map second patterns))
        vars (set (mapcat variables positive))]
    (check (and (= in '[$]) (seq positive) (seq find) (empty? (parse/validate q))
                (every? (fn [p]
                          (and (= 1 (count p)) (= 3 (count (first p)))
                               (contains? comparisons (first (first p)))
                               (not-any? list? (rest (first p)))
                               (every? vars (parse/all-variables p)))) filters)
                (every? #(= 2 (count %)) negative)
                (every? #(and (vector? %) (= 3 (count %)) (keyword? (second %))
                              (or (int? (first %)) (parse/variable? (first %)))) patterns)
                (every? vars (mapcat variables excluded))
                (every? #(or (vars %) (and (agg/aggregate-form? %) (= 2 (count %))
                                           (not= 'distinct (first %)) (vars (second %)))) find)
                (every? vars with)) :unsupported-query)
    {:patterns positive :filters filters :excluded excluded :attrs attrs :find find :with with
     :group (agg/grouping-variables find) :aggregate? (agg/has-aggregates? find)}))

(defn- sample [db pattern]
  (let [a (second pattern) page (d/attribute-page db a nil 128)
        facts (:datoms page)
        hits (count (filter #(some? (engine/unify-pattern {} pattern %)) facts))]
    {:pattern pattern :sample (count facts) :matched hits :more? (:more? page)
     :cost (if (:more? page) (+ 1 hits) hits)}))

(defn- access-path [schema known pattern]
  ;; index-for needs only the presence of bindings for literal attributes.
  (first (planner/index-for schema (zipmap known (mapv (fn [_] 1) known)) pattern)))

(defn- order [schema samples bound]
  (loop [remaining samples known bound out []]
    (if (empty? remaining) out
      (let [cost (fn [s]
                   (let [p (:pattern s) index (access-path schema known p)]
                     [(case index :eavt 0 :avet 1 2)
                      (if (or (empty? known) (some known (variables p))) 0 1)
                      (:cost s)]))
            best (first (sort-by cost remaining))
            p (:pattern best)]
        (recur (filterv #(not= p (:pattern %)) remaining)
               (into known (variables p)) (conj out p))))))

(defn explain [db query]
  (let [plan (compile-query query)
        stamp (rel/stored-attributes-stamp (:attrs plan))]
    (check (and stamp (nil? (:since-t db)) (= :current (:filter-mode db)) (nil? (:valid-at db))
                (nil? (:valid-between db))) :unsupported-view)
    (let [samples (mapv #(sample db %) (:patterns plan))
          steps (order (db/schema-of db) samples #{})
          paths (reduce (fn [[indexes known] p]
                          [(conj indexes (access-path (db/schema-of db) known p))
                           (into known (variables p))]) [[] #{}] steps)]
      (assoc plan :strategy :indexed-delta :samples samples :order steps
             :indexes (first paths) :first-index (first (first paths))))))

(defn- bindings [db plan seeds]
  (reduce
    (fn [out seed]
      (let [steps (if (empty? seed) (:order plan) (order (db/schema-of db) (:samples plan) (set (keys seed))))
            rows (reduce (fn [bs pattern]
                           (mapcat #(engine/eval-pattern db % pattern) bs)) [seed] steps)]
        (into out
          (filter (fn [b]
                    (and (every? #(seq (engine/eval-predicate b % (fn [op] (get comparisons op))))
                                 (:filters plan))
                         (every? #(empty? (engine/eval-pattern db b %)) (:excluded plan))))
                  rows))))
    #{} seeds))

(defn- groups [plan rows]
  (reduce (fn [m b]
            (let [k (mapv #(get b %) (:group plan))]
              (assoc m k (conj (get m k #{}) b)))) {} rows))

(defn- answer [plan k bs]
  (when (seq bs)
    (if (:aggregate? plan) (first (agg/aggregate (:find plan) (vec bs) (:with plan))) k)))

(defn- change [view before after]
  (let [plan (:plan view) lost (groups plan before) gained (groups plan after)]
    (reduce
      (fn [v k]
        (let [old (get (:groups v) k #{})
              updated (into (reduce disj old (get lost k #{})) (get gained k #{}))
              a (answer plan k old) b (answer plan k updated)
              gs (if (seq updated) (assoc (:groups v) k updated) (dissoc (:groups v) k))]
          (cond-> (assoc v :groups gs)
            (and a (not= a b)) (update :removed conj a)
            (and a (not= a b)) (update :rows disj a)
            (and b (not= a b)) (update :added conj b)
            (and b (not= a b)) (update :rows conj b))))
      (assoc view :added #{} :removed #{} :visited (+ (count before) (count after)))
      (into (set (keys lost)) (keys gained)))))

(defn materialize [db query]
  (let [plan (explain db query)]
    (change {:query query :plan plan :basis (d/basis-t db) :view (db/view-key db)
             :groups {} :rows #{}} #{} (bindings db plan [{}]))))

(defn advance
  "Apply exactly one trusted report from the same connection. A missed
   transaction requires rebuilding from the latest authorized snapshot."
  [view report]
  (let [{:keys [db-before db-after tx-datoms tx]} report
        plan (:plan view)]
    (check (and (= (:view view) (db/view-key db-before))
                (= tx (d/basis-t db-after)) (> tx (:basis view))
                (= (db/schema-of db-before) (db/schema-of db-after))
                (rel/stored-attributes-stamp (:attrs plan))) :rebuild-required)
    (let [patterns (concat (:patterns plan) (:excluded plan))
          seeds (set (for [fact tx-datoms pattern patterns
                           :when (= (second fact) (second pattern))
                           :let [b (engine/unify-pattern {} pattern fact)] :when (some? b)] b))]
      (assoc (change view (bindings db-before plan seeds) (bindings db-after plan seeds))
             :previous (:basis view) :basis tx :view (db/view-key db-after) :seeds (count seeds)))))

(defn verify! [view db]
  (check (and (= (:view view) (db/view-key db)) (= (:rows view) (d/q (:query view) db)))
         :answer-mismatch)
  true)

(defn catch-up
  "Pull commits up to one immutable snapshot, including missed retractions.
   Requires retained history. For a hot stream prefer advance with the report."
  [view db]
  (let [basis (:basis view) t (d/basis-t db) before (d/as-of db basis)]
    (check (and (<= basis t) (= (:view view) (db/view-key before))) :rebuild-required)
    (if (= basis t)
      (assoc view :previous basis :added #{} :removed #{} :visited 0 :seeds 0)
      (let [history (d/history (d/since db basis))
            changes (mapcat (fn [a] (filter #(> (nth % 3) basis) (d/datoms history :aevt a)))
                            (get-in view [:plan :attrs]))]
        (advance view {:db-before before :db-after db :tx t :tx-datoms changes})))))

(def schema
  [{:db/ident :live/key :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :live/checkpoint :db/valueType :db.type/term}])

(defn save!
  "Save a small private materialization alongside its source. The database
   must include live/schema. Checkpoints contain full bindings."
  [conn key view]
  (let [db (d/db conn)]
    (check (store/durable? (:store conn)) :durable-store-required)
    (check (and (= (:view view) (db/view-key db))
                (not-any? #{:live/key :live/checkpoint} (get-in view [:plan :attrs]))) :stale-view)
    (d/transact! conn [{:db/id -1 :live/key key
                        :live/checkpoint (assoc (select-keys view [:query :basis :groups :rows])
                                                :schema (db/schema-of db))}])
    (store/sync! (:store conn))
    :saved))

(defn restore [db key query]
  (let [saved (:live/checkpoint (d/entity db [:live/key key]))]
    (check (= query (:query saved)) :wrong-query)
    (check (= (:schema saved) (db/schema-of db)) :rebuild-required)
    (let [before (d/as-of db (:basis saved))]
      (catch-up (assoc (dissoc saved :schema) :view (db/view-key before) :plan (explain before query)) db))))

(defn subscribe!
  "Use a dedicated consumer process and one connection. Call d/unlisten!
   on that process when done. Notifications are hints, never database input."
  [conn query]
  (d/listen! conn {:payload :basis :attrs (:attrs (compile-query query))})
  (try (materialize (d/db conn) query)
       (catch e (d/unlisten! conn) (throw e))))

(defn next!
  "Coalesce pending writes by pulling the latest basis. Timeout also checks
   the basis, so a missed notification cannot silently lose an edit."
  [conn view timeout-ms]
  (receive
    [:datom/changed _basis _attrs] (catch-up view (d/db conn))
    (after timeout-ms (catch-up view (d/db conn)))))

(defn reader
  "A bounded per-connection cache of live queries, owned by one reader.
   Supply a minimum basis to refuse a lagging local snapshot. Drop the
   reader when the connection closes or history is physically excised."
  [conn capacity]
  (check (and (int? capacity) (<= 1 capacity 256)) :invalid-capacity)
  (let [entries (atom {}) owner (ec.system.process/self)]
    (fn [query minimum]
      (check (= owner (ec.system.process/self)) :wrong-owner)
      (let [db (d/db conn) t (d/basis-t db) cached (get @entries query)
            old (:view cached)]
        (check (and (int? minimum) (<= minimum t)) :lagging)
        (let [reuse? (and old (= (:view old) (db/view-key (d/as-of db (:basis old))))
                          (rel/stored-attributes-stamp (get-in old [:plan :attrs])))
              v (if reuse? (catch-up old db) (materialize db query))
              method (cond (not reuse?) :build (zero? (:seeds v)) :reuse :else :delta)
              entry {:view v :access (ec.core.time/monotonic-time :microsecond)}]
          (when (and (nil? cached) (>= (count @entries) capacity))
            (swap! entries dissoc (first (first (sort-by #(get-in % [1 :access]) @entries)))))
          (swap! entries assoc query entry)
          (assoc (select-keys v [:basis :rows :visited]) :method method))))))
