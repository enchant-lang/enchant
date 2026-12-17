(ns datom.inspect
  "Sublimated Datafiable / Navigable / Moldable Inspection Spine for Datom Next.

   Unifies Clojure 1.10+ `clojure.datafy` (`datafy` / `nav`) with Smalltalk /
   Glamorous Toolkit Moldable Development across every Datom Next artifact:
     - 4-Axis `nav`:
         1. Structural (`:entity`, `:attr`, ref-following, `:rows`, `:plan`)
         2. Causal (`[:row r]` -> `dbsp/explain` supporting datoms & rule chains,
            plus forward blast-radius `:affects` across registered live views)
         3. Epistemic (`[:unknown r]` -> coverage windows, reasons, honest badges)
         4. Bitemporal (`[:as-of tx]` -> re-datafy DB or entity at any historical basis,
            plus `:retracted` ghost rows with causal expiry/retraction attribution)
     - Datom-Stored Living Moldable Views (`:mesh.view/*`):
         Transact a Datalog query + view spec into Datom and it immediately
         appears as a live contextual view tab in REPL, LiveView, and `ec mesh`.
     - Live `stream-datafy`:
         Reactive Miller-column breadcrumb trail that updates in O(Δ) on tx
         commits and scrubs cleanly across historical `as-of` bases.
     - Portable Loom Hiccup + structured data for every moldable view so
       Browser LiveView, Terminal TUI, Desktop GUI, and `--json` share one truth."
  (:require [clojure.datafy :as datafy]
            [clojure.string :as str]
            [datom :as d]
            [datom.change.dbsp.compiler :as dbsp]
            [datom.change.dbsp.epistemic :as epi]
            [datom.db :as db]
            [datom.index :as idx]
            [datom.tx :as tx]))

;; ── Datom-Stored Living Moldable Views (`:mesh.view/*`) ─────────────────────

(def moldable-view-schema
  "Schema attributes for storing live Moldable Datalog Views inside Datom."
  [{:db/ident :mesh.view/id          :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :mesh.view/title       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :mesh.view/for-type    :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :mesh.view/query       :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :mesh.view/rules       :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :mesh.view/description :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :mesh.view/columns     :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}])

(defn define-view!
  "Transact a living Moldable Datalog View definition into Datom connection `conn`.
   Once committed, any surface inspecting a matching `:for-type` (default `:datom/db`)
   automatically discovers and renders it as a live contextual tab."
  [conn {:keys [id title for-type query rules description columns]}]
  (when-not (and (keyword? id) (vector? query))
    (throw (ex-info "define-view! requires keyword :id and vector :query"
                    {:id id :query query})))
  ;; Validate query compiles cleanly before committing
  (dbsp/compile-query query (cond-> {} (seq rules) (assoc :rules rules)))
  (let [tx-map (cond-> {:db/id -1
                        :mesh.view/id id
                        :mesh.view/title (or title (name id))
                        :mesh.view/for-type (or for-type :datom/db)
                        :mesh.view/query query}
                 (seq rules) (assoc :mesh.view/rules rules)
                 (string? description) (assoc :mesh.view/description description)
                 (seq columns) (assoc :mesh.view/columns (vec columns)))]
    (d/transact! conn [tx-map])))

(defn list-stored-views
  "Discover all Datom-stored Moldable Views in `database` (optionally filtered by `for-type`)."
  ([database] (list-stored-views database nil))
  ([database for-type]
   (if-not (and (map? database) (some? (:store database)))
     []
     (let [eids (distinct (map idx/-e (d/datoms database :aevt :mesh.view/id)))]
       (->> eids
            (map (fn [e]
                   (let [m (d/pull database [:mesh.view/id :mesh.view/title :mesh.view/for-type
                                             :mesh.view/query :mesh.view/rules :mesh.view/description
                                             :mesh.view/columns] e)]
                     {:eid e
                      :id (:mesh.view/id m)
                      :view-kw (keyword "stored" (name (:mesh.view/id m)))
                      :title (or (:mesh.view/title m) (name (:mesh.view/id m)))
                      :for-type (or (:mesh.view/for-type m) :datom/db)
                      :query (:mesh.view/query m)
                      :rules (:mesh.view/rules m)
                      :description (:mesh.view/description m)
                      :columns (:mesh.view/columns m)})))
            (filter #(and (keyword? (:id %))
                          (or (nil? for-type) (= for-type (:for-type %)))))
            (sort-by #(pr-str (:id %)))
            vec)))))

(defn eval-stored-view
  "Compile and materialize a Datom-stored Moldable View `vdef` against `database`."
  ([database vdef] (eval-stored-view database vdef {}))
  ([database vdef opts]
   (let [q (:query vdef)
         r (:rules vdef)
         mopts (cond-> opts (seq r) (assoc :rules r))]
     (epi/materialize database q mopts))))

;; ── Shape recognizers (survive EDN serialization even without metadata) ─────

(defn datom-kind
  "Identify the semantic Datom Next kind of any live value `x`."
  [x]
  (cond
    (nil? x) nil
    (and (map? x) (keyword? (:datom.inspect/kind x))) (:datom.inspect/kind x)
    (and (map? x) (contains? x :present-rows) (contains? x :unknown-rows) (contains? x :view-status))
    :datom/epistemic-view
    (and (map? x) (contains? x :plan) (contains? x :rows) (contains? x :basis) (map? (:plan x)))
    :datom/dbsp-view
    (and (map? x) (contains? x :digest) (contains? x :view-hash) (contains? x :rows))
    :datom/certified-read
    (and (map? x) (contains? x :store) (contains? x :basis-t) (contains? x :schema))
    :datom/db
    (and (map? x) (contains? x :store) (contains? x :basis) (contains? x :writer))
    :datom/conn
    (and (map? x) (contains? x :role) (contains? x :term) (contains? x :commit-index))
    :datom/raft-node
    (and (map? x) (contains? x :levels) (contains? x :segments))
    :datom/segments
    (and (map? x) (contains? x :tenants) (contains? x :audit-log))
    :datom/tenant-registry
    (and (map? x) (contains? x :row) (contains? x :present?) (or (contains? x :supports) (contains? x :cause)))
    :datom/provenance
    (and (map? x) (symbol? (:symbol x)) (contains? x :audit) (contains? x :digest))
    :datom/tx-fn
    (and (map? x) (int? (:tx-id x)) (contains? x :datoms))
    :datom/tx
    (and (map? x) (int? (:db/id x)))
    :datom/entity
    :else nil))

;; ── Portable Loom Hiccup builders (rendered identically to Web, TUI, GUI) ──

(defn- kv-table-hiccup [title pairs]
  [:stack {:gap :tight :pad :tight}
   [:text {:type :caption :ink :accent} title]
   (into [:stack {:gap 2}]
         (mapv (fn [[k v]]
                 [:row {:gap :related}
                  [:text {:type :mono :ink :muted :width 20} (if (keyword? k) (name k) (str k))]
                  [:text {:type :mono} (pr-str v)]])
               pairs))])

(defn- rows-table-hiccup [title headers rows]
  [:stack {:gap :tight :pad :tight}
   [:text {:type :caption :ink :accent} title]
   (into [:row {:gap :related :surface :sunken :pad 4}]
         (mapv (fn [h] [:text {:type :caption :width 18} (str h)]) headers))
   (into [:stack {:gap 2}]
         (mapv (fn [r]
                 (into [:row {:gap :related}]
                       (mapv (fn [cell] [:text {:type :mono :width 18} (if (string? cell) cell (pr-str cell))]) r)))
               (take 50 rows)))])

;; ── Forward declarations for mutual 4-axis nav ──────────────────────────────

(declare datafy-value render-view available-views)

;; ── Entity 4-axis datafication (structural + ref-nav + bitemporal history) ──

(declare datafy-value datafy-tx datafy-tx-fn)

(defn- tx-provenance-for [database tx-id]
  (when (and database (int? tx-id))
    (let [m (reduce (fn [acc dt] (assoc acc (idx/-a dt) (idx/-v dt)))
                    {}
                    (d/datoms database :eavt tx-id))]
      (when (or (:db.tx/fn m) (:db.tx/fnDigest m) (:db/txInstant m) (:db.tx/proofStatus m))
        m))))

(defn- txs-for-tx-fn [database fn-str]
  (if (and database (string? fn-str))
    (->> (d/datoms database :avet :db.tx/fn fn-str)
         (map idx/-e)
         distinct
         sort
         vec)
    []))

(defn datafy-tx-fn
  "Datafy a `deftx` qualified symbol (or `(tx/inspect-tx-fn sym)` map) with
   contract metadata (`:caps`, `:reads`, `:writes`, `:pre`, `:post`), capability
   audit witnesses, K10 proof certificate status, and reverse navigation to all
   transactions in `(:db ctx)` executed by this `deftx`."
  ([sym-or-map] (datafy-tx-fn sym-or-map {}))
  ([sym-or-map ctx]
   (let [info (cond
                (symbol? sym-or-map) (tx/inspect-tx-fn sym-or-map)
                (string? sym-or-map) (tx/inspect-tx-fn (symbol sym-or-map))
                (map? sym-or-map) (if (and (symbol? (:symbol sym-or-map)) (not (contains? sym-or-map :proof)))
                                    (tx/inspect-tx-fn (:symbol sym-or-map))
                                    sym-or-map)
                :else (throw (ex-info "datafy-tx-fn expects a qualified symbol or inspect map"
                                      {:value sym-or-map})))
         sym (:symbol info)
         fn-str (str sym)
         database (:db ctx)
         tx-ids (txs-for-tx-fn database fn-str)
         prf (or (:proof info) {:status :none :fresh? false})
         aud (:audit info)
         data (assoc info
                     :datom.inspect/kind :datom/tx-fn
                     :tx-count (count tx-ids)
                     :tx-ids tx-ids)
         nav-fn (fn [_coll k v]
                  (cond
                    (= k :audit) aud
                    (= k :proof) prf
                    (= k :txs) tx-ids
                    (and database (vector? k) (= :tx (first k)) (int? (second k)))
                    (datafy-tx database (second k) ctx)
                    :else v))]
     (with-meta data
       {'clojure.core.protocols/datafy (fn [_] data)
        'clojure.core.protocols/nav nav-fn
        :ec.inspect/views [:summary :contract :audit :proof :txs]
        :ec.inspect/view
        (fn [view-kw _opts]
          (case view-kw
            :contract {:symbol sym
                       :caps (:caps info)
                       :reads (:reads info)
                       :writes (:writes info)
                       :has-pre? (:has-pre? info)
                       :has-post? (:has-post? info)
                       :provenance? (:provenance? info)
                       :hiccup (kv-table-hiccup (str "deftx Contract: " fn-str)
                                                [[:caps (:caps info)]
                                                 [:reads (:reads info)]
                                                 [:writes (:writes info)]
                                                 [:has-pre? (:has-pre? info)]
                                                 [:has-post? (:has-post? info)]
                                                 [:provenance? (:provenance? info)]])}
            :audit (assoc (or aud {})
                          :hiccup (kv-table-hiccup (str "Capability Audit: " fn-str)
                                                   [[:ok (:ok aud)]
                                                    [:pure? (:pure? aud)]
                                                    [:allowed (:allowed aud)]
                                                    [:detected (:detected aud)]
                                                    [:disallowed (:disallowed aud)]
                                                    [:digest (:digest aud)]]))
            :proof (assoc prf
                          :hiccup (kv-table-hiccup (str "K10 Proof Receipt: " fn-str)
                                                   [[:status (:status prf)]
                                                    [:fresh? (:fresh? prf)]
                                                    [:policy (:policy prf)]
                                                    [:checked (:checked prf)]
                                                    [:axioms (:axioms prf)]
                                                    [:proof-digest (:proof-digest prf)]
                                                    [:current-digest (:current-digest prf)]]))
            :txs {:symbol sym
                  :count (count tx-ids)
                  :tx-ids tx-ids
                  :hiccup (rows-table-hiccup (str "Transactions by " fn-str)
                                             ["tx-id"]
                                             (mapv vector (take 100 tx-ids)))}
            (assoc data
                   :nav-keys (cond-> [:audit :proof :txs]
                               (seq tx-ids) (conj [:tx (first tx-ids)]))
                   :hiccup (kv-table-hiccup (str "deftx " fn-str)
                                            [[:declared? (:declared? info)]
                                             [:pure? (:pure? info)]
                                             [:caps (:caps info)]
                                             [:writes (:writes info)]
                                             [:proof-status (:status prf)]
                                             [:digest (:digest info)]
                                             [:tx-count (count tx-ids)]]))))}))))

(defn datafy-tx
  "Datafy Datom transaction `tx-id` from `database` with `:db.tx/fn` provenance,
   live digest-drift detection against the current `deftx` definition, K10 proof
   stamps, and navigation to `:tx-fn`, `[:entity eid]`, and `[:as-of tx-id]`."
  ([database tx-id] (datafy-tx database tx-id {}))
  ([database tx-id ctx]
   (let [ctx2 (assoc ctx :db database)
         tx-meta (or (tx-provenance-for database tx-id) {})
         fn-str (:db.tx/fn tx-meta)
         fn-sym (when (and (string? fn-str) (str/includes? fn-str "/")) (symbol fn-str))
         recorded-digest (:db.tx/fnDigest tx-meta)
         live-digest (when fn-sym (try (tx/tx-fn-digest fn-sym) (catch _ nil)))
         digest-drift? (boolean (and recorded-digest live-digest (not= recorded-digest live-digest)))
         hist (try (d/history database) (catch _ nil))
         tx-datoms (->> (d/datoms (or hist database) :eavt)
                        (filter #(= tx-id (idx/-tx %)))
                        (map (fn [dt] {:e (idx/-e dt) :a (idx/-a dt) :v (idx/-v dt)
                                       :op (if (idx/-op dt) :assert :retract)}))
                        vec)
         touched-eids (vec (sort (distinct (remove #(= % tx-id) (map :e tx-datoms)))))
         data {:datom.inspect/kind :datom/tx
               :tx-id tx-id
               :tx-instant (:db/txInstant tx-meta)
               :tx-fn fn-sym
               :tx-fn-name fn-str
               :tx-fn-digest recorded-digest
               :live-fn-digest live-digest
               :digest-drift? digest-drift?
               :proof-status (:db.tx/proofStatus tx-meta)
               :proof-digest (:db.tx/proofDigest tx-meta)
               :datom-count (count tx-datoms)
               :touched-entities touched-eids
               :datoms tx-datoms}
         nav-fn (fn [_coll k v]
                  (cond
                    (and (= k :tx-fn) fn-sym)
                    (datafy-tx-fn fn-sym ctx2)

                    (and (vector? k) (= :entity (first k)) (int? (second k)))
                    (datafy-entity database (second k) ctx2)

                    (and (vector? k) (= :as-of (first k)) (int? (second k)))
                    (datafy-value (d/as-of database (second k)) ctx2)

                    (= k :as-of)
                    (datafy-value (d/as-of database tx-id) ctx2)

                    :else v))]
     (with-meta data
       {'clojure.core.protocols/datafy (fn [_] data)
        'clojure.core.protocols/nav nav-fn
        :ec.inspect/views [:summary :datoms :provenance]
        :ec.inspect/view
        (fn [view-kw _opts]
          (case view-kw
            :datoms {:tx-id tx-id :count (count tx-datoms) :datoms tx-datoms
                     :hiccup (rows-table-hiccup (str "Transaction " tx-id " Datoms")
                                                ["op" "e" "a" "v"]
                                                (mapv (fn [d] [(:op d) (:e d) (:a d) (:v d)]) tx-datoms))}
            :provenance {:tx-id tx-id
                         :tx-fn fn-sym
                         :tx-fn-digest recorded-digest
                         :live-fn-digest live-digest
                         :digest-drift? digest-drift?
                         :proof-status (:db.tx/proofStatus tx-meta)
                         :proof-digest (:db.tx/proofDigest tx-meta)
                         :hiccup (kv-table-hiccup (str "Transaction " tx-id " Provenance")
                                                  [[:tx-fn fn-str]
                                                   [:recorded-digest recorded-digest]
                                                   [:live-digest live-digest]
                                                   [:digest-drift? digest-drift?]
                                                   [:proof-status (:db.tx/proofStatus tx-meta)]
                                                   [:proof-digest (:db.tx/proofDigest tx-meta)]])}
            (assoc data
                   :nav-keys (cond-> [[:as-of tx-id]]
                               fn-sym (conj :tx-fn)
                               (seq touched-eids) (conj [:entity (first touched-eids)]))
                   :hiccup (kv-table-hiccup (str "Transaction " tx-id)
                                            [[:tx-id tx-id]
                                             [:tx-instant (:db/txInstant tx-meta)]
                                             [:tx-fn fn-str]
                                             [:digest-drift? digest-drift?]
                                             [:proof-status (:db.tx/proofStatus tx-meta)]
                                             [:datom-count (count tx-datoms)]]))))}))))

(defn datafy-entity
  "Datafy entity `eid` from `database` with ref-following, bitemporal `:as-of`,
   transaction provenance (`[:tx tx-id]`), and full `:history` navigation."
  ([database eid] (datafy-entity database eid {}))
  ([database eid ctx]
   (let [ent-datoms (vec (d/datoms database :eavt eid))
         schema (db/schema-of database)
         attrs-map (reduce (fn [m dt]
                             (let [a (idx/-a dt) v (idx/-v dt)]
                               (if (= :db.cardinality/many (get-in schema [a :db/cardinality]))
                                 (update m a (fnil conj #{}) v)
                                 (assoc m a v))))
                           {:db/id eid}
                           ent-datoms)
         ref-attrs (set (keep (fn [[a spec]] (when (= :db.type/ref (:db/valueType spec)) a)) schema))
         hist (try (d/history database) (catch _ nil))
         tx-history (if hist
                      (->> (d/datoms hist :eavt eid)
                           (map (fn [dt]
                                  (let [tid (idx/-tx dt)
                                        prov (tx-provenance-for database tid)]
                                    (cond-> {:tx tid :a (idx/-a dt) :v (idx/-v dt)
                                             :op (if (idx/-op dt) :assert :retract)}
                                      (:db.tx/fn prov) (assoc :tx-fn (:db.tx/fn prov))
                                      (:db.tx/fnDigest prov) (assoc :tx-fn-digest (:db.tx/fnDigest prov))
                                      (:db.tx/proofStatus prov) (assoc :proof-status (:db.tx/proofStatus prov))))))
                           (sort-by :tx)
                           vec)
                      [])
         basis (d/basis-t database)
         data (assoc attrs-map
                     :datom.inspect/kind :datom/entity
                     :datom/basis-t basis
                     :datom/ref-attrs (vec (sort ref-attrs))
                     :datom/history-count (count tx-history))
         nav-fn (fn [_coll k v]
                  (cond
                    ;; Structural ref-following!
                    (and (contains? ref-attrs k) (int? v))
                    (datafy-entity database v ctx)

                    ;; Transaction provenance nav: [:tx tx-id] -> datafy-tx!
                    (and (vector? k) (= :tx (first k)) (int? (second k)))
                    (datafy-tx database (second k) ctx)

                    ;; Bitemporal nav: [:as-of tx] or :as-of -> entity at historical tx
                    (and (vector? k) (= :as-of (first k)) (int? (second k)))
                    (datafy-entity (d/as-of database (second k)) eid ctx)

                    (= k :history)
                    tx-history

                    ;; Forward blast radius: which live views reference this entity?
                    (= k :affects)
                    (let [views (or (:views ctx) {})]
                      (reduce-kv
                        (fn [acc vid vw]
                          (let [bv (or (:base vw) vw)
                                hits (filterv (fn [row]
                                                (let [ex (dbsp/explain bv row)]
                                                  (some (fn [sup] (some #(= eid (first %)) (:datoms sup)))
                                                        (:supports ex))))
                                              (or (:rows bv) #{}))]
                            (if (seq hits) (assoc acc vid hits) acc)))
                        {} views))

                    :else v))]
     (with-meta data
       {'clojure.core.protocols/datafy (fn [_] data)
        'clojure.core.protocols/nav nav-fn
        :ec.inspect/views [:summary :attributes :history :affects]
        :ec.inspect/view (fn [view-kw _opts]
                           (case view-kw
                             :attributes {:eid eid :attrs attrs-map
                                          :hiccup (kv-table-hiccup (str "Entity " eid " @ t=" basis)
                                                                   (sort-by #(pr-str (first %)) attrs-map))}
                             :history {:eid eid :events tx-history
                                       :hiccup (rows-table-hiccup (str "History for Entity " eid)
                                                                  ["tx" "op" "attr" "value" "tx-fn" "proof"]
                                                                  (mapv (fn [e] [(:tx e) (:op e) (:a e) (:v e)
                                                                                 (or (:tx-fn e) "") (or (:proof-status e) "")])
                                                                        tx-history))}
                             :affects {:eid eid :views (nav-fn data :affects nil)}
                             {:eid eid :basis-t basis :attrs attrs-map
                              :nav-keys (into (vec (sort ref-attrs)) [:history :affects [:as-of basis]])
                              :hiccup (kv-table-hiccup (str "Entity " eid " @ t=" basis)
                                                       (sort-by #(pr-str (first %)) attrs-map))}))}))))

;; ── Provenance Card 4-axis datafication ─────────────────────────────────────

(defn datafy-provenance
  "Wrap a `(dbsp/explain view row)` map so navigating any supporting base datom
   `[e a v]` jumps directly to `(datafy-entity db e)`."
  ([ex] (datafy-provenance ex {}))
  ([ex ctx]
   (let [database (:db ctx)
         data (assoc ex :datom.inspect/kind :datom/provenance)
         nav-fn (fn [_coll k v]
                  (cond
                    ;; Nav into a supporting base datom `[e a v]` -> jump to entity!
                    (and database (vector? v) (= 3 (count v)) (int? (first v)) (keyword? (second v)))
                    (datafy-entity database (first v) ctx)

                    ;; Nav by [:entity eid]
                    (and database (vector? k) (= :entity (first k)) (int? (second k)))
                    (datafy-entity database (second k) ctx)

                    ;; Nav by [:support idx]
                    (and (vector? k) (= :support (first k)) (int? (second k)))
                    (nth (:supports ex) (second k) nil)

                    :else v))]
     (with-meta data
       {'clojure.core.protocols/datafy (fn [_] data)
        'clojure.core.protocols/nav nav-fn
        :ec.inspect/views [:summary :supports :derivations]
        :ec.inspect/view (fn [view-kw _opts]
                           (case view-kw
                             :supports
                             (let [all-d (vec (distinct (mapcat :datoms (:supports ex))))]
                               {:row (:row ex) :present? (:present? ex) :datoms all-d
                                :hiccup (rows-table-hiccup (str "Supporting Base Datoms for " (pr-str (:row ex)))
                                                           ["entity" "attr" "value"]
                                                           all-d)})
                             :derivations
                             {:row (:row ex)
                              :derivations (vec (mapcat :derivations (:supports ex)))}
                             {:row (:row ex)
                              :present? (:present? ex)
                              :multiplicity (:multiplicity ex)
                              :branches (:branches ex)
                              :cause (:cause ex)
                              :supports (:supports ex)
                              :hiccup (kv-table-hiccup (str "Provenance: " (pr-str (:row ex)))
                                                       [[:present? (:present? ex)]
                                                        [:multiplicity (:multiplicity ex)]
                                                        [:branches (:branches ex)]
                                                        [:supports (count (:supports ex))]
                                                        [:cause (:cause ex)]])}))}))))

;; ── Main `datafy-value` & Moldable View Dispatch ────────────────────────────

(defn- plan-summary [plan]
  (if (= :union (:kind plan))
    {:kind :union
     :branches (count (:branch-plans plan))
     :pos-attrs (vec (sort (:pos-attrs plan)))
     :neg-attrs (vec (sort (:neg-attrs plan)))
     :aggregate? (:aggregate? plan)}
    {:kind :conjunction
     :pos-clauses (count (:pos plan))
     :neg-clauses (count (:neg plan))
     :not-joins (count (:not-joins plan))
     :filters (count (:filters plan))
     :search-clauses (count (:search-idxs plan))
     :rule-strata (get-in plan [:compiled-rules :strata])
     :pos-attrs (vec (sort (:pos-attrs plan)))
     :neg-attrs (vec (sort (:neg-attrs plan)))
     :aggregate? (:aggregate? plan)}))

(defn datafy-value
  "Datafy any Datom Next runtime object with full 4-axis `nav` (structural,
   causal, epistemic, bitemporal) and portable Loom Hiccup moldable views.
   Optional `ctx`: `{:db db :conn conn :views {id view} :now ms}`."
  ([x] (datafy-value x {}))
  ([x ctx]
   (if (some? (:ec.inspect/views (meta x)))
     x
     (let [k (datom-kind x)]
     (case k
       :datom/conn
       (datafy-value (d/db x) (assoc ctx :conn x :db (d/db x)))

       :datom/db
       (let [basis (d/basis-t x)
             schema (db/schema-of x)
             sattrs (vec (sort (keys (or schema {}))))
             eids (vec (sort (distinct (map idx/-e (d/datoms x :eavt)))))
             stored (list-stored-views x :datom/db)
             stored-kws (mapv :view-kw stored)
             data {:datom.inspect/kind :datom/db
                   :basis-t basis
                   :entity-count (count eids)
                   :schema-attrs sattrs
                   :stored-views (mapv #(select-keys % [:id :title :description :query]) stored)}
             ctx2 (assoc ctx :db x)
             nav-fn (fn [_coll key v]
                      (cond
                        (and (vector? key) (= :entity (first key)) (int? (second key)))
                        (datafy-entity x (second key) ctx2)

                        (and (vector? key) (= :tx (first key)) (int? (second key)))
                        (datafy-tx x (second key) ctx2)

                        (and (vector? key) (= :tx-fn (first key)))
                        (datafy-tx-fn (second key) ctx2)

                        (and (vector? key) (= :as-of (first key)) (int? (second key)))
                        (datafy-value (d/as-of x (second key)) ctx2)

                        (and (vector? key) (= :attr (first key)) (keyword? (second key)))
                        (let [a (second key)
                              tups (mapv (fn [dt] [(idx/-e dt) (idx/-a dt) (idx/-v dt)]) (d/datoms x :aevt a))
                              affected (vec (keep (fn [[vid vw]]
                                                    (when (contains? (get-in (or (:base vw) vw) [:plan :attrs] #{}) a) vid))
                                                  (or (:views ctx2) {})))]
                          {:attr a :count (count tups) :datoms tups :affects-views affected})

                        (and (vector? key) (= :stored-view (first key)))
                        (when-let [vdef (first (filter #(= (second key) (:id %)) stored))]
                          (datafy-value (eval-stored-view x vdef {:now (:now ctx2)}) ctx2))

                        (= key :stored-views) stored
                        :else v))
             views-vec (into [:summary :entities :schema :tx-fns :stored-views] stored-kws)]
         (with-meta data
           {'clojure.core.protocols/datafy (fn [_] data)
            'clojure.core.protocols/nav nav-fn
            :ec.inspect/views views-vec
            :ec.inspect/view
            (fn [view-kw opts]
              (if (= "stored" (namespace view-kw))
                (let [vid (keyword (name view-kw))
                      vdef (first (filter #(= vid (:id %)) stored))]
                  (if vdef
                    (let [ev (eval-stored-view x vdef {:now (or (:now opts) (:now ctx2))})
                          df (datafy-value ev ctx2)]
                      ((:ec.inspect/view (meta df)) :table opts))
                    {:error (str "Stored view not found: " view-kw)}))
                (case view-kw
                  :entities {:count (count eids) :eids (vec (take 50 eids))
                             :hiccup (rows-table-hiccup (str "Entities @ t=" basis) ["eid"] (mapv vector (take 50 eids)))}
                  :schema {:attrs sattrs
                           :hiccup (rows-table-hiccup "Schema Attributes" ["ident" "type" "cardinality"]
                                                      (mapv (fn [a] [a (get-in schema [a :db/valueType]) (get-in schema [a :db/cardinality])]) sattrs))}
                  :tx-fns (let [declared-raw (tx/declared-tx-fns)
                                declared (if (map? declared-raw) (keys declared-raw) declared-raw)
                                observed (->> (d/datoms x :aevt :db.tx/fn)
                                              (map (fn [dt] (symbol (idx/-v dt))))
                                              distinct)
                                all-syms (vec (sort-by str (distinct (concat declared observed))))
                                rows (mapv (fn [sym]
                                             (let [info (tx/inspect-tx-fn sym)
                                                   prf (:proof info)
                                                   txs (txs-for-tx-fn x (str sym))]
                                               {:symbol sym
                                                :pure? (:pure? info)
                                                :caps (:caps info)
                                                :writes (:writes info)
                                                :proof-status (:status prf)
                                                :digest (:digest info)
                                                :tx-count (count txs)}))
                                           all-syms)]
                            {:count (count rows)
                             :tx-fns rows
                             :hiccup (rows-table-hiccup "Declared & Observed deftx Functions"
                                                        ["symbol" "pure?" "writes" "proof" "txs"]
                                                        (mapv (fn [r] [(str (:symbol r)) (:pure? r) (:writes r)
                                                                       (:proof-status r) (:tx-count r)])
                                                              rows))})
                  :stored-views {:views stored
                                 :hiccup (rows-table-hiccup "Datom-Stored Living Moldable Views" ["id" "title" "for-type"]
                                                            (mapv (fn [s] [(:id s) (:title s) (:for-type s)]) stored))}
                  (assoc data
                         :nav-keys [[:entity (first eids)] [:as-of basis] [:attr (first sattrs)] :stored-views]
                         :hiccup (kv-table-hiccup (str "Datom DB @ basis-t=" basis)
                                                  [[:basis-t basis]
                                                   [:entities (count eids)]
                                                   [:schema-attrs (count sattrs)]
                                                   [:stored-views (count stored)]])))))}))

       :datom/dbsp-view
       (let [rows (vec (sort-by pr-str (:rows x)))
             ps (plan-summary (:plan x))
             retrs (or (:last-retracted x) {})
             data {:datom.inspect/kind :datom/dbsp-view
                   :query (:query x)
                   :basis-t (:basis x)
                   :now (:now x)
                   :row-count (count rows)
                   :rows rows
                   :added (vec (sort-by pr-str (:added x)))
                   :removed (vec (sort-by pr-str (:removed x)))
                   :plan ps
                   :stats (:stats x)}
             nav-fn (fn [_coll key v]
                      (cond
                        (and (vector? key) (= :row (first key)))
                        (datafy-provenance (dbsp/explain x (second key)) ctx)

                        (and (= key :rows) (vector? v))
                        (datafy-provenance (dbsp/explain x v) ctx)

                        (and (int? key) (< key (count rows)))
                        (datafy-provenance (dbsp/explain x (nth rows key)) ctx)

                        (= key :plan) (:plan x)
                        (= key :retracted) retrs
                        :else v))]
         (with-meta data
           {'clojure.core.protocols/datafy (fn [_] data)
            'clojure.core.protocols/nav nav-fn
            :ec.inspect/views [:summary :table :plan :provenance :retracted]
            :ec.inspect/view
            (fn [view-kw opts]
              (case view-kw
                :table {:basis-t (:basis x) :count (count rows) :rows rows
                        :hiccup (rows-table-hiccup (str "DBSP View (" (count rows) " rows @ t=" (:basis x) ")")
                                                   (mapv str (:find (:plan x))) rows)}
                :plan (assoc ps :query (:query x)
                             :hiccup (kv-table-hiccup "Compiled DBSP Plan" (vec ps)))
                :provenance (let [target (or (:row opts) (first rows))]
                              (if target
                                (let [p (datafy-provenance (dbsp/explain x target) ctx)]
                                  ((:ec.inspect/view (meta p)) :supports opts))
                                {:empty? true}))
                :retracted {:count (count retrs) :retracted retrs}
                (assoc data
                       :nav-keys (cond-> [:plan :retracted] (seq rows) (conj [:row (first rows)]))
                       :hiccup (kv-table-hiccup (str "DBSP View @ t=" (:basis x))
                                                [[:basis-t (:basis x)]
                                                 [:rows (count rows)]
                                                 [:plan-kind (:kind ps)]
                                                 [:mode (get-in x [:stats :mode])]]))))}))

       :datom/epistemic-view
       (let [present (vec (sort-by pr-str (:present-rows x)))
             unknowns (epi/format-unknown-entries (:unknown-rows x))
             ps (plan-summary (:plan x))
             data {:datom.inspect/kind :datom/epistemic-view
                   :query (:query x)
                   :basis-t (:basis x)
                   :now (:now x)
                   :view-status (:view-status x)
                   :present-count (count present)
                   :unknown-count (count unknowns)
                   :present present
                   :unknown unknowns
                   :plan ps
                   :coverages (:coverages x)
                   :entity-coverages (:entity-coverages x)
                   :scope-coverages (:scope-coverages x)}
             nav-fn (fn [_coll key v]
                      (cond
                        ;; Causal nav on a :present row -> provenance + base datoms!
                        (and (vector? key) (= :present (first key)))
                        (datafy-provenance (dbsp/explain (:base x) (second key)) ctx)

                        ;; Epistemic + Causal nav on an :unknown row!
                        (and (vector? key) (= :unknown (first key)))
                        (let [row (second key)
                              info (get (:unknown-rows x) row)
                              prov (dbsp/explain (:base x) row)]
                          (datafy-provenance
                            (assoc prov
                                   :epistemic-state :unknown
                                   :epistemic-info info
                                   :badge (if (seq (:reasons info))
                                            (str/join "; " (map epi/reason->badge (:reasons info)))
                                            (epi/reason->badge :unknown)))
                            ctx))

                        (= key :base) (datafy-value (:base x) ctx)
                        (= key :coverage) {:attr-states (:attr-states x)
                                           :uncertain-attrs (:uncertain-attrs x)
                                           :uncertain-entities (:uncertain-entities x)
                                           :uncertain-scopes (:uncertain-scopes x)}
                        (= key :plan) (:plan x)
                        :else v))]
         (with-meta data
           {'clojure.core.protocols/datafy (fn [_] data)
            'clojure.core.protocols/nav nav-fn
            :ec.inspect/views [:summary :table :unknowns :coverage :plan :provenance]
            :ec.inspect/view
            (fn [view-kw opts]
              (case view-kw
                :table
                {:basis-t (:basis x) :view-status (:view-status x)
                 :present present :unknown unknowns
                 :hiccup [:stack {:gap :tight :pad :tight}
                          [:row {:gap :related}
                           [:text {:type :title} (str "Epistemic View @ t=" (:basis x))]
                           [:badge {:pill true :tone (if (= :complete (:view-status x)) :ok :warn)}
                            (name (:view-status x))]]
                          (rows-table-hiccup (str "Present (" (count present) ")")
                                             (mapv str (:find (:plan x))) present)
                          (when (seq unknowns)
                            (rows-table-hiccup (str "Unknown (" (count unknowns) ")")
                                               ["row" "badge" "attrs"]
                                               (mapv (fn [u] [(:row u) (:badge u) (:attrs u)]) unknowns)))]}

                :unknowns
                {:count (count unknowns) :unknown unknowns
                 :hiccup (rows-table-hiccup (str "Unknown Rows (" (count unknowns) ")")
                                            ["row" "reasons" "badge"]
                                            (mapv (fn [u] [(:row u) (:reasons u) (:badge u)]) unknowns))}

                :coverage
                {:now (:now x)
                 :attr-states (:attr-states x)
                 :uncertain-attrs (:uncertain-attrs x)
                 :uncertain-entities (:uncertain-entities x)
                 :uncertain-scopes (:uncertain-scopes x)
                 :hiccup (rows-table-hiccup (str "Epistemic Coverage @ now=" (:now x))
                                            ["attr" "state" "reason"]
                                            (mapv (fn [[a st]] [a (:state st) (:reason st)])
                                                  (sort-by #(pr-str (first %)) (:attr-states x))))}

                :plan (assoc ps :query (:query x) :hiccup (kv-table-hiccup "Epistemic DBSP Plan" (vec ps)))

                :provenance (let [target (or (:row opts) (first present) (:row (first unknowns)))]
                              (if target
                                (let [p (datafy-provenance (dbsp/explain (:base x) target) ctx)]
                                  ((:ec.inspect/view (meta p)) :supports opts))
                                {:empty? true}))

                (assoc data
                       :nav-keys (cond-> [:coverage :plan :base]
                                   (seq present) (conj [:present (first present)])
                                   (seq unknowns) (conj [:unknown (:row (first unknowns))]))
                       :hiccup (kv-table-hiccup (str "Epistemic DBSP View (" (name (:view-status x)) ")")
                                                [[:basis-t (:basis x)]
                                                 [:status (:view-status x)]
                                                 [:present (count present)]
                                                 [:unknown (count unknowns)]
                                                 [:now (:now x)]]))))}))

       :datom/provenance
       (datafy-provenance x ctx)

       :datom/certified-read
       (let [data (assoc x :datom.inspect/kind :datom/certified-read)]
         (with-meta data
           {'clojure.core.protocols/datafy (fn [_] data)
            'clojure.core.protocols/nav (fn [_ k v] (if (= k :rows) v v))
            :ec.inspect/views [:summary :rows :guards]
            :ec.inspect/view (fn [view-kw _opts]
                               (case view-kw
                                 :rows {:rows (:rows x)}
                                 :guards {:absent-guards (:absent-guards x) :digest (:digest x)}
                                 {:basis-t (:basis-t x) :digest (:digest x) :rows (count (:rows x))
                                  :absent-guards (count (or (:absent-guards x) []))}))}))

       :datom/raft-node
       (let [data {:datom.inspect/kind :datom/raft-node
                   :id (:id x) :role (:role x) :term (:term x)
                   :leader-id (:leader-id x) :commit-index (:commit-index x)
                   :last-applied (:last-applied x) :snapshot-index (:snapshot-index x)
                   :peers (vec (or (:peers x) []))}]
         (with-meta data
           {'clojure.core.protocols/datafy (fn [_] data)
            'clojure.core.protocols/nav (fn [_ _ v] v)
            :ec.inspect/views [:summary :log]
            :ec.inspect/view (fn [view-kw _opts]
                               (case view-kw
                                 :log {:log-size (count (or (:log x) [])) :commit-index (:commit-index x)}
                                 (assoc data :hiccup (kv-table-hiccup (str "Raft Node " (:id x)) (vec data)))))}))

       :datom/segments
       (let [segs (vals (or (:segments x) {}))
             data {:datom.inspect/kind :datom/segments
                   :segment-count (count segs)
                   :levels (into {} (map (fn [[lvl ids]] [lvl (count ids)]) (:levels x)))
                   :mesh/actions [[:scrub!]]}]
         (with-meta data
           {'clojure.core.protocols/datafy (fn [_] data)
            'clojure.core.protocols/nav (fn [_ k v] (if (= k :segments) (vec segs) v))
            :ec.inspect/views [:summary :levels]
            :ec.inspect/view (fn [view-kw _opts]
                               (case view-kw
                                 :levels {:levels (:levels x) :segments (mapv #(select-keys % [:id :level :count :min-tx :max-tx]) segs)}
                                 (assoc data :hiccup (kv-table-hiccup "Leveled Segments" (vec data)))))}))

       :datom/tenant-registry
       (let [ts (or (:tenants x) {})
             ;; PII-safe summary: NEVER expose DEK bytes or raw PII!
             safe-tenants (reduce-kv (fn [m tid info]
                                       (assoc m tid {:tenant-id tid
                                                     :status (:status info)
                                                     :quota-bytes (:quota-bytes info)
                                                     :shredded-subjects (count (or (:shredded info) #{}))}))
                                     {} ts)
             data {:datom.inspect/kind :datom/tenant-registry
                   :tenant-count (count ts)
                   :tenants safe-tenants
                   :audit-entries (count (or (:audit-log x) []))}]
         (with-meta data
           {'clojure.core.protocols/datafy (fn [_] data)
            'clojure.core.protocols/nav (fn [_ k v] (if (= k :audit-log) (vec (or (:audit-log x) [])) v))
            :ec.inspect/views [:summary :tenants :audit]
            :ec.inspect/view (fn [view-kw _opts]
                               (case view-kw
                                 :tenants {:tenants safe-tenants}
                                 :audit {:count (count (or (:audit-log x) [])) :entries (vec (take 50 (or (:audit-log x) [])))}
                                 (assoc data :hiccup (kv-table-hiccup "Tenant Registry (PII-Safe)"
                                                                      [[:tenants (count ts)]
                                                                       [:audit-entries (count (or (:audit-log x) []))]]))))}))

       :datom/tx-fn
       (datafy-tx-fn x ctx)

       :datom/tx
       (if (:db ctx)
         (datafy-tx (:db ctx) (:tx-id x) ctx)
         x)

       ;; Fallback: standard Clojure `clojure.datafy/datafy`
       (datafy/datafy x))))))

(defn available-views
  "Return the vector of moldable view keywords available for `x`."
  ([x] (available-views x {}))
  ([x ctx]
   (let [df (datafy-value x ctx)]
     (or (:ec.inspect/views (meta df)) [:summary]))))

(defn render-view
  "Render moldable view `view-kw` of `x` (returning structured data + portable Loom `:hiccup`)."
  ([x view-kw] (render-view x view-kw {}))
  ([x view-kw ctx]
   (let [df (datafy-value x ctx)
         vfn (:ec.inspect/view (meta df))]
     (if (fn? vfn)
       (vfn view-kw ctx)
       {:view view-kw :data df}))))

;; ── Live Reactive `stream-datafy` (Miller-Column Breadcrumb Trail) ──────────

(defn open-stream
  "Open a live reactive `stream-datafy` session rooted at `root-fn` `(fn [ctx] val)`.
   Maintains a Miller-column breadcrumb trail `[:steps ...]` where every column
   stays in sync as Datom transactions commit or `as-of` basis is scrubbed."
  ([root-fn] (open-stream root-fn {}))
  ([root-fn ctx]
   (let [root-val (root-fn ctx)
         df (datafy-value root-val ctx)]
     {:root-fn root-fn
      :ctx ctx
      :as-of nil
      :steps []       ;; vector of {:key k :val v :label str}
      :columns [{:label "root" :value df :views (available-views df ctx)}]})))

(defn- recompute-columns [stream]
  (let [ctx0 (:ctx stream)
        ctx (if (and (int? (:as-of stream)) (:db ctx0))
              (assoc ctx0 :db (d/as-of (:db ctx0) (:as-of stream)))
              ctx0)
        root-val ((:root-fn stream) ctx)
        root-df (datafy-value root-val ctx)]
    (loop [remaining (:steps stream)
           cur root-df
           cols [{:label (if (:as-of stream) (str "root @ t=" (:as-of stream)) "root")
                  :value root-df
                  :views (available-views root-df ctx)}]]
      (if (empty? remaining)
        (assoc stream :columns cols)
        (let [{:keys [key val label]} (first remaining)
              v (if (some? val) val (when (map? cur) (get cur key)))
              next-raw (datafy/nav cur key v)
              next-df (datafy-value next-raw ctx)]
          (recur (rest remaining)
                 next-df
                 (conj cols {:label (or label (pr-str key))
                             :key key
                             :value next-df
                             :views (available-views next-df ctx)})))))))

(defn stream-nav
  "Push a `clojure.datafy/nav` step onto the Miller-column `stream`."
  ([stream key] (stream-nav stream key nil (pr-str key)))
  ([stream key val] (stream-nav stream key val (pr-str key)))
  ([stream key val label]
   (recompute-columns (update stream :steps conj {:key key :val val :label label}))))

(defn stream-pop
  "Pop the rightmost Miller column from `stream`."
  [stream]
  (if (empty? (:steps stream))
    stream
    (recompute-columns (update stream :steps pop))))

(defn stream-update-ctx
  "Refresh all open Miller columns in `stream` against an updated context
   (e.g. after a Datom transaction commit or clock tick)."
  [stream new-ctx]
  (recompute-columns (assoc stream :ctx (merge (:ctx stream) new-ctx))))

(defn stream-scrub
  "Bitemporally scrub the entire open Miller-column trail to historical basis `as-of-tx`
   (or `nil` to return to live latest basis)."
  [stream as-of-tx]
  (recompute-columns (assoc stream :as-of as-of-tx)))
