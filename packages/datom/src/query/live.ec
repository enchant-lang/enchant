(ns datom.query.live
  "Materialize ordinary stored triples from trusted transaction reports.
   Re-evaluate only bindings reached by an edit. The caller owns the
   immutable view and can discard it at any time."
  (:require [datom :as d] [datom.db :as db] [datom.store :as store] [compiler.datalog.parse :as parse]
            [datom.change.recent :as recent] [datom.query.rollup :as rollup]
            [datom.index :as idx] [datom.schema :as schema] [datom.schema.basis :as basis]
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

(defn- count-product? [database {:keys [patterns filters excluded find with]}]
  ;; :with must retain both independent entity ids through deduplication.
  (let [[[x a k] [y b v]] patterns expr (first find) schema (db/schema-of database)]
    (and (= 2 (count patterns)) (empty? filters) (empty? excluded)
         (parse/variable? x) (parse/variable? y) (not= x y)
         (int? k) (int? v)
         (= 1 (count find)) (agg/aggregate-form? expr) (= 'count (first expr))
         (= 1 (count with)) (= #{x y} (set [(second expr) (first with)]))
         (every? #(and (schema/indexed? schema %) (= :db.type/long (schema/value-type schema %))) [a b])
         (store/ordered-page-capable? (db/store-of database)))))

(defn- scan-factor [database [_ attr value]]
  ;; AVET groups every version of one entity together. Carry only
  ;; its latest visible assertion across physical page boundaries.
  (let [lo (idx/key-prefix :avet attr value) hi (idx/prefix-end lo)
        t (db/basis-t database) s (db/store-of database)
        ;; Same hot-loop field access as db/filter-datoms. The layout
        ;; is [entity attribute value transaction asserted?].
        step (fn [acc fact]
               (let [[total prior] acc]
                 (cond
                   (> (get fact 3) t) acc
                   (not= (get prior 0) (get fact 0))
                   [(if (get prior 4) (inc total) total) fact]
                   (or (> (get fact 3) (get prior 3))
                       (and (= (get fact 3) (get prior 3)) (not (get fact 4))))
                   [total fact]
                   :else acc)))]
    (loop [after nil acc [0 nil] seen 0 pages 0]
      (let [page (store/ordered-page s lo after hi 128 :asc 131072)
            facts (:datoms page) cursor (:last page)]
        (check (and (not (:refused page)) (vector? facts)
                    (or (:end? page) (and (seq facts) cursor (not= after cursor)))) :incomplete-page)
        (let [[n tail :as next] (reduce step acc facts)
              visited (+ seen (count facts))]
          (if (:end? page)
            [(if (idx/-op tail) (inc n) n) visited (inc pages)]
            (recur cursor next visited (inc pages))))))))

(defn product-rows
  "Datalog count rows for two independent cardinalities."
  [[l r]]
  (check (and (int? l) (int? r) (<= 0 l) (<= 0 r)) :count-overflow)
  (if (and (not= r 0) (not= l 0))
    (do (check (<= l (quot 9223372036854775807 r)) :count-overflow)
        #{[(* l r)]})
    #{}))

(defn- product-view [view factors visited pages]
  (let [old (:rows view) rows (product-rows factors)]
    (assoc view :rows rows :factors factors :visited visited :pages pages :probes 0
           :added (if (= old rows) #{} rows) :removed (if (= old rows) #{} old))))

(defn- read-factor [database view pattern side]
  (let [[_ a v] pattern s (db/store-of database)
        old (get (:factors view) side)
        through (when old (basis/write-basis-t-for s a nil))
        prior (:basis view)]
    (if (and through (<= through prior))
      [old 0 0 0]
      (if-let [[n seen probes] (when (and through (<= through (d/basis-t database)))
                                 (recent/recover s (db/schema-of database) a v prior through old))]
        [n seen 0 probes]
        (conj (scan-factor database pattern) 0)))))

(defn- scan-product [database view]
  (let [[x y] (get-in view [:plan :patterns])
        [l nl pl kl] (read-factor database view x 0)
        [r nr pr kr] (if (= (rest x) (rest y)) [l 0 0 0] (read-factor database view y 1))]
    (assoc (product-view view [l r] (+ nl nr) (+ pl pr))
           :probes (+ kl kr) :seeds (+ (if (pos? kl) nl 0) (if (pos? kr) nr 0)))))

(defn- advance-product [view facts]
  ;; Trusted transaction reports contain net facts. Updating both
  ;; factors before multiplying includes the simultaneous dL*dR term.
  (let [[[_ a k] [_ b v]] (get-in view [:plan :patterns])
        step (fn [[l r n] fact]
               (let [w (if (idx/-op fact) 1 -1) attr (idx/-a fact) value (idx/-v fact)
                     left? (and (= attr a) (= value k)) right? (and (= attr b) (= value v))]
                 [(if left? (+ l w) l) (if right? (+ r w) r)
                  (if (or left? right?) (inc n) n)]))
        [l r n] (transduce (filter #(or (= a (idx/-a %)) (= b (idx/-a %))))
                           (completing step) (conj (:factors view) 0) facts)]
    (assoc (product-view view [l r] n 0) :seeds n)))

(defn explain [db query]
  (let [plan (compile-query query)
        stamp (rel/stored-attributes-stamp (:attrs plan))]
    (check (and stamp (nil? (:since-t db)) (= :current (:filter-mode db)) (nil? (:valid-at db))
                (nil? (:valid-between db))) :unsupported-view)
    (if (count-product? db plan)
      (assoc plan :strategy :count-product :indexes [:avet :avet] :first-index :avet)
      (if-let [spec (rollup/match-plan (db/schema-of db) plan)]
        (assoc plan :strategy :reference-rollup :rollup spec :first-index :aevt)
        (let [samples (mapv #(sample db %) (:patterns plan))
              steps (order (db/schema-of db) samples #{})
              paths (reduce (fn [[indexes known] p]
                              [(conj indexes (access-path (db/schema-of db) known p))
                               (into known (variables p))]) [[] #{}] steps)]
          (assoc plan :strategy :indexed-delta :samples samples :order steps
                 :indexes (first paths) :first-index (first (first paths))))))))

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
  (let [plan (explain db query)
        view {:query query :plan plan :basis (d/basis-t db) :view (db/view-key db) :rows #{}}]
    (case (:strategy plan)
      :count-product (scan-product db view)
      :reference-rollup (rollup/build db view)
      (change (assoc view :groups {}) #{} (bindings db plan [{}])))))

(defn- transition [view report entity-seeds]
  (let [{:keys [db-before db-after tx-datoms tx]} report
        plan (:plan view)]
    (check (and (= (:view view) (db/view-key db-before))
                (= tx (d/basis-t db-after)) (> tx (:basis view))
                (= (db/schema-of db-before) (db/schema-of db-after))
                (rel/stored-attributes-stamp (:attrs plan))) :rebuild-required)
    (let [next (case (:strategy plan)
                 :count-product (advance-product view tx-datoms)
                 :reference-rollup (rollup/advance view db-before db-after tx-datoms entity-seeds)
                 (let [patterns (concat (:patterns plan) (:excluded plan))
                       seeds (into entity-seeds (for [fact tx-datoms pattern patterns
                                        :when (= (second fact) (second pattern))
                                        :let [b (engine/unify-pattern {} pattern fact)] :when (some? b)] b))]
                   (assoc (change view (bindings db-before plan seeds) (bindings db-after plan seeds))
                          :entity-seeds (count entity-seeds) :seeds (count seeds))))]
      (assoc next :previous (:basis view) :basis tx :view (db/view-key db-after)))))

(defn advance
  "Apply exactly one trusted report from the same connection. A missed
   transaction requires catch-up against an authorized snapshot."
  [view report]
  (transition view report #{}))

(defn- recovery-inputs [database plan prior t]
  ;; A changed binding must contain a touched entity in at least one
  ;; positive or excluded pattern. Bind every role in a self-join. The
  ;; two snapshots supply all old and new values, even after retraction.
  (let [s (db/store-of database) sch (db/schema-of database)
        by-attr (group-by second (concat (:patterns plan) (:excluded plan)))]
    (reduce (fn [acc a]
              (let [[seeds missing] acc
                    through (basis/write-basis-t-for s a nil)
                    roles (mapv first (get by-attr a))]
                (if (or (and through (<= through prior))
                        ;; An optional exclusion may never have been asserted.
                        ;; Check retained history, since a retraction matters.
                        (and (nil? through) (= :reference-rollup (:strategy plan))
                             (let [page (d/attribute-page (d/history database) a nil 1)]
                               (and (false? (:more? page)) (empty? (:datoms page))))))
                  acc
                  (if-let [ids (when (and through (<= through t) (every? parse/variable? roles))
                                 (recent/entities s sch a prior through))]
                    [(into seeds (for [role roles e ids] {role e})) missing]
                    [seeds (conj missing a)]))))
            [#{} []] (:attrs plan))))

(defn verify!
  "Cross-check against an ordinary query on a small fixture. The reference
   query may enumerate every pair even when the live plan uses two counts."
  [view db]
  (check (and (= (:view view) (db/view-key db)) (= (:rows view) (d/q (:query view) db)))
         :answer-mismatch)
  true)

(defn catch-up
  "Pull commits up to one immutable snapshot, including missed retractions.
   Count products probe recent edits or rescan changed sides. Requires retained
   history. For a hot stream prefer advance with the report."
  [view db]
  (let [basis (:basis view) t (d/basis-t db) before (d/as-of db basis)]
    (check (and (<= basis t) (= (:view view) (db/view-key before))) :rebuild-required)
    (cond
      (= basis t) (assoc view :previous basis :added #{} :removed #{} :visited 0 :seeds 0
                         :entity-seeds 0 :pages 0 :probes 0 :job-reads 0 :owner-reads 0 :regrouped? false)
      (= :count-product (get-in view [:plan :strategy]))
      (do
        (check (rel/stored-attributes-stamp (get-in view [:plan :attrs])) :rebuild-required)
        (assoc (scan-product db view) :previous basis :basis t :view (db/view-key db)))
      :else
      (let [[seeds missing] (recovery-inputs db (:plan view) basis t)]
        (if (and (= :reference-rollup (get-in view [:plan :strategy])) (seq missing))
          (do
            (check (and (= (db/schema-of before) (db/schema-of db))
                        (rel/stored-attributes-stamp (get-in view [:plan :attrs]))) :rebuild-required)
            (assoc (if (= missing [(get-in view [:plan :rollup :label])])
                     (rollup/regroup view before db seeds)
                     (rollup/build db view))
                   :previous basis :basis t :view (db/view-key db)))
          (let [history (d/history (d/since db basis))
                changes (mapcat (fn [a] (filter #(> (nth % 3) basis) (d/datoms history :aevt a)))
                                missing)]
            (transition view {:db-before before :db-after db :tx t :tx-datoms changes} seeds)))))))

(defn resume-product
  "Resume from a trusted [basis left right] for this exact source
   incarnation and query, or build from scratch on nil. Retain history."
  [db query checkpoint]
  (let [plan (explain db query)
        t (d/basis-t db)
        initial {:plan plan :query query :basis t :view (db/view-key db) :rows #{}}]
    (check (= :count-product (:strategy plan)) :unsupported-query)
    (if (nil? checkpoint)
      (scan-product db initial)
      (let [[prior l r] checkpoint]
        (check (and (vector? checkpoint) (= 3 (count checkpoint))
                    (int? prior) (<= 1 prior t)) :rebuild-required)
        (catch-up (assoc initial :basis prior :view (db/view-key (d/as-of db prior))
                         :rows (product-rows [l r]) :factors [l r]) db)))))

(def schema
  [{:db/ident :live/key :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :live/checkpoint :db/valueType :db.type/term}])

(defn save!
  "Save a small private materialization alongside its source. The database
   must include live/schema. Count products retain just two cardinalities
   instead of binding groups. Reference rollups keep owner and group totals."
  [conn key view]
  (let [db (d/db conn)]
    (check (store/durable? (:store conn)) :durable-store-required)
    (check (and (= (:view view) (db/view-key db))
                (not-any? #{:live/key :live/checkpoint} (get-in view [:plan :attrs]))) :stale-view)
    ;; Older readers already rebuild when a generic query has factored
    ;; state. Never let them apply a partial delta to absent binding groups.
    (let [saved (select-keys view [:query :basis :groups :rows :factors])
          state (if-let [r (:rollup view)]
                  (assoc saved :factors (assoc r :format :reference-rollup/v1)) saved)]
      (d/transact! conn [{:db/id -1 :live/key key
                          :live/checkpoint (assoc state :schema (db/schema-of db))}]))
    (store/sync! (:store conn))
    :saved))

(defn restore [db key query]
  (let [saved (:live/checkpoint (d/entity db [:live/key key]))]
    (check (= query (:query saved)) :wrong-query)
    (check (= (:schema saved) (db/schema-of db)) :rebuild-required)
    (let [before (d/as-of db (:basis saved)) plan (explain before query)
          f (:factors saved)
          state (case (:strategy plan)
                  :count-product (when (and (vector? f) (= 2 (count f))) saved)
                  :reference-rollup
                  (when (and (= :reference-rollup/v1 (:format f))
                             (map? (:owners f)) (map? (:totals f)))
                    (assoc (dissoc saved :factors) :rollup (dissoc f :format)))
                  (when (and (nil? f) (map? (:groups saved))) saved))]
      (if state
        (catch-up (assoc (dissoc state :schema) :view (db/view-key before) :plan plan) db)
        (materialize db query)))))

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
              method (cond (not reuse?) :build (pos? (get v :pages 0)) :rescan
                           (:regrouped? v) :regroup (zero? (:seeds v)) :reuse :else :delta)
              entry {:view v :access (ec.core.time/monotonic-time :microsecond)}]
          (when (and (nil? cached) (>= (count @entries) capacity))
            (swap! entries dissoc (first (first (sort-by #(get-in % [1 :access]) @entries)))))
          (swap! entries assoc query entry)
          (assoc (select-keys v [:basis :rows :visited]) :method method))))))
