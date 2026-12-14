; Closed, bounded query reads for native owner-state conversion. No supplied
; function, computed provider, rules, pull or query-namespace code is executed.
(ns datom.query.read-only
 (:require [datom :as d] [datom.conn :as conn] [compiler.datalog.parse :as parse]
           [compiler.datalog.read-plan :as plan] [compiler.datalog.functions :as functions]
           [data.first-order :as data] [data.bounded-cache :as cache]
           [datom.change.cache-validity :as validity] [datom.query.work-store :as work-store]
           [proc.work-budget :as budget]))
(defn plan!
 "Validate the complete stored-attribute read fragment. This is data analysis,
  never connection ownership or permission to run a supplied callback."
 [query]
 (data/check! query {:max-nodes 16384 :max-bytes 1048576 :max-depth 64})
 (functions/with-only {}
  (fn []
   (let [parsed (parse/parse query) attributes (plan/attributes parsed)]
    (when-not (and attributes (empty? (parse/input-forms parsed)))
     (throw (ex-info "Owner observation requires a closed stored-data query"
                     {:kind :unproved-state-observation})))
    {:query query :attributes attributes}))))
(defn- native-connection! [connection]
 (let [canonical (:connection (conn/creation-evidence! connection))
       store (maps/get :store canonical nil)
       tag (when (ec.core.types/map? store) (maps/get :__struct__ store nil))
       info (when (and (ec.core.types/atom? tag) (BeamLisp.AOT/sdk_generated_class? tag)) (BeamLisp.Record/info tag))]
  ;; A registered custom Store can run arbitrary protocol methods. This reader
  ;; admits only actual SDK substrates, preserving native lifetime/custody;
  ;; a caller-supplied class spelling or path is not implementation evidence.
  (when-not (and (ec.core.types/tuple? info) (= 4 (ec.core.collections.tuple/size info)) (= :record (elem info 0))
                 (contains? #{["datom.store.ets" "EtsStore"] ["datom.store.fjall" "FjallStore"]}
                            [(elem info 1) (elem info 2)]))
   (throw (ex-info "Owner observation requires a live native SDK connection"
                   {:kind :unproved-state-observation}))) canonical))
(defn- native-database! [connection]
 (let [database (d/db connection) tag (when (ec.core.types/map? database) (maps/get :__struct__ database nil))
       info (when (and (ec.core.types/atom? tag) (BeamLisp.AOT/sdk_generated_class? tag)) (BeamLisp.Record/info tag))]
  ;; A live Conn's publication Atom is deliberately mutable. Check the actual
  ;; observed Db before q's query-scope/protocol dispatch; the Atom's identity
  ;; alone cannot prove that its current contents are a native read view.
  (when-not (and (= info (tuple :record "datom.db" "Db" (list :store :schema :basis-t :filter-mode :since-t :blobs)))
                 (= (set (maps/keys database)) #{:__struct__ :store :schema :basis-t :filter-mode :since-t :blobs})
                 (ec.core.compare/= (maps/get :store database nil) (maps/get :store connection nil))
                 (ec.core.types/integer? (maps/get :basis-t database nil))
                 (= :current (maps/get :filter-mode database nil)) (nil? (maps/get :since-t database nil)))
   (throw (ex-info "Owner observation requires the current native database view"
                   {:kind :unproved-state-observation})))
  (data/check! (maps/get :schema database nil))
  database))
(defn read!
 "Read the actual connection through the fixed closed engine vocabulary.
  Restriction encloses validation AND execution: a provider registered after
  planning cannot become executable authority. Results are bounded eager data.
  Normal Conn/Source ownership checks remain mandatory. Failure is not a write
  receipt, business migration, retry permission or proof about future data."
 [query connection]
 (functions/with-only {}
  (fn []
   (plan! query)
   (data/check! (d/q query (native-database! (native-connection! connection)))
                {:max-nodes 32768 :max-bytes 1048576 :max-depth 64}))))

(defn- managed-plan! [query]
  (let [planned (plan! query) parsed (parse/parse query)]
    ;; Only positive stored patterns enter the metered join kernel. Rules,
    ;; expressions and compound clauses remain outside this bounded fragment.
    (when-not (and (<= 1 (count (:where parsed)) 8)
                   (every? parse/pattern-clause? (:where parsed)))
      (throw (ex-info "Managed queries require at most eight stored patterns"
                      {:kind :unbounded-projection-plan})))
    planned))

(defn- normalized-revision! [database attributes]
  (when-let [stamp (validity/read-stamp database attributes)]
    (when-let [normalized (cache/key-data stamp 0)]
      ;; key-data is the SDK-owned native-term normalizer; its output uses
      ;; tagged native tuples, rather than the public first-order vocabulary.
      (let [charge (cache/footprint normalized)]
        (when-not (and charge (<= charge 1048576))
          (throw (ex-info "Projection revision exceeds its retained budget"
                          {:kind :oversized-projection-revision})))
        ;; A deterministic digest retains complete provenance without copying
        ;; the normalized compiler namespace tree into every observation.
        (crypto/hash :sha256 (ec.data.bytes/term-encode normalized (list :deterministic)))))))

(defn revision!
  "Read fixed source evidence without executing a query. Includes complete
   stored-attribute and compiler/provider provenance, normalized without
   retaining an Env resource. Unknown evidence refuses instead of sharing."
  [query connection]
  (functions/with-only {}
    (fn []
      (let [planned (managed-plan! query) database (native-database! (native-connection! connection))
            normalized (normalized-revision! database (:attributes planned))]
        (when-not normalized
          (throw (ex-info "Projection source revision is not certified" {:kind :unproved-projection-revision})))
        {:basis (:basis-t database) :revision normalized :attributes (:attributes planned)}))))

(defn read-budgeted!
  "Execute only the existing closed stored-data engine on an actual native
   connection. A changed source refuses before query execution. Physical reads
   have step/byte budgets and no whole-range fallback; result data is bounded.
   No function, provider, store adapter or claimed purity receipt is accepted."
  [query connection expected token max-output-bytes]
  (functions/with-only {}
    (fn []
      (let [planned (managed-plan! query) database (native-database! (native-connection! connection))
            revision (normalized-revision! database (:attributes planned))]
        (when-not (and revision (= expected revision))
          (throw (ex-info "Projection source changed before execution" {:kind :superseded-projection})))
        (budget/spend! token 1 0)
        (let [view (assoc database :store (work-store/wrap! (:store database) token))
              value (budget/with-budget token
                      (fn [] (data/check! (d/q query view)
                       {:max-nodes 32768 :max-bytes max-output-bytes :max-depth 64})))]
          {:value value :basis (:basis-t database) :revision revision
           :work (select-keys (budget/snapshot token) [:steps :bytes])})))))
