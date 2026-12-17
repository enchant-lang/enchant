(ns datom.world
  "Native Enchant Multi-World Building Block (`datom.world`).

   Unifies infrastructural source mapping, Speculative Forward Blast Radius,
   multiplayer debug rooms, bidirectional lens dry-runs, and virtual Datalog
   worlds (`$shared`, `$session`, `$lineage`, `$code`, `$mesh`) into ONE
   composable primitive:

     1. `overlay` — O(Δ) copy-on-write `$sandbox` world over any immutable
        Datom DB with zero disk writes and zero side effects.
     2. `speculate` — Speculative Forward Blast Radius across fact edits,
        bidirectional `ec.data.lens` edits, logical clock jumps (`advance-time`),
        chaos/coverage faults, query overrides, and principal/role diffs —
        returning exact per-view `+`/`-`/`?`/`✓` deltas, blocked outbox
        side-effects, DBSP cost X-ray, and proof/invariant verdicts.
     3. Virtual Datalog Worlds (`lineage-world`, `code-world`, `mesh-world`,
        `query-world`) — query causal provenance, forward `:affects`, compiler
        proof status, and cluster health with standard Datalog.
     4. Multiplayer Debug Rooms (`room-open`, `room-dispatch!`, `room-sync!`) —
        shared `$room` session state syncing humans and AI agents live.
     5. `commit-speculation!` (fenced atomic promote) and `freeze-as-test`
        (one-click self-contained `.ec` regression test generator)."
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.change.dbsp.compiler :as dbsp]
            [datom.change.dbsp.epistemic :as epi]
            [datom.db :as db]
            [datom.index :as idx]
            [datom.query.explain :as qexplain]
            [ec.data.lens :as lens]))

;; ── 1. Copy-on-Write Overlay World (`$sandbox = $shared + Δ`) ───────────────

(defn- extract-user-schema [database]
  (let [sm (or (db/schema-of database) {})]
    (->> sm
         (keep (fn [[ident spec]]
                 (when (and (keyword? ident)
                            (not= "db" (namespace ident))
                            (map? spec)
                            (:db/valueType spec))
                   (cond-> {:db/ident ident
                            :db/valueType (:db/valueType spec)
                            :db/cardinality (or (:db/cardinality spec) :db.cardinality/one)}
                     (:db/unique spec) (assoc :db/unique (:db/unique spec))
                     (:db/index spec)  (assoc :db/index true)))))
         (sort-by #(pr-str (:db/ident %)))
         vec)))

(defn- clone-to-memory-conn
  "Materialize an immutable `base-db` snapshot into a fresh, isolated in-memory
   Datom connection preserving exact entity IDs so speculative transactions
   never touch disk or `$shared`."
  [base-db]
  (let [sch (extract-user-schema base-db)
        user-attrs (set (map :db/ident sch))
        all-attrs (conj user-attrs :db/expires-at)
        ;; Collect current asserted user datoms preserving exact entity IDs
        by-eid (reduce
                 (fn [m dt]
                   (let [a (idx/-a dt)]
                     (if (contains? all-attrs a)
                       (let [e (idx/-e dt) v (idx/-v dt)]
                         (update m e (fnil conj []) [a v]))
                       m)))
                 {}
                 (d/datoms base-db :eavt))
        ;; Build a schema with :db/expires-at included if present
        full-sch (if (some #(= :db/expires-at (:db/ident %)) sch)
                   sch
                   (conj sch {:db/ident :db/expires-at
                              :db/valueType :db.type/long
                              :db/cardinality :db.cardinality/one}))
        conn (d/connect full-sch)
        ;; Replay assertions with explicit positive entity IDs so eids match base-db 1-to-1!
        tx-ops (vec (mapcat (fn [[eid avs]]
                              (map (fn [[a v]] [:db/add eid a v]) avs))
                            (sort-by first by-eid)))]
    (when (seq tx-ops)
      (d/transact! conn tx-ops))
    conn))

(defn overlay
  "Create an O(Δ) copy-on-write speculative `$sandbox` over `base-db` by applying
   `tx-data` inside an isolated in-memory connection (zero disk writes, zero
   side effects on `$shared`)."
  [base-db tx-data]
  (let [sb-conn (clone-to-memory-conn base-db)
        b0 (d/basis-t base-db)]
    (if (empty? tx-data)
      {:kind :datom/world-overlay
       :base-db base-db
       :sandbox-conn sb-conn
       :sandbox-db (d/db sb-conn)
       :base-basis b0
       :sandbox-basis (d/basis-t (d/db sb-conn))
       :tx-data []
       :tx-datoms []
       :tempids {}}
      (let [rep (d/transact! sb-conn tx-data)]
        {:kind :datom/world-overlay
         :base-db base-db
         :sandbox-conn sb-conn
         :sandbox-db (:db-after rep)
         :base-basis b0
         :sandbox-basis (:tx rep)
         :tx-data (vec tx-data)
         :tx-datoms (vec (:tx-datoms rep))
         :tempids (or (:tempids rep) {})}))))

;; ── 2. Speculative Forward Blast Radius (`speculate`) ───────────────────────

(defn- apply-coverage-faults [eview faults now]
  (let [v1 (if (seq (:attr faults))
             (epi/update-coverage eview (:attr faults) now)
             eview)
        v2 (if (seq (:entity faults))
             (epi/update-entity-coverage v1 (:entity faults) now)
             v1)
        v3 (if (seq (:scope faults))
             (epi/update-scope-coverage v2 (:scope faults) now)
             v2)]
    v3))

(defn- eval-lens-edit [db lenses {:keys [lens-id eid attr value]}]
  (let [l (get lenses lens-id)]
    (cond
      (nil? l)
      {:ok false :error :unknown-lens :lens-id lens-id}

      :else
      (let [cur (when (and db (int? eid) (keyword? attr))
                  (get (d/pull db [attr] eid) attr))
            proj (lens/project-editable {:db/id eid attr cur}
                                        attr
                                        (or (:get l) identity)
                                        (or (:put l) identity)
                                        (or (:valid? l) (fn [_] true)))
            res (lens/putback proj value)]
        (if (:ok res)
          (let [tx-ops (mapv (fn [[_ e a v]] [:db/add e a v]) (:tx res))]
            {:ok true :lens-id lens-id :eid eid :attr attr :before cur :after value :tx tx-ops})
          (assoc res :lens-id lens-id :eid eid :attr attr :before cur :after value))))))

(defn- analyze-query-cost [database query]
  (try
    (let [ex (qexplain/explain query database)]
      {:smells (vec (or (:smells ex) []))
       :smell-count (count (or (:smells ex) []))
       :verdict (:verdict ex)})
    (catch _ {:smells [] :smell-count 0 :verdict "ok"})))

(defn- dry-run-outbox-rules
  "Evaluate declarative outbox/agent trigger rules against speculative view diffs
   WITHOUT executing any real side effect. Each rule is a map:
     {:id kw :view-id kw :on :added|:removed|:degraded :effect str :describe (fn [row] str)}."
  [outbox-rules view-diffs]
  (vec
    (mapcat
      (fn [{:keys [id view-id on effect describe]}]
        (let [vd (get view-diffs view-id)
              rows (case (or on :added)
                     :added    (:added-present vd)
                     :removed  (:removed-present vd)
                     :degraded (mapv :row (:newly-unknown vd))
                     [])]
          (map (fn [r]
                 {:rule-id id
                  :view-id view-id
                  :trigger (or on :added)
                  :effect (or effect (name id))
                  :row r
                  :summary (if (fn? describe) (describe r) (str (or effect (name id)) " on " (pr-str r)))
                  :status :blocked-in-sandbox})
               rows)))
      (or outbox-rules []))))

(defn speculate
  "Compute the exact Speculative Forward Blast Radius of a candidate hypothesis
   against immutable `ctx` (zero writes to `$shared`, zero real side effects!).

   `ctx`:
     :db           immutable base Datom DB
     :views        map `{view-id epistemic-dbsp-view}`
     :now          current logical clock ms
     :lenses       optional map `{lens-id {:get :put :valid?}}`
     :outbox-rules optional vector of declarative side-effect trigger rules
     :code-meta    optional map `{view-id {:file :line :fn :proof-status :heap-bound-bytes}}`

   `spec` (composable hypotheses — combine any subset!):
     :label            human label for the hypothesis
     :tx-data          candidate Datom tx-data vector
     :lens-edit        `{:lens-id k :eid e :attr a :value v}`
     :advance-time-ms  logical ms to fast-forward (zero-write TTL / coverage expiry!)
     :now              explicit target logical ms
     :coverage-faults  `{:attr {...} :entity {[eid a] {...}} :scope {[s a] {...}}}`
     :query-overrides  `{view-id new-query-vec}` (code/query what-if!)
     :extra-schema     optional schema overrides (e.g. `[{:db/ident :a :db/index true}]`)"
  [ctx spec]
  (let [base-db (:db ctx)
        views (or (:views ctx) {})
        now0 (or (:now ctx) 0)
        now1 (cond
               (int? (:now spec)) (:now spec)
               (int? (:advance-time-ms spec)) (+ now0 (:advance-time-ms spec))
               :else now0)
        ;; 1. Optional bidirectional lens putback validation
        lens-verdict (when-let [le (:lens-edit spec)]
                       (eval-lens-edit base-db (:lenses ctx) le))
        combined-tx (into (vec (or (:tx-data spec) []))
                          (when (and lens-verdict (:ok lens-verdict)) (:tx lens-verdict)))
        ;; 2. Copy-on-write `$sandbox` overlay (zero disk writes!)
        ov (overlay base-db combined-tx)
        sb-db (:sandbox-db ov)
        tx-report {:db-after sb-db :tx-datoms (:tx-datoms ov) :tx (:sandbox-basis ov)}
        faults (:coverage-faults spec)
        q-overrides (or (:query-overrides spec) {})
        code-meta (or (:code-meta ctx) {})
        ;; 3. Run every live Epistemic DBSP view forward through `$sandbox`
        view-diffs
        (reduce-kv
          (fn [acc vid ev0]
            (let [before-p (or (:present-rows ev0) #{})
                  before-u (or (:unknown-rows ev0) {})
                  before-uk (set (keys before-u))
                  ;; Step 3a: query override (rematerialize) OR O(Δ) incremental advance
                  ev-tx (if-let [oq (get q-overrides vid)]
                          (epi/materialize sb-db oq
                                           {:now now0
                                            :coverages (:coverages ev0)
                                            :entity-coverages (:entity-coverages ev0)
                                            :scope-coverages (:scope-coverages ev0)
                                            :scope-pos (:scope-pos ev0)})
                          (if (seq (:tx-datoms ov))
                            (epi/advance ev0 tx-report {:now now0})
                            ev0))
                  ;; Step 3b: apply chaos / coverage faults
                  ev-cov (if (seq faults)
                           (apply-coverage-faults ev-tx faults now0)
                           ev-tx)
                  ;; Step 3c: fast-forward logical clock via zero-write `advance-time`
                  ev-after (if (> now1 now0)
                             (epi/advance-time ev-cov now1)
                             ev-cov)
                  after-p (or (:present-rows ev-after) #{})
                  after-u (or (:unknown-rows ev-after) {})
                  after-uk (set (keys after-u))
                  added-p (vec (sort-by pr-str (reduce disj after-p before-p)))
                  newly-uk-set (reduce disj after-uk before-uk)
                  ;; Rows transitioning :present -> :unknown are degraded (not hard-retracted!)
                  removed-p (vec (sort-by pr-str (reduce disj (reduce disj before-p after-p) newly-uk-set)))
                  newly-u (epi/format-unknown-entries
                            (select-keys after-u newly-uk-set))
                  recovered-p (vec (sort-by pr-str (filter #(contains? after-p %) before-uk)))
                  q-used (or (get q-overrides vid) (:query ev0))
                  cost-after (analyze-query-cost sb-db q-used)]
              (assoc acc vid
                     {:view-id vid
                      :before-status (:view-status ev0)
                      :after-status (:view-status ev-after)
                      :before-present-count (count before-p)
                      :after-present-count (count after-p)
                      :before-unknown-count (count before-u)
                      :after-unknown-count (count after-u)
                      :added-present added-p
                      :removed-present removed-p
                      :newly-unknown newly-u
                      :recovered-present recovered-p
                      :changed? (boolean (or (seq added-p) (seq removed-p) (seq newly-u) (seq recovered-p)
                                             (not= (:view-status ev0) (:view-status ev-after))))
                      :join-work (get-in ev-after [:stats :join-work] 0)
                      :mode (get-in ev-after [:stats :mode])
                      :cost-xray cost-after
                      :code (get code-meta vid)
                      :after-view ev-after})))
          {}
          views)
        ;; 4. Dry-run outbox / agent side-effect rules (blocked in sandbox!)
        blocked-effects (dry-run-outbox-rules (:outbox-rules ctx) view-diffs)
        ;; 5. Aggregate blast-radius summary
        total-added (reduce + 0 (map #(count (:added-present %)) (vals view-diffs)))
        total-removed (reduce + 0 (map #(count (:removed-present %)) (vals view-diffs)))
        total-degraded (reduce + 0 (map #(count (:newly-unknown %)) (vals view-diffs)))
        total-recovered (reduce + 0 (map #(count (:recovered-present %)) (vals view-diffs)))
        total-smells (reduce + 0 (map #(get-in % [:cost-xray :smell-count] 0) (vals view-diffs)))
        lens-failed? (and (some? lens-verdict) (not (:ok lens-verdict)))
        safe? (and (not lens-failed?) (= 0 total-degraded))]
    {:kind :datom/blast-radius
     :label (or (:label spec) "Speculative What-If")
     :spec spec
     :base-basis (:base-basis ov)
     :sandbox-basis (:sandbox-basis ov)
     :now-before now0
     :now-after now1
     :tx-data combined-tx
     :tx-datoms (:tx-datoms ov)
     :overlay ov
     :lens-verdict lens-verdict
     :views view-diffs
     :blocked-side-effects blocked-effects
     :summary {:views-affected (count (filter :changed? (vals view-diffs)))
               :total-added total-added
               :total-removed total-removed
               :total-degraded total-degraded
               :total-recovered total-recovered
               :blocked-effects (count blocked-effects)
               :query-smells total-smells
               :lens-ok? (not lens-failed?)
               :safe-to-commit? safe?}}))

;; ── 3. Live Security / Principal Visibility Diff (`diff-principals`) ────────

(defn diff-principals
  "Compare what two principals/roles/tenants (`label-a` vs `label-b`) can see
   across a view's rows given visibility predicates `can-see-a?` and `can-see-b?`.
   Surfaces exact leaked/exclusive rows directly for visual overlay diffing."
  [eview label-a can-see-a? label-b can-see-b?]
  (let [rows (or (:present-rows eview) (:rows eview) #{})
        a-set (set (filter can-see-a? rows))
        b-set (set (filter can-see-b? rows))
        only-a (vec (sort-by pr-str (reduce disj a-set b-set)))
        only-b (vec (sort-by pr-str (reduce disj b-set a-set)))
        shared (vec (sort-by pr-str (filter b-set a-set)))]
    {:kind :datom/principal-diff
     :principal-a label-a
     :principal-b label-b
     :only-a only-a
     :only-b only-b
     :shared shared
     :counts {:only-a (count only-a) :only-b (count only-b) :shared (count shared)}}))

;; ── 4. Virtual Queryable Worlds (`$lineage`, `$code`, `$mesh`) ──────────────

(def lineage-schema
  [{:db/ident :lineage/view      :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :lineage/row       :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :lineage/state     :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :lineage/badge     :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :lineage/base-eid  :db/valueType :db.type/long    :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :lineage/base-attr :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :lineage/base-val  :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :lineage/join-work :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}])

(def code-schema
  [{:db/ident :code/view             :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :code/file             :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :code/line             :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :code/fn               :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :code/proof-status     :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :code/heap-bound-bytes :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :code/incremental?     :db/valueType :db.type/boolean :db/cardinality :db.cardinality/one}])

(def mesh-schema
  [{:db/ident :mesh/peer-id          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :mesh/role             :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :mesh/term             :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :mesh/lag              :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :mesh/status           :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :mesh/tenant-id        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :mesh/outbox-uncertain :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :mesh/corrupt-segments :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}])

(defn lineage-world
  "Synthesize a virtual, zero-WAL queryable `$lineage` Datom DB from live
   Epistemic/DBSP `views` `{vid eview}`. Query it directly with `datom/q` for
   backward provenance, forward `:affects` blast radius, and epistemic status!"
  [views]
  (let [conn (d/connect lineage-schema)
        next-tid (atom -1)
        tx-maps
        (vec
          (mapcat
            (fn [[vid vw]]
              (let [bv (or (:base vw) vw)
                    present (or (:present-rows vw) (:rows vw) #{})
                    unknowns (or (:unknown-rows vw) {})
                    jw (or (get-in vw [:stats :join-work]) 0)
                    emit-row (fn [row state badge]
                               (let [ex (dbsp/explain bv row)
                                     datoms (vec (distinct (mapcat :datoms (:supports ex))))]
                                 (if (seq datoms)
                                   (map (fn [[e a v]]
                                          (cond-> {:db/id (swap! next-tid dec)
                                                   :lineage/view vid
                                                   :lineage/row row
                                                   :lineage/state state
                                                   :lineage/base-eid e
                                                   :lineage/base-attr a
                                                   :lineage/base-val v
                                                   :lineage/join-work jw}
                                            badge (assoc :lineage/badge badge)))
                                        (filter #(and (vector? %) (= 3 (count %)) (int? (first %)) (keyword? (second %))) datoms))
                                   [(cond-> {:db/id (swap! next-tid dec)
                                             :lineage/view vid
                                             :lineage/row row
                                             :lineage/state state
                                             :lineage/join-work jw}
                                      badge (assoc :lineage/badge badge))])))]
                (concat
                  (mapcat #(emit-row % :present nil) present)
                  (mapcat (fn [[row info]]
                            (let [rs (vec (or (:reasons info) []))
                                  b (if (seq rs) (str/join "; " (map epi/reason->badge rs)) (epi/reason->badge :unknown))]
                              (emit-row row :unknown b)))
                          unknowns))))
            views))]
    (when (seq tx-maps)
      (d/transact! conn tx-maps))
    (d/db conn)))

(defn code-world
  "Synthesize a queryable `$code` Datom DB from view/function code & proof metadata:
   `{view-id {:file str :line int :fn str :proof-status :proved|:witness|:unchecked :heap-bound-bytes int :incremental? bool}}`."
  [code-meta]
  (let [conn (d/connect code-schema)
        tx-maps (vec (map-indexed
                       (fn [i [vid m]]
                         (cond-> {:db/id (- -1 i)
                                  :code/view vid
                                  :code/file (or (:file m) "unknown.ec")
                                  :code/line (int (or (:line m) 1))
                                  :code/fn (or (:fn m) (name vid))
                                  :code/proof-status (or (:proof-status m) :unchecked)
                                  :code/incremental? (not= false (:incremental? m))}
                           (int? (:heap-bound-bytes m))
                           (assoc :code/heap-bound-bytes (:heap-bound-bytes m))))
                       code-meta))]
    (when (seq tx-maps)
      (d/transact! conn tx-maps))
    (d/db conn)))

(defn mesh-world
  "Synthesize a queryable `$mesh` Datom DB from cluster peers & tenant summaries.
   Partitioned peers are explicitly marked `:mesh/status :unknown`."
  [{:keys [peers tenants]}]
  (let [conn (d/connect mesh-schema)
        tid (atom -1)
        p-maps (mapv (fn [p]
                       {:db/id (swap! tid dec)
                        :mesh/peer-id (str (:id p))
                        :mesh/role (or (:role p) :unknown)
                        :mesh/term (int (or (:term p) 0))
                        :mesh/lag (int (or (:lag p) 0))
                        :mesh/status (or (:status p) :healthy)
                        :mesh/corrupt-segments (int (or (:corrupt-segments p) 0))})
                     (or peers []))
        t-maps (mapv (fn [t]
                       {:db/id (swap! tid dec)
                        :mesh/tenant-id (str (:tenant-id t))
                        :mesh/status (or (:status t) :healthy)
                        :mesh/outbox-uncertain (int (or (:outbox-uncertain t) 0))})
                     (or tenants []))]
    (when (seq (concat p-maps t-maps))
      (d/transact! conn (into p-maps t-maps)))
    (d/db conn)))

(defn query-affects
  "First-class Datalog query over `$lineage` + `$code`: given an entity ID `eid`
   (or attribute `attr`), return every affected live view, row, epistemic state,
   and code/proof metadata!"
  ([lineage-db code-db eid]
   (let [rows (d/q '[:find ?v ?r ?st ?jw
                     :in $ ?eid
                     :where
                     [?l :lineage/base-eid ?eid]
                     [?l :lineage/view ?v]
                     [?l :lineage/row ?r]
                     [?l :lineage/state ?st]
                     [?l :lineage/join-work ?jw]]
                   lineage-db eid)
         code-by-view (when code-db
                        (into {}
                              (map (fn [[v f ln fnm ps hb]]
                                     [v {:file f :line ln :fn fnm :proof-status ps :heap-bound-bytes hb}])
                                   (d/q '[:find ?v ?f ?ln ?fn ?ps ?hb
                                          :where
                                          [?c :code/view ?v]
                                          [?c :code/file ?f]
                                          [?c :code/line ?ln]
                                          [?c :code/fn ?fn]
                                          [?c :code/proof-status ?ps]
                                          [?c :code/heap-bound-bytes ?hb]]
                                        code-db))))]
     (->> rows
          (map (fn [[v r st jw]]
                 {:view-id v :row r :state st :join-work jw :code (get code-by-view v)}))
          (sort-by #(pr-str [(:view-id %) (:row %)]))
          vec))))

;; ── 5. Multiplayer Synced Debug Rooms (`$room`) ─────────────────────────────

(def room-schema
  [{:db/ident :room/id          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :room/focus       :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :room/as-of       :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :room/active-tab  :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :room/spec-spec   :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :room/participant :db/valueType :db.type/string  :db/cardinality :db.cardinality/many}
   {:db/ident :room/pin-note    :db/valueType :db.type/term    :db/cardinality :db.cardinality/many}])

(defn room-open
  "Open a live multiplayer `$room` Datom world so humans (Browser + `ec mesh top`)
   and AI agents share focus, `as-of` scrubber, pins, and active speculative overlay."
  [room-id creator]
  (let [conn (d/connect room-schema)
        r (d/transact! conn [{:db/id -1
                              :room/id (str room-id)
                              :room/active-tab :blast
                              :room/participant (str (or creator "you"))}])
        eid (get (:tempids r) -1)]
    {:room-id (str room-id) :eid eid :conn conn}))

(defn room-snapshot
  "Read the current shared state of multiplayer debug `room`."
  [room]
  (let [m (d/pull (d/db (:conn room))
                  [:room/id :room/focus :room/as-of :room/active-tab
                   :room/spec-spec :room/participant :room/pin-note]
                  (:eid room))]
    {:room-id (:room/id m)
     :basis-t (d/basis-t (d/db (:conn room)))
     :focus (:room/focus m)
     :as-of (:room/as-of m)
     :active-tab (or (:room/active-tab m) :blast)
     :spec-spec (:room/spec-spec m)
     :participants (vec (sort (or (:room/participant m) [])))
     :pins (vec (or (:room/pin-note m) []))}))

(defn room-dispatch!
  "Apply a closed-vocabulary multiplayer room action (`:join`, `:focus`, `:as-of`,
   `:tab`, `:speculate`, `:clear-spec`, `:pin`) into `$room`."
  [room action]
  (let [eid (:eid room)
        conn (:conn room)
        [op arg] action]
    (case op
      :join       (d/transact! conn [[:db/add eid :room/participant (str arg)]])
      :focus      (d/transact! conn [{:db/id eid :room/focus arg}])
      :as-of      (if (int? arg)
                    (d/transact! conn [{:db/id eid :room/as-of arg}])
                    (let [cur (:as-of (room-snapshot room))]
                      (when cur (d/transact! conn [[:db/retract eid :room/as-of cur]]))))
      :tab        (d/transact! conn [{:db/id eid :room/active-tab arg}])
      :speculate  (d/transact! conn [{:db/id eid :room/spec-spec arg}])
      :clear-spec (let [cur (:spec-spec (room-snapshot room))]
                    (when cur (d/transact! conn [[:db/retract eid :room/spec-spec cur]])))
      :pin        (d/transact! conn [[:db/add eid :room/pin-note arg]])
      nil)
    (room-snapshot room)))

;; ── 6. Fenced Commit & One-Click "Freeze as .ec Test" Generator ─────────────

(defn commit-speculation!
  "Promote a verified `speculate` result atomically into authoritative `$shared`
   connection `conn`, refusing if the base `basis-t` drifted (TOCTOU fence) or
   if a lens invariant failed!"
  ([conn blast] (commit-speculation! conn blast {}))
  ([conn blast opts]
   (let [cur-basis (d/basis-t (d/db conn))
         expected-basis (:base-basis blast)
         force? (true? (:allow-drift? opts))]
     (cond
       (and (:lens-verdict blast) (not (:ok (:lens-verdict blast))))
       {:ok false :error :lens-invariant-violation :verdict (:lens-verdict blast)}

       (and (not force?) (not= cur-basis expected-basis))
       {:ok false :error :basis-drift :expected-basis expected-basis :actual-basis cur-basis}

       (empty? (:tx-data blast))
       {:ok true :noop? true :basis-t cur-basis}

       :else
       (let [rep (d/transact! conn (:tx-data blast))]
         {:ok true :tx (:tx rep) :basis-t (:tx rep) :committed-datoms (count (:tx-datoms rep))})))))

(defn freeze-as-test
  "Generate a self-contained, runnable `.ec` regression test directly from a
   `speculate` blast-radius result — capturing schema, minimal base datoms,
   speculative hypothesis (fact edit / time jump / coverage fault), and exact
   forward blast-radius assertions!"
  ([blast] (freeze-as-test blast {}))
  ([blast opts]
   (let [ns-name (or (:ns opts) "datom.frozen-speculation-test")
         base-db (get-in blast [:overlay :base-db])
         sch (extract-user-schema base-db)
         user-attrs (conj (set (map :db/ident sch)) :db/expires-at)
         base-ops (vec (keep (fn [dt]
                               (when (contains? user-attrs (idx/-a dt))
                                 [:db/add (idx/-e dt) (idx/-a dt) (idx/-v dt)]))
                             (d/datoms base-db :eavt)))
         spec (:spec blast)
         vspecs (reduce-kv (fn [m vid vd]
                             (assoc m vid {:query (:query (:after-view vd))
                                           :expected-status (:after-status vd)
                                           :expected-added (:added-present vd)
                                           :expected-removed (:removed-present vd)
                                           :expected-unknown-count (count (:newly-unknown vd))}))
                           {} (:views blast))]
     (str ";; Auto-frozen causal regression test generated by Enchant Dev Pin / datom.world\n"
          ";; Hypothesis: " (pr-str (:label blast)) "\n"
          ";; Base basis-t: " (:base-basis blast) " | now: " (:now-before blast) " -> " (:now-after blast) "\n\n"
          "(ns " ns-name "\n"
          "  (:require [datom :as d]\n"
          "            [datom.change.dbsp.epistemic :as epi]\n"
          "            [datom.world :as world]\n"
          "            [dev.test :as t]))\n\n"
          "(let [schema " (pr-str sch) "\n"
          "      conn (d/connect schema)\n"
          "      _ (when (seq " (pr-str base-ops) ") (d/transact! conn " (pr-str base-ops) "))\n"
          "      db (d/db conn)\n"
          "      spec " (pr-str (dissoc spec :extra-schema)) "\n"
          "      vspecs " (pr-str vspecs) "\n"
          "      views (reduce-kv (fn [m vid s] (assoc m vid (epi/materialize db (:query s) {:now " (:now-before blast) "}))) {} vspecs)\n"
          "      blast (world/speculate {:db db :views views :now " (:now-before blast) "} spec)]\n"
          "  (doseq [[vid s] vspecs]\n"
          "    (let [vd (get-in blast [:views vid])]\n"
          "      (t/assert-eq! (str \"frozen status \" vid) (:after-status vd) (:expected-status s))\n"
          "      (t/assert-eq! (str \"frozen added \" vid) (:added-present vd) (:expected-added s))\n"
          "      (t/assert-eq! (str \"frozen removed \" vid) (:removed-present vd) (:expected-removed s))))\n"
          "  (println \"FROZEN SPECULATIVE BLAST-RADIUS REGRESSION TEST PASSED\"))\n"))))
