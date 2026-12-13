(ns datom.live
  "Materialize ordinary stored triples from trusted transaction reports.
   Re-evaluate only bindings reached by an edit. The caller owns the
   immutable view and can discard it at any time."
  (:require [datom :as d] [datom.db :as db] [datom.store :as store] [datom.query.parse :as parse]
            [datom.query.agg :as agg] [datom.query.engine :as engine]
            [datom.query.plan :as planner] [datom.query.relation :as rel]))

(defn- check [condition reason]
  (when-not condition (throw (ex-info "Cannot maintain query" {:reason reason}))))

(defn- variables [pattern] (set (filter parse/variable? pattern)))

(defn- compile-query [query]
  (let [{:keys [where find with in] :as q} (parse/parse query)
        negative (filterv #(and (vector? %) (= :not (first %))) where)
        positive (filterv #(not (some #{%} negative)) where)
        excluded (mapv second negative)
        patterns (into positive excluded)
        attrs (set (map second patterns))
        vars (set (mapcat variables positive))]
    (check (and (= in '[$]) (seq positive) (seq find) (empty? (parse/validate q))
                (every? #(= 2 (count %)) negative)
                (every? #(and (vector? %) (= 3 (count %)) (keyword? (second %))
                              (or (int? (first %)) (parse/variable? (first %)))) patterns)
                (every? vars (mapcat variables excluded))
                (every? #(or (vars %) (and (agg/aggregate-form? %) (= 2 (count %))
                                           (not= 'distinct (first %)) (vars (second %)))) find)
                (every? vars with)) :unsupported-query)
    {:patterns positive :excluded excluded :attrs attrs :find find :with with
     :group (agg/grouping-variables find) :aggregate? (agg/has-aggregates? find)}))

(defn- sample [db pattern]
  (let [a (second pattern) page (d/attribute-page db a nil 128)
        facts (:datoms page)
        hits (count (filter #(some? (engine/unify-pattern {} pattern %)) facts))]
    {:pattern pattern :sample (count facts) :matched hits :more? (:more? page)
     :cost (if (:more? page) (+ 1 hits) hits)}))

(defn- order [samples bound]
  (loop [remaining samples known bound out []]
    (if (empty? remaining) out
      (let [cost (fn [s]
                   (let [[e _ v] (:pattern s)]
                     [(cond (or (int? e) (contains? known e)) 0
                            (contains? known v) 1 :else 2)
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
          steps (order samples #{})]
      (assoc plan :strategy :indexed-delta :samples samples :order steps
             :first-index (first (planner/index-for (db/schema-of db) {} (first steps)))))))

(defn- bindings [db plan seeds]
  (reduce
    (fn [out seed]
      (let [steps (if (empty? seed) (:order plan) (order (:samples plan) (set (keys seed))))
            rows (reduce (fn [bs pattern]
                           (mapcat #(engine/eval-pattern db % pattern) bs)) [seed] steps)]
        (into out (filter (fn [b] (every? #(empty? (engine/eval-pattern db b %))
                                          (:excluded plan))) rows))))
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
             :basis tx :view (db/view-key db-after) :seeds (count seeds)))))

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
      (assoc view :added #{} :removed #{} :visited 0 :seeds 0)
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
                        :live/checkpoint (select-keys view [:query :basis :groups :rows])}])
    (store/sync! (:store conn))
    :saved))

(defn restore [db key query]
  (let [saved (:live/checkpoint (d/entity db [:live/key key]))]
    (check (= query (:query saved)) :wrong-query)
    (let [before (d/as-of db (:basis saved))]
      (catch-up (assoc saved :view (db/view-key before) :plan (explain before query)) db))))

(defn subscribe!
  "Use a dedicated consumer process and one connection. Call d/unlisten!
   on that process when done. Notifications are hints, never database input."
  [conn query]
  (d/listen! conn)
  (try (materialize (d/db conn) query)
       (catch e (d/unlisten! conn) (throw e))))

(defn next!
  "Coalesce pending writes by pulling the latest basis. Timeout also checks
   the basis, so a missed notification cannot silently lose an edit."
  [conn view timeout-ms]
  (receive
    [:datom/tx _basis _facts] (catch-up view (d/db conn))
    (after timeout-ms (catch-up view (d/db conn)))))
