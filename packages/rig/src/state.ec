;; rig.state — Datom Topology Store, Bitemporal History & DBSP Reactive Watch
;;
;; Projects a live `rig` system into Datom facts so humans, UIs, and MCP agents
;; can query topology, inspect bitemporal restart history, and subscribe to
;; zero-polling O(Delta) DBSP streams.

(ns ^:native rig.state
  "Datom-backed system topology, ECR2 durability, time-travel, and DBSP watch."
  (:require [datom]
            [datom.conn :as dconn]
            [datom.store.durable :as durable]
            [datom.change.dbsp :as dbsp]
            [rig.graph :as graph]))

(def schema
  "Datom schema for live component topology, composite tuple index, and history."
  [{:db/ident :rig.comp/id         :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :rig.comp/sys        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :rig.comp/key        :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :rig.comp/state      :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true :live/track true}
   {:db/ident :rig.comp/sys+state  :db/valueType :db.type/tuple   :db/cardinality :db.cardinality/one
    :db/tupleAttrs [:rig.comp/sys :rig.comp/state] :db/index true}
   {:db/ident :rig.comp/hash       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :rig.comp/realm      :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :rig.comp/restarts   :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :rig.comp/ms         :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :rig.comp/deps       :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :rig.comp/updated-ms :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}

   {:db/ident :rig.event/id        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :rig.event/sys       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :rig.event/key       :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :rig.event/kind      :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :rig.event/details   :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :rig.event/at        :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}

   {:db/ident :rig.snap/id         :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :rig.snap/sys        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :rig.snap/key        :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :rig.snap/digest     :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :rig.snap/state      :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :rig.snap/config     :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :rig.snap/basis-t    :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :rig.snap/at         :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}])

(def ^:private WATCHED-ATTRS
  #{:rig.comp/id :rig.comp/sys :rig.comp/key :rig.comp/state :rig.comp/restarts :rig.comp/updated-ms
    :rig.event/id :rig.event/sys :rig.event/key :rig.event/kind :rig.event/details :rig.event/at})

(def ^:private COMP-COLS
  [:rig.comp/id :rig.comp/sys :rig.comp/state :rig.comp/restarts])

(defn- now-ms []
  (ec.core.time/system-time :millisecond))

(defn- gen-id [prefix]
  (str prefix "-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6))))

(defn- comp-id [sys-id k]
  (str sys-id "/" (pr-str k)))

(defn install!
  "Install `rig.state` Datom schema on `conn`. Idempotent."
  [conn]
  (datom/install-schema! conn schema)
  conn)

(defn open!
  "Open a Datom state tracker for a rig system.
   `opts`:
     :conn   — optional existing Datom connection
     :dir    — optional directory for durable ECR2 (`datom.store.durable`) storage
     :sys-id — logical system id string"
  ([] (open! {}))
  ([opts]
   (let [owned? (nil? (:conn opts))
         dir (:dir opts)
         store (when (and owned? (string? dir) (> (count dir) 0))
                 (durable/open dir))
         conn (cond
                (:conn opts) (:conn opts)
                store (datom/connect-with store)
                :else (datom/connect))
         sid (or (:sys-id opts) (gen-id "rig"))]
     (install! conn)
     {:conn conn
      :store store
      :dir dir
      :sys-id sid
      :owned? owned?
      :watchers (atom [])})))

(defn close!
  "Close all active watches, checkpoint durable ECR2 store if present, and release
   the Datom connection if owned."
  [tracker]
  (when tracker
    (doseq [w @(:watchers tracker)]
      (try ((:close! w)) (catch _ nil)))
    (reset! (:watchers tracker) [])
    (when (:store tracker)
      (try (durable/checkpoint! (:store tracker)) (catch _ nil)))
    (when (:owned? tracker)
      (try (datom/close! (:conn tracker)) (catch _ nil))))
  :ok)

(defn record-system!
  "Sync the current component topology of `sys` into `tracker`'s Datom store."
  [tracker sys]
  (let [conn (:conn tracker)
        sid (:sys-id tracker)
        now (now-ms)
        db (datom/db conn)
        existing-eids (vec (datom/eids-by db :rig.comp/sys sid))
        existing-by-id (reduce (fn [acc ent]
                                 (assoc acc (:rig.comp/id ent) ent))
                               {}
                               (if (seq existing-eids) (datom/pull-many db '[*] existing-eids) []))
        order (vec (or (:order sys) []))
        tx (vec (map-indexed
                 (fn [idx k]
                   (let [cid (comp-id sid k)
                         prev (get existing-by-id cid)
                         st (or (get-in sys [:statuses k :state]) :started)
                         ms (or (get-in sys [:statuses k :ms]) 0)
                         rid (or (get-in sys [:realms k]) -1)
                         h (or (get-in sys [:hashes k]) "")
                         deps (vec (graph/deps-of (:config sys) k (:opts sys)))
                         restarts (or (:rig.comp/restarts prev) 0)]
                     {:db/id (or (:db/id prev) (- -1 idx))
                      :rig.comp/id cid
                      :rig.comp/sys sid
                      :rig.comp/key k
                      :rig.comp/state st
                      :rig.comp/hash h
                      :rig.comp/realm rid
                      :rig.comp/restarts restarts
                      :rig.comp/ms ms
                      :rig.comp/deps deps
                      :rig.comp/updated-ms now}))
                 order))]
    (when (seq tx)
      (datom/transact! conn tx))
    tracker))

(defn record-event!
  "Append an immutable lifecycle event for component `k` in `tracker`."
  [tracker k kind details]
  (let [conn (:conn tracker)
        sid (:sys-id tracker)
        now (now-ms)
        db (datom/db conn)
        cid (comp-id sid k)
        prev (datom/entity db [:rig.comp/id cid])
        ev-ent {:db/id -1
                :rig.event/id (gen-id "rev")
                :rig.event/sys sid
                :rig.event/key k
                :rig.event/kind kind
                :rig.event/details (or details {})
                :rig.event/at now}
        tx (cond-> [ev-ent]
             (and prev (contains? #{:recovered :restarted} kind))
             (conj [:db/add (:db/id prev) :rig.comp/restarts (inc (or (:rig.comp/restarts prev) 0))])
             (and prev (contains? #{:started :reloaded :restarted :stopped :failed :skipped :frozen} kind))
             (conj [:db/add (:db/id prev) :rig.comp/state kind]
                   [:db/add (:db/id prev) :rig.comp/updated-ms now]))]
    (datom/transact! conn tx)
    ev-ent))

(defn record-snapshot!
  "Persist a content-addressed component snapshot into Datom (and durable ECR2 if enabled)."
  [tracker snap]
  (let [conn (:conn tracker)
        sid (:sys-id tracker)
        bt (datom/basis-t (datom/db conn))
        ent {:db/id -1
             :rig.snap/id (or (:id snap) (gen-id "snap"))
             :rig.snap/sys sid
             :rig.snap/key (:key snap)
             :rig.snap/digest (or (:digest snap) "")
             :rig.snap/state (:state snap)
             :rig.snap/config (:config snap)
             :rig.snap/basis-t bt
             :rig.snap/at (or (:at snap) (now-ms))}]
    (datom/transact! conn [ent])
    (assoc snap :basis-t bt)))

(defn snapshots
  "List persisted component snapshots from Datom for the system or component `k`."
  ([tracker] (snapshots tracker nil))
  ([tracker k]
   (let [db (datom/db (:conn tracker))
         sid (:sys-id tracker)
         eids (vec (datom/eids-by db :rig.snap/sys sid))
         rows (if (seq eids) (datom/pull-many db '[*] eids) [])
         filtered (if (some? k) (filter #(= k (:rig.snap/key %)) rows) rows)]
     (vec (sort-by #(or (:rig.snap/at %) 0)
                   (map (fn [s]
                          {:id (:rig.snap/id s)
                           :key (:rig.snap/key s)
                           :digest (:rig.snap/digest s)
                           :state (:rig.snap/state s)
                           :config (:rig.snap/config s)
                           :basis-t (:rig.snap/basis-t s)
                           :at (:rig.snap/at s)})
                        filtered))))))

(defn get-snapshot
  "Fetch a persisted component snapshot by `snap-id` from Datom."
  [tracker snap-id]
  (let [db (datom/db (:conn tracker))
        s (datom/entity db [:rig.snap/id snap-id])]
    (when s
      {:id (:rig.snap/id s)
       :key (:rig.snap/key s)
       :digest (:rig.snap/digest s)
       :state (:rig.snap/state s)
       :config (:rig.snap/config s)
       :basis-t (:rig.snap/basis-t s)
       :at (:rig.snap/at s)})))

(defn- status-from-db [db sid]
  (let [eids (datom/eids-by db :rig.comp/sys sid)
        comps (if (seq eids) (datom/pull-many db '[*] (vec eids)) [])
        sorted (vec (sort-by #(pr-str (:rig.comp/key %)) comps))
        counts (reduce (fn [acc c]
                         (let [st (:rig.comp/state c)]
                           (assoc acc st (inc (or (get acc st) 0)))))
                       {}
                       sorted)]
    {:sys-id sid
     :basis-t (datom/basis-t db)
     :total (count sorted)
     :counts counts
     :components (mapv (fn [c]
                         {:key (:rig.comp/key c)
                          :state (:rig.comp/state c)
                          :hash (:rig.comp/hash c)
                          :realm (when (and (:rig.comp/realm c) (>= (:rig.comp/realm c) 0))
                                   (:rig.comp/realm c))
                          :restarts (:rig.comp/restarts c)
                          :ms (:rig.comp/ms c)
                          :deps (:rig.comp/deps c)})
                       sorted)}))

(defn status
  "Read the current component topology snapshot and state counts from Datom."
  [tracker]
  (status-from-db (datom/db (:conn tracker)) (:sys-id tracker)))

(defn basis-t
  "Return the current Datom transaction basis `t` for `tracker`."
  [tracker]
  (datom/basis-t (datom/db (:conn tracker))))

(defn as-of
  "Time-travel query: return the exact system topology `status` as it existed
   at historical Datom transaction `t`."
  [tracker t]
  (status-from-db (datom/as-of (datom/db (:conn tracker)) t) (:sys-id tracker)))

(defn components-by-state
  "Query components in `state-kw` via the composite tuple AVET index `:rig.comp/sys+state`."
  [tracker state-kw]
  (let [db (datom/db (:conn tracker))
        eids (vec (datom/eids-by db :rig.comp/sys+state [(:sys-id tracker) state-kw]))]
    (if (seq eids)
      (mapv :rig.comp/key (datom/pull-many db '[:rig.comp/key] eids))
      [])))

(defn component-changes
  "Return the full Datom assertion/retraction change trail for component `k`'s
   attribute `attr` (default `:rig.comp/state`)."
  ([tracker k] (component-changes tracker k :rig.comp/state))
  ([tracker k attr]
   (let [db (datom/db (:conn tracker))
         ent (datom/entity db [:rig.comp/id (comp-id (:sys-id tracker) k)])]
     (if ent
       (vec (datom/changes db (:db/id ent) attr))
       []))))

(defn history
  "Read chronological lifecycle event history for the whole system or component `k`."
  ([tracker] (history tracker nil))
  ([tracker k]
   (let [db (datom/db (:conn tracker))
         sid (:sys-id tracker)
         eids (datom/eids-by db :rig.event/sys sid)
         evs (if (seq eids) (datom/pull-many db '[*] (vec eids)) [])
         filtered (if (some? k)
                    (filter #(= k (:rig.event/key %)) evs)
                    evs)]
     (vec (sort-by #(or (:rig.event/at %) 0)
                   (map (fn [e]
                          {:id (:rig.event/id e)
                           :key (:rig.event/key e)
                           :kind (:rig.event/kind e)
                           :details (:rig.event/details e)
                           :at (:rig.event/at e)})
                        filtered))))))

(defn- summary-counts [gb-state]
  (reduce-kv (fn [acc k v]
               (if (and (keyword? k) (> (or (:count v) 0) 0))
                 (assoc acc k (:count v))
                 acc))
             {}
             (or (:groups gb-state) {})))

(defn watch!
  "Subscribe to zero-polling O(Delta) DBSP system topology & lifecycle event deltas.
   Invokes `(callback {:seq :sys-id :components [...] :events [...] :counts {...}})`.
   Returns `{:close! (fn [] :ok) :counts (fn [] {...})}`."
  [tracker callback]
  (let [conn (:conn tracker)
        sid (:sys-id tracker)
        db0 (datom/db conn)
        eids0 (vec (datom/eids-by db0 :rig.comp/sys sid))
        init-comps (if (seq eids0) (vec (datom/pull-many db0 '[*] eids0)) [])
        dbsp-s (dbsp/create-stream init-comps COMP-COLS :db/id)
        gb (dbsp/create-group-by init-comps
                                 :db/id
                                 (fn [e] (or (:rig.comp/state e) :unknown))
                                 (fn [_] 1)
                                 (fn [e] (= sid (:rig.comp/sys e))))
        seq-ctr (atom 0)
        closed? (atom false)
        parent (ec.system.process/self)
        ready-tag (ec.system.process/make-ref)
        stop-tag :rig.state/stop
        handle-tx!
        (fn [tx-datoms]
          (when-not @closed?
            (let [deltas (dbsp/tx-datoms->deltas tx-datoms)]
              (when (seq deltas)
                (let [tx-res (dbsp/transact-deltas! dbsp-s deltas)
                      changed (vec (:changed-eids tx-res))
                      by-id (:by-id @(:state dbsp-s))]
                  (dbsp/apply-group-by-deltas! gb (:changed-eids tx-res) by-id)
                  (let [db (datom/db conn)
                        ents (if (seq changed) (datom/pull-many db '[*] changed) [])
                        comps (->> ents
                                   (filter #(= sid (:rig.comp/sys %)))
                                   (mapv (fn [c] {:key (:rig.comp/key c)
                                                  :state (:rig.comp/state c)
                                                  :restarts (:rig.comp/restarts c)})))
                        evs (->> ents
                                 (filter #(= sid (:rig.event/sys %)))
                                 (mapv (fn [e] {:key (:rig.event/key e)
                                                :kind (:rig.event/kind e)
                                                :details (:rig.event/details e)
                                                :at (:rig.event/at e)})))]
                    (when (or (seq comps) (seq evs))
                      (try
                        (callback {:seq (swap! seq-ctr inc)
                                   :sys-id sid
                                   :components comps
                                   :events evs
                                   :counts (summary-counts @(:state gb))})
                        (catch _ nil)))))))))
        pid (spawn
             (fn []
               (dconn/listen! conn {:attrs WATCHED-ATTRS})
               (ec.system.process/send parent [ready-tag :ready])
               (loop []
                 (let [cont?
                       (receive
                         [t] :when (= t stop-tag) false
                         [:datom/tx _basis tx-datoms] (do (try (handle-tx! tx-datoms) (catch _ nil)) true)
                         _ true)]
                   (when cont? (recur))))
               (try (dconn/unlisten! conn) (catch _ nil))))
        _ (receive
            [t :ready] :when (= t ready-tag) :ok
            (after 2000 :timeout))
        handle {:pid pid
                :counts (fn [] (summary-counts @(:state gb)))
                :close! (fn []
                          (when-not @closed?
                            (reset! closed? true)
                            (try (dconn/unlisten! conn pid) (catch _ nil))
                            (let [mref (try (Process/monitor pid) (catch _ nil))]
                              (try (ec.system.process/send pid [stop-tag]) (catch _ nil))
                              (when mref
                                (receive
                                  [:DOWN r :process _ _] :when (= r mref) :ok
                                  (after 2000 :timeout))
                                (try (Process/demonitor mref [:flush]) (catch _ nil)))))
                          :ok)}]
    (swap! (:watchers tracker) conj handle)
    handle))
