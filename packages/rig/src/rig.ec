;; rig — Pure-Enchant Dependency Injection & Lifetime Management
;;
;; Data-driven system blueprints with Integrant 1.0 expansion & composite keys,
;; Donut extensible signals & local-ref groups, Aero env/profile expressions,
;; Realm-isolated lifetimes, DAG-aware OTP fiber supervision, capability-scoped
;; injection, Datom/DBSP live introspection, CL restarts, and DST simulation.

(ns ^:native rig
  "Data-driven dependency injection, supervision, live reload, and scoped lifetimes."
  (:require [auth.biscuit.crypto :as bc]
            [rig.graph :as graph]
            [rig.signal :as sig]
            [rig.supervisor :as sup]
            [rig.state :as state]
            [rig.sim :as sim]
            [rig.cluster :as cluster]))

;; ── Blueprint Constructors & Slicing ─────────────────────────────────────────

(defn ref
  "Reference component `k`, optionally extracting a nested `path`."
  [k & path]
  (apply graph/ref k path))

(defn local-ref
  "Reference sibling component `k` inside the enclosing `group`."
  [k & path]
  (apply graph/local-ref k path))

(defn refset
  "Collect all component instances whose keys derive from `k` (`derive`/`isa?`)."
  [k]
  (graph/refset k))

(defn cap
  "Capability-attenuated reference to component `k` under `cap-spec`."
  [k cap-spec & path]
  (apply graph/cap k cap-spec path))

(defn group
  "Encapsulate a reusable sub-graph wired internally via `local-ref`."
  [members]
  (graph/group members))

(defn env
  "Read environment variable `var-name` at expand time with optional `default` and coercion."
  ([var-name] (graph/env var-name))
  ([var-name default] (graph/env var-name default))
  ([var-name default coerce] (graph/env var-name default coerce)))

(defn profile
  "Select a config value by active `:profile` (falls back to `:default`)."
  [profiles-map]
  (graph/profile profiles-map))

(defn disabled
  "Mark a component disabled so it is omitted during expansion or override."
  []
  (graph/disabled))

(defn replace-val
  "Wrap `value` so `override` replaces rather than deep-merging."
  [value]
  (graph/replace-val value))

(defn override
  "Deep-merge `overrides` onto `config`."
  [config overrides]
  (graph/override config overrides))

(defn only
  "Slice `config` down to `target-keys` and their transitive dependencies."
  ([config target-keys] (graph/only config target-keys))
  ([config target-keys opts] (graph/only config target-keys opts)))

(defn except
  "Remove `drop-keys` and any downstream dependents from `config`."
  ([config drop-keys] (graph/except config drop-keys))
  ([config drop-keys opts] (graph/except config drop-keys opts)))

;; ── Declarative Registration ─────────────────────────────────────────────────

(defn defcomponent
  "Register a reusable component specification under key `k`."
  [k spec]
  (sig/defcomponent k spec))

(defn defmodule
  "Register a macro-like config expansion module under key `k`."
  [k expand-fn]
  (graph/defmodule k expand-fn))

(defn defsignal
  "Register a custom lifecycle signal `sig-kw` with traversal `:order`."
  ([sig-kw] (sig/defsignal sig-kw))
  ([sig-kw spec] (sig/defsignal sig-kw spec)))

;; ── Pre-Flight Validation & Speculative Planning ─────────────────────────────

(defn expand
  "Expand modules, groups, `local-ref`, `env`, and `profile` expressions in `config`."
  ([config] (graph/expand config))
  ([config opts] (graph/expand config opts)))

(defn check
  "Statically validate `config` for missing refs, cycles, and component schemas."
  ([config] (check config {}))
  ([config opts]
   (let [schemas (merge (sig/registered-schemas) (or (:schemas opts) {}))]
     (graph/check config (assoc opts :schemas schemas)))))

(defn plan
  "Preview the minimal O(Delta) transition from running `handle` to `new-config`."
  ([handle new-config] (plan handle new-config {}))
  ([handle new-config opts]
   (let [sys @(:sys-atom handle)
         eff-opts (merge (:opts sys) opts)
         new-exp (graph/expand new-config eff-opts)]
     (sig/plan-delta sys new-exp eff-opts))))

;; ── Live System Lifecycle ────────────────────────────────────────────────────

(defn- needs-supervisor? [sys opts]
  (or (:supervise? opts)
      (boolean (some #(let [s (:supervise (get (:specs sys) %))]
                        (and (some? s) (not= s :none)))
                     (:order sys)))))

(defn start!
  "Expand and boot `config` (parallel M:N fibers across independent DAG levels),
   attaching Datom topology tracking and DAG-aware OTP supervision when enabled.

   `opts`:
     :profile       — active profile keyword (default :dev)
     :env           — optional env map override
     :parallel?     — boot independent DAG levels concurrently (default true)
     :datom?        — track live topology & history in Datom (default true)
     :conn          — optional existing Datom connection
     :supervise?    — force OTP supervisor fiber on (auto-enabled if any component sets :supervise)
     :max-restarts  — supervisor restart intensity limit (default 5)
     :window-ms     — supervisor intensity window in ms (default 60000)
     :root-keypair  — optional Ed25519 keypair for `cap` Biscuit tokens"
  ([config] (start! config {}))
  ([config opts]
   (let [kp (or (:root-keypair opts) (bc/keypair))
         eff-opts (assoc opts :root-keypair kp)
         exp (graph/expand config eff-opts)
         sys (sig/start-graph! exp eff-opts)
         sys-atom (atom sys)
         datom? (if (contains? opts :datom?) (boolean (:datom? opts)) true)
         tracker (when datom?
                   (let [tr (state/open! {:conn (:conn opts)
                                          :dir (:state-dir opts)
                                          :sys-id (:sys-id opts)})]
                     (state/record-system! tr sys)
                     (doseq [k (:order sys)]
                       (state/record-event! tr k (or (get-in sys [:statuses k :state]) :started)
                                            {:ms (get-in sys [:statuses k :ms])}))
                     tr))
         sup-handle (when (needs-supervisor? sys opts)
                      (sup/start-supervisor!
                       sys-atom
                       {:default-strategy (or (:default-strategy opts) :rest-for-one)
                        :max-restarts (:max-restarts opts)
                        :window-ms (:window-ms opts)
                        :on-escalate (:on-escalate opts)
                        :on-event (fn [ev]
                                    (when tracker
                                      (state/record-system! tracker @sys-atom)
                                      (state/record-event! tracker (:key ev) (:type ev) ev)))}))]
     {:rig/handle true
      :sys-atom sys-atom
      :tracker tracker
      :supervisor sup-handle
      :root-keypair kp
      :opts eff-opts})))

(defn sync!
  "Apply a minimal O(Delta) hot-reload from running `handle` to `new-config`.
   Unchanged components stay hot; reloadable components update in place."
  ([handle new-config] (sync! handle new-config {}))
  ([handle new-config opts]
   (let [cur @(:sys-atom handle)
         eff-opts (merge (:opts handle) opts)
         new-exp (graph/expand new-config eff-opts)
         nxt (sig/reconcile! cur new-exp eff-opts)]
     (reset! (:sys-atom handle) nxt)
     (when-let [tr (:tracker handle)]
       (state/record-system! tr nxt)
       (let [lp (:last-plan nxt)]
         (doseq [k (:reloaded lp)] (state/record-event! tr k :reloaded {}))
         (doseq [k (:restarted lp)] (state/record-event! tr k :restarted {}))
         (doseq [k (:start lp)] (state/record-event! tr k :started {}))
         (doseq [k (:stop lp)] (state/record-event! tr k :stopped {}))))
     (assoc handle :last-plan (:last-plan nxt)))))

(defn stop!
  "Stop the supervisor, stop all components in reverse topological order,
   reap all isolated Realms, and close the Datom state tracker."
  [handle]
  (when handle
    (when (:supervisor handle)
      (sup/stop-supervisor! (:supervisor handle)))
    (let [stopped (sig/stop-graph! @(:sys-atom handle))]
      (reset! (:sys-atom handle) stopped)
      (when-let [tr (:tracker handle)]
        (state/record-system! tr stopped)
        (state/close! tr))))
  :ok)

(defn signal!
  "Broadcast signal `sig-kw` (`:health`, `:suspend`, `:resume`, or custom `defsignal`)
   across running `handle`. Returns `{:signal sig-kw :results {k v}}`."
  ([handle sig-kw] (signal! handle sig-kw {}))
  ([handle sig-kw args]
   (let [r (sig/send-signal! @(:sys-atom handle) sig-kw args)]
     (reset! (:sys-atom handle) (:system r))
     (when-let [tr (:tracker handle)]
       (state/record-event! tr :rig/system sig-kw {:results (:results r)}))
     {:signal (:signal r) :results (:results r)})))

;; ── Accessors, Introspection & Supervision ───────────────────────────────────

(defn instance
  "Return the live instance for component `k` in `handle`."
  [handle k]
  (get-in @(:sys-atom handle) [:instances k]))

(defn instances
  "Return the full `{k instance}` map of running components in `handle`."
  [handle]
  (:instances @(:sys-atom handle)))

(defn status
  "Return live topology status and state counts for `handle`."
  [handle]
  (if-let [tr (:tracker handle)]
    (state/status tr)
    (let [sys @(:sys-atom handle)]
      {:total (count (:order sys))
       :components (mapv (fn [k] {:key k :state (get-in sys [:statuses k :state])})
                         (:order sys))})))

(defn history
  "Return chronological bitemporal lifecycle event history for `handle` (or component `k`)."
  ([handle] (when-let [tr (:tracker handle)] (state/history tr)))
  ([handle k] (when-let [tr (:tracker handle)] (state/history tr k))))

(defn watch!
  "Subscribe to zero-polling O(Delta) DBSP system state & event deltas on `handle`."
  [handle callback]
  (if-let [tr (:tracker handle)]
    (state/watch! tr callback)
    (throw (ex-info "rig/watch! requires :datom? true (the default)" {:type :rig/no-tracker}))))

(defn notify-crash!
  "Report a crash on component `k` to `handle`'s DAG-aware OTP supervisor."
  ([handle k] (notify-crash! handle k :crash))
  ([handle k reason]
   (if-let [s (:supervisor handle)]
     (sup/notify-crash! s k reason)
     (throw (ex-info "system has no active supervisor; pass :supervise? true or set :supervise on a component"
                     {:type :rig/no-supervisor :key k})))))

;; ── Scoped Child Systems & Testing Helpers ───────────────────────────────────

(defn scope!
  "Start a child rig system `child-config` that can `ref` / `cap` components
   from `parent-handle`. Stopping the child never stops parent components."
  ([parent-handle child-config] (scope! parent-handle child-config {}))
  ([parent-handle child-config opts]
   (let [psys @(:sys-atom parent-handle)]
     (start! child-config
             (merge opts
                    {:parent-instances (:instances psys)
                     :parent-specs (:specs psys)
                     :root-keypair (:root-keypair parent-handle)})))))

(defmacro with-system
  "Start a rig system bound to `sym`, execute `body`, and guarantee `stop!`
   (including Realm reaps) on exit."
  [[sym config & [opts]] & body]
  `(let [~sym (rig/start! ~config ~(or opts {}))]
     (try
       ~@body
       (finally
         (rig/stop! ~sym)))))

(defmacro with-scope
  "Start a scoped child rig inheriting refs from `parent`, execute `body`, and
   guarantee clean child teardown on exit."
  [[sym parent child-config & [opts]] & body]
  `(let [~sym (rig/scope! ~parent ~child-config ~(or opts {}))]
     (try
       ~@body
       (finally
         (rig/stop! ~sym)))))

(defn simulate
  "Run deterministic fault-injection simulation over `config` (see `rig.sim/simulate`)."
  ([config] (sim/simulate config))
  ([config opts] (sim/simulate config opts)))

;; ── Distributed Multi-Node Cluster (TCP Term-RPC, Biscuit & 2PC) ─────────────

(defn start-cluster!
  "Boot a multi-node distributed rig cluster from one blueprint using `:rig/node`
   placements, injecting Ed25519 Biscuit-signed TCP proxies for cross-node refs."
  ([config] (cluster/start-cluster! config))
  ([config opts] (cluster/start-cluster! config opts)))

(defn stop-cluster!
  "Gracefully shut down every node in a distributed `cluster`."
  [cluster]
  (cluster/stop-cluster! cluster))

(defn cluster-sync!
  "Atomically roll out `new-config` across all cluster nodes via choreography-projected 2PC."
  ([cluster new-config] (cluster/cluster-sync! cluster new-config))
  ([cluster new-config opts] (cluster/cluster-sync! cluster new-config opts)))

(defn cluster-signal!
  "Broadcast signal `sig-kw` across all nodes in `cluster` over TCP RPC."
  ([cluster sig-kw] (cluster/cluster-signal! cluster sig-kw))
  ([cluster sig-kw args] (cluster/cluster-signal! cluster sig-kw args)))

(defn cluster-health
  "Probe every node in `cluster` over live TCP RPC."
  ([cluster] (cluster/cluster-health cluster))
  ([cluster timeout-ms] (cluster/cluster-health cluster timeout-ms)))

(defn call-remote!
  "Invoke operation `op` on a cross-node remote proxy with Biscuit verification."
  ([proxy op] (cluster/call-remote! proxy op))
  ([proxy op args] (cluster/call-remote! proxy op args))
  ([proxy op args timeout-ms] (cluster/call-remote! proxy op args timeout-ms)))

(defn join-node!
  "Dynamically join a new node `node-id` into a running `cluster` by `:role`
   with zero code changes and zero restarts of existing nodes."
  ([cluster node-id] (cluster/join-node! cluster node-id))
  ([cluster node-id opts] (cluster/join-node! cluster node-id opts)))

(defn leave-node!
  "Gracefully remove and stop `node-id` from a running `cluster`."
  [cluster node-id]
  (cluster/leave-node! cluster node-id))
