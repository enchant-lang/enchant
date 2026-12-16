(ns ^:native rig.mesh.ops
  "Milestone 24: Epistemic LiveView Push Bridge, Prometheus/EDN Observability
   Telemetry, and Operational Admin Inspection Surface.

   Closes Production Gap 6:
     1. Epistemic Push Bridge (`epistemic-snapshot-frame`, `epistemic-patch-frame`,
        `reconnect-frame`, `reason->badge`) turning `datom.change.dbsp.epistemic`
        views into UI-ready WebSocket/LiveView frames carrying honest uncertainty
        badges (e.g. 'Calendar stale — refreshing') and session-floor catch-up.
     2. Telemetry Collector & Prometheus Exposition (`collect-metrics`,
        `prometheus-text`) reporting WAL bytes, retention safe-reclaim floor,
        Raft term/leader/commit-index, Epistemic DBSP counts, and outbox
        `:pending`/`:uncertain`/`:failed` depths.
     3. Operational Admin Surface (`inspect-outbox`, `health-report`) returning
        actionable `:healthy` / `:degraded` / `:unhealthy` diagnostics."
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.store.durable :as disk]
            [datom.store.retention :as ret]
            [rig.mesh.process :as proc]))

;; ── 1. Epistemic LiveView / Push Subscription Bridge ────────────────────────

(defn reason->badge
  "Map an epistemic uncertainty reason keyword to an honest user-facing UI badge."
  [reason]
  (case reason
    :stale-expired       "Source stale — refreshing"
    :incomplete-coverage "Sync in progress — partial coverage"
    :provider-error      "Upstream provider error — paused"
    :revoked             "Access revoked — reconnect required"
    :unobserved          "Waiting for initial sync"
    "Status uncertain"))

(defn- format-unknown-entries [unknown-map]
  (->> unknown-map
       (map (fn [[row info]]
              (let [reasons (vec (or (:reasons info) []))]
                {:row row
                 :state :unknown
                 :reasons reasons
                 :attrs (vec (or (:attrs info) []))
                 :badge (if (seq reasons)
                          (str/join "; " (map reason->badge reasons))
                          (reason->badge :unknown))})))
       (sort-by #(pr-str (:row %)))
       vec))

(defn epistemic-snapshot-frame
  "Build a full UI push snapshot frame from Epistemic DBSP view `eview`."
  [view-id eview]
  {:op :snapshot
   :view-id view-id
   :basis-t (:basis eview)
   :session-floor (:basis eview)
   :view-status (:view-status eview)
   :present (vec (sort-by pr-str (:present-rows eview)))
   :unknown (format-unknown-entries (:unknown-rows eview))
   :present-count (count (:present-rows eview))
   :unknown-count (count (:unknown-rows eview))})

(defn epistemic-patch-frame
  "Build a minimal incremental UI patch frame from the latest transition of
   Epistemic DBSP view `eview`."
  [view-id eview]
  (let [nu-map (select-keys (:unknown-rows eview) (:newly-unknown eview))]
    {:op :patch
     :view-id view-id
     :basis-t (:basis eview)
     :session-floor (:basis eview)
     :view-status (:view-status eview)
     :added-present (vec (sort-by pr-str (:newly-present eview)))
     :added-unknown (format-unknown-entries nu-map)
     :removed (vec (sort-by pr-str (:newly-absent eview)))
     :present-count (count (:present-rows eview))
     :unknown-count (count (:unknown-rows eview))}))

(defn reconnect-frame
  "Build the right frame for a reconnecting WebSocket/LiveView client that last
   saw `client-basis`:
     - If `client-basis == (:basis eview)` -> `{:op :noop :basis-t ...}`
     - Otherwise -> full consistent `epistemic-snapshot-frame` at the new
       session floor (zero stale HTML, zero lost transitions)."
  [view-id eview client-basis]
  (if (and (int? client-basis) (= client-basis (:basis eview)))
    {:op :noop :view-id view-id :basis-t (:basis eview) :view-status (:view-status eview)}
    (assoc (epistemic-snapshot-frame view-id eview) :reconnected? true :prior-basis client-basis)))

;; ── 2. Structured Metrics & Prometheus Exposition ───────────────────────────

(defn inspect-outbox
  "Summarize durable outbox obligations in `db` by status, returning counts plus
   detailed items requiring operator attention (`:uncertain` and `:failed`)."
  [db]
  (let [all (proc/list-obligations db)
        by-st (group-by :status all)]
    {:total (count all)
     :pending (count (get by-st :pending []))
     :claimed (count (get by-st :claimed []))
     :done (count (get by-st :done []))
     :uncertain (count (get by-st :uncertain []))
     :failed (count (get by-st :failed []))
     :uncertain-items (vec (get by-st :uncertain []))
     :failed-items (vec (get by-st :failed []))}))

(defn collect-metrics
  "Collect structured operational telemetry across optional components in `ctx`:
     :node       node label string (default \"local\")
     :conn       Datom connection (for basis-t, WAL stats, outbox depths)
     :retention  `datom.store.retention` tracker state
     :raft       `datom.replica.raft.net/status` map (or pure Raft state)
     :views      map `{view-id epistemic-view}`"
  [ctx]
  (let [node (or (:node ctx) "local")
        conn (:conn ctx)
        db (when conn (d/db conn))
        wal-stats (when (and conn (map? (:store conn)) (:handle (:store conn)))
                    (try (disk/stats (:store conn)) (catch _ nil)))
        outbox (when db (inspect-outbox db))
        ret-st (:retention ctx)
        raft-st (:raft ctx)
        views (or (:views ctx) {})
        view-metrics (reduce-kv
                       (fn [m vid ev]
                         (assoc m vid {:status (:view-status ev)
                                       :present (count (:present-rows ev))
                                       :unknown (count (:unknown-rows ev))}))
                       {} views)]
    {:node node
     :at (ec.core.time/unix-now :millisecond)
     :basis-t (if db (d/basis-t db) 0)
     :wal-bytes (or (:wal-bytes wal-stats) 0)
     :wal-records (or (:wal-records wal-stats) 0)
     :retention (when ret-st
                  {:used-bytes (:used-bytes ret-st)
                   :max-bytes (:max-bytes ret-st)
                   :safe-reclaim-tx (ret/safe-reclaim-tx ret-st)
                   :active-readers (count (:readers ret-st))
                   :expired-subscribers (count (filter #(= :expired (:status %)) (vals (:subscribers ret-st))))})
     :raft (when raft-st
             {:term (:term raft-st)
              :role (:role raft-st)
              :is-leader (if (= :leader (:role raft-st)) 1 0)
              :commit-index (:commit-index raft-st)
              :last-applied (:last-applied raft-st)
              :snapshot-index (:snapshot-index raft-st)})
     :outbox outbox
     :views view-metrics}))

(defn- prom-line [metric labels val]
  (let [lstr (if (seq labels)
               (str "{" (str/join "," (map (fn [[k v]] (str (name k) "=\"" v "\"")) labels)) "}")
               "")]
    (str metric lstr " " val)))

(defn prometheus-text
  "Render a `collect-metrics` map into standard Prometheus text exposition format."
  [m]
  (let [node (:node m)
        lines (cond-> ["# TYPE datom_basis_t gauge"
                       (prom-line "datom_basis_t" {:node node} (:basis-t m))
                       "# TYPE datom_wal_bytes gauge"
                       (prom-line "datom_wal_bytes" {:node node} (:wal-bytes m))
                       "# TYPE datom_wal_records gauge"
                       (prom-line "datom_wal_records" {:node node} (:wal-records m))]
                (:retention m)
                (into ["# TYPE datom_retention_used_bytes gauge"
                       (prom-line "datom_retention_used_bytes" {:node node} (get-in m [:retention :used-bytes]))
                       "# TYPE datom_retention_safe_reclaim_tx gauge"
                       (prom-line "datom_retention_safe_reclaim_tx" {:node node} (get-in m [:retention :safe-reclaim-tx]))
                       "# TYPE datom_retention_expired_subscribers gauge"
                       (prom-line "datom_retention_expired_subscribers" {:node node} (get-in m [:retention :expired-subscribers]))])

                (:raft m)
                (into ["# TYPE datom_raft_term gauge"
                       (prom-line "datom_raft_term" {:node node} (get-in m [:raft :term]))
                       "# TYPE datom_raft_is_leader gauge"
                       (prom-line "datom_raft_is_leader" {:node node} (get-in m [:raft :is-leader]))
                       "# TYPE datom_raft_commit_index gauge"
                       (prom-line "datom_raft_commit_index" {:node node} (get-in m [:raft :commit-index]))])

                (:outbox m)
                (into ["# TYPE datom_outbox_depth gauge"
                       (prom-line "datom_outbox_depth" {:node node :status "pending"} (get-in m [:outbox :pending]))
                       (prom-line "datom_outbox_depth" {:node node :status "uncertain"} (get-in m [:outbox :uncertain]))
                       (prom-line "datom_outbox_depth" {:node node :status "done"} (get-in m [:outbox :done]))
                       (prom-line "datom_outbox_depth" {:node node :status "failed"} (get-in m [:outbox :failed]))])

                (seq (:views m))
                (into (cons "# TYPE datom_dbsp_rows gauge"
                            (mapcat (fn [[vid vm]]
                                      [(prom-line "datom_dbsp_rows" {:node node :view (name vid) :state "present"} (:present vm))
                                       (prom-line "datom_dbsp_rows" {:node node :view (name vid) :state "unknown"} (:unknown vm))])
                                    (sort-by #(pr-str (first %)) (:views m))))))]
    (str (str/join "\n" lines) "\n")))

;; ── 3. Operational Health Report ────────────────────────────────────────────

(defn health-report
  "Evaluate a `collect-metrics` snapshot and return `{:status :healthy|:degraded|:unhealthy
   :issues [...]}` for readiness/liveness probes and operator dashboards."
  [m]
  (let [issues (cond-> []
                 (and (:outbox m) (pos? (get-in m [:outbox :uncertain] 0)))
                 (conj {:severity :warn :kind :uncertain-outbox
                        :count (get-in m [:outbox :uncertain])})

                 (and (:retention m) (pos? (get-in m [:retention :expired-subscribers] 0)))
                 (conj {:severity :warn :kind :expired-subscribers
                        :count (get-in m [:retention :expired-subscribers])})

                 (some (fn [[_ vm]] (not= :complete (:status vm))) (:views m))
                 (conj {:severity :warn :kind :degraded-epistemic-views
                        :views (vec (keep (fn [[vid vm]] (when (not= :complete (:status vm)) vid)) (:views m)))})

                 (and (:raft m) (nil? (:role (:raft m))))
                 (conj {:severity :error :kind :raft-unavailable}))
        status (cond
                 (some #(= :error (:severity %)) issues) :unhealthy
                 (seq issues) :degraded
                 :else :healthy)]
    {:status status :node (:node m) :issues issues :metrics m}))
