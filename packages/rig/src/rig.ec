;; rig — Pure-Enchant Dependency Injection & Lifetime Management
;;
;; Data-driven system blueprints with Integrant 1.0 expansion & composite keys,
;; Donut extensible signals & local-ref groups, Aero env/profile expressions,
;; Realm-isolated lifetimes, DAG-aware OTP fiber supervision, capability-scoped
;; injection, Datom/DBSP live introspection, component freezing & snapshots,
;; HLC causal tracing, CL restarts, DST simulation, and dynamic TCP clusters.

(ns ^:native rig
  "Data-driven dependency injection, supervision, freezing, tracing, and clusters."
  (:require [auth.biscuit.crypto :as bc]
            [rig.graph :as graph]
            [rig.signal :as sig]
            [rig.supervisor :as sup]
            [rig.state :as state]
            [rig.trace :as rtrace]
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

;; ── Live System Lifecycle (Local & Cluster) ──────────────────────────────────

(defn- needs-supervisor? [sys opts]
  (or (:supervise? opts)
      (boolean (some #(let [s (:supervise (get (:specs sys) %))]
                        (and (some? s) (not= s :none)))
                     (:order sys)))))

(defn start!
  "Expand and boot `config` (parallel M:N fibers across independent DAG levels),
   attaching Datom topology tracking, HLC causal tracing, and DAG-aware OTP
   supervision when enabled.

   `opts`:
     :profile       — active profile keyword (default :dev)
     :env           — optional env map override
     :parallel?     — boot independent DAG levels concurrently (default true)
     :datom?        — track live topology, snapshots & history in Datom (default true)
     :state-dir     — optional directory for durable ECR2 Datom storage
     :conn          — optional existing Datom connection (shared with app DB)
     :trace?        — enable HLC causal tracing (default true)
     :node-id       — local node keyword for causal traces (default :local)
     :supervise?    — force OTP supervisor fiber on (auto-enabled if any component sets :supervise)
     :max-restarts  — supervisor restart intensity limit (default 5)
     :window-ms     — supervisor intensity window in ms (default 60000)
     :root-keypair  — optional Ed25519 keypair for `cap` Biscuit tokens"
  ([config] (start! config {}))
  ([config opts]
   (let [kp (or (:root-keypair opts) (bc/keypair))
         node-id (or (:node-id opts) :local)
         trace? (if (contains? opts :trace?) (boolean (:trace? opts)) true)
         tracer (when trace? (rtrace/new-tracer [node-id]))
         plugins (if tracer
                   (conj (vec (or (:plugins opts) [])) (rtrace/trace-plugin tracer node-id))
                   (vec (or (:plugins opts) [])))
         eff-opts (assoc opts :root-keypair kp :plugins plugins :node-id node-id)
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
                                      (state/record-event! tracker (:key ev) (:type ev) ev))
                                    (when tracer
                                      (rtrace/record! tracer
                                                      {:node node-id
                                                       :key (:key ev)
                                                       :op (:type ev)
                                                       :payload ev
                                                       :error (when (contains? #{:recovery-failed :escalated} (:type ev))
                                                                (:reason ev))})))}))]
     {:rig/handle true
      :sys-atom sys-atom
      :tracker tracker
      :tracer tracer
      :node-id node-id
      :supervisor sup-handle
      :root-keypair kp
      :opts eff-opts})))

(defn sync!
  "Apply a minimal O(Delta) hot-reload to a local system OR an atomic 2PC rollout
   across a distributed cluster. Unchanged and frozen components stay untouched.

   Optional `opts`:
     :force?             — bypass frozen pinning and reconcile frozen components too
     :confirm-timeout-ms — ecinit-style Magic Rollback! Returns `:confirm-token` and
                           `:confirm!` fn; if unconfirmed before the deadline, Rig
                           automatically rolls back to the previous config."
  ([handle new-config] (sync! handle new-config {}))
  ([handle new-config opts]
   (if (:rig/cluster? handle)
     (cluster/cluster-sync! handle new-config opts)
     (let [cur @(:sys-atom handle)
           prev-exp (:config cur)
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
       (if-let [ct-ms (:confirm-timeout-ms opts)]
         (let [tok (str "sw-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 4)))
               switch-state (atom {:status :pending})
               rolled-back? (atom false)
               timer-pid
               (spawn
                (fn []
                  (let [outcome (receive
                                  :confirmed :confirmed
                                  (after ct-ms :timeout))]
                    (when (= outcome :timeout)
                      (let [res (swap! switch-state
                                       (fn [s]
                                         (if (= :pending (:status s))
                                           {:status :expired :won? true}
                                           (assoc s :won? false))))]
                        (when (:won? res)
                          (try
                            (let [cur-sys @(:sys-atom handle)]
                              (when (seq (:instances cur-sys))
                                (let [rb (sig/reconcile! cur-sys prev-exp (assoc (:opts handle) :force? true))]
                                  (reset! (:sys-atom handle) rb)
                                  (reset! rolled-back? true)
                                  (when-let [tr (:tracker handle)]
                                    (state/record-system! tr rb)
                                    (state/record-event! tr :rig/system :magic-rollback {:token tok}))
                                  (when-let [tracer (:tracer handle)]
                                    (rtrace/record! tracer {:node (:node-id handle)
                                                            :key :rig/system
                                                            :op :magic-rollback
                                                            :payload {:token tok :timeout-ms ct-ms}})))))
                            (catch _ nil))))))))]
           (assoc handle
                  :last-plan (:last-plan nxt)
                  :confirm-token tok
                  :rolled-back? rolled-back?
                  :confirm! (fn []
                              (let [res (swap! switch-state
                                               (fn [s]
                                                 (if (= :pending (:status s))
                                                   {:status :confirmed :won? true}
                                                   (assoc s :won? false))))
                                    ok? (boolean (:won? res))]
                                (when ok?
                                  (try (ec.system.process/send timer-pid :confirmed) (catch _ nil)))
                                (when (and ok? (:tracer handle))
                                  (rtrace/record! (:tracer handle)
                                                  {:node (:node-id handle)
                                                   :key :rig/system
                                                   :op :switch-confirmed
                                                   :payload {:token tok}}))
                                {:confirmed? ok? :token tok}))))
         (assoc handle :last-plan (:last-plan nxt)))))))

(defn stop!
  "Stop a local system (supervisor, components in reverse topological order,
   isolated Realms, Datom store) OR gracefully shut down every node in a cluster."
  [handle]
  (cond
    (nil? handle) :ok
    (:rig/cluster? handle) (cluster/stop-cluster! handle)
    :else
    (do
      (when (:supervisor handle)
        (sup/stop-supervisor! (:supervisor handle)))
      (let [stopped (sig/stop-graph! @(:sys-atom handle))]
        (reset! (:sys-atom handle) stopped)
        (when-let [tr (:tracker handle)]
          (state/record-system! tr stopped)
          (state/close! tr)))
      :ok)))

(defn signal!
  "Broadcast signal `sig-kw` (`:health`, `:suspend`, `:resume`, or custom `defsignal`)
   across a local system OR across all nodes in a distributed cluster."
  ([handle sig-kw] (signal! handle sig-kw {}))
  ([handle sig-kw args]
   (if (:rig/cluster? handle)
     (cluster/cluster-signal! handle sig-kw args)
     (let [r (sig/send-signal! @(:sys-atom handle) sig-kw args)]
       (reset! (:sys-atom handle) (:system r))
       (when-let [tr (:tracker handle)]
         (state/record-event! tr :rig/system sig-kw {:results (:results r)}))
       {:signal (:signal r) :results (:results r)}))))

;; ── Component Freezing & Content-Addressed Snapshots ─────────────────────────

(defn freeze!
  "Freeze component `k` in place, capturing a content-addressed SHA-256 snapshot
   in Datom, pinning `k` against `sync!` restarts (unless `:force? true`) and
   supervisor restarts, and rejecting incoming cluster RPCs with `{:error :frozen}`.

   Works on both local handles `(freeze! sys :db opts)` and clusters
   `(freeze! cluster :data-1 :db opts)`."
  ([handle k] (freeze! handle k {}))
  ([handle a b]
   (if (:rig/cluster? handle)
     (cluster/cluster-freeze! handle a b {})
     (let [r (sig/freeze-one! @(:sys-atom handle) a b)
           snap (:snapshot r)]
       (reset! (:sys-atom handle) (:system r))
       (when-let [tr (:tracker handle)]
         (state/record-system! tr (:system r))
         (state/record-snapshot! tr snap)
         (state/record-event! tr a :frozen {:snapshot-id (:id snap) :digest (:digest snap)}))
       {:ok true :key a :frozen? true :snapshot snap})))
  ([cluster node-id k opts]
   (cluster/cluster-freeze! cluster node-id k opts)))

(defn thaw!
  "Thaw a frozen component `k` back into live `:started` state, optionally
   restoring from a saved `:snapshot` (snapshot map or snapshot-id string).

   Works on both local handles `(thaw! sys :db opts)` and clusters
   `(thaw! cluster :data-1 :db opts)`."
  ([handle k] (thaw! handle k {}))
  ([handle a b]
   (if (:rig/cluster? handle)
     (cluster/cluster-thaw! handle a b {})
     (let [snap-opt (:snapshot b)
           resolved-b (if (and (string? snap-opt) (:tracker handle)
                               (nil? (get-in @(:sys-atom handle) [:snapshots snap-opt])))
                        (if-let [saved (state/get-snapshot (:tracker handle) snap-opt)]
                          (assoc b :snapshot saved)
                          b)
                        b)
           r (sig/thaw-one! @(:sys-atom handle) a resolved-b)]
       (reset! (:sys-atom handle) (:system r))
       (when-let [tr (:tracker handle)]
         (state/record-system! tr (:system r))
         (state/record-event! tr a :started {:thawed-from (:thawed-from r)}))
       {:ok true :key a :frozen? false :instance (:instance r) :thawed-from (:thawed-from r)})))
  ([cluster node-id k opts]
   (cluster/cluster-thaw! cluster node-id k opts)))

(defn snapshot
  "Capture a portable SHA-256 snapshot of component `k` (persisting it in Datom
   when enabled), or fetch a previously saved snapshot by `snap-id`."
  ([handle k]
   (let [snap (sig/snapshot-one @(:sys-atom handle) k)]
     (swap! (:sys-atom handle) assoc-in [:snapshots (:id snap)] snap)
     (if-let [tr (:tracker handle)]
       (state/record-snapshot! tr snap)
       snap)))
  ([handle k snap-id]
   (or (get-in @(:sys-atom handle) [:snapshots snap-id])
       (when-let [tr (:tracker handle)]
         (state/get-snapshot tr snap-id)))))

;; ── Accessors, Introspection, Causal Tracing & Supervision ───────────────────

(defn instance
  "Return live component instance(s):
     `(instance sys)`               — map of all local instances
     `(instance sys k)`             — single local instance `k`
     `(instance cluster node-id k)` — component `k` on cluster `node-id`"
  ([handle]
   (:instances @(:sys-atom handle)))
  ([handle k]
   (get-in @(:sys-atom handle) [:instances k]))
  ([cluster node-id k]
   (cluster/node-instance cluster node-id k)))

(defn status
  "Return live topology status (local system) OR cluster-wide TCP health status."
  [handle]
  (if (:rig/cluster? handle)
    (cluster/cluster-health handle)
    (if-let [tr (:tracker handle)]
      (state/status tr)
      (let [sys @(:sys-atom handle)]
        {:total (count (:order sys))
         :components (mapv (fn [k] {:key k :state (get-in sys [:statuses k :state])})
                           (:order sys))}))))

(defn history
  "Return chronological bitemporal lifecycle event history for `handle` (or component `k`)."
  ([handle] (when-let [tr (:tracker handle)] (state/history tr)))
  ([handle k] (when-let [tr (:tracker handle)] (state/history tr k))))

(defn trace
  "Return the globally HLC-ordered causal trace timeline for a local system OR
   a distributed cluster. Optional `opts`: `:node`, `:key`, `:op`, `:error?`, `:since-eid`, `:limit`."
  ([handle] (trace handle {}))
  ([handle opts]
   (if (:rig/cluster? handle)
     (cluster/cluster-trace handle opts)
     (rtrace/events (:tracer handle) opts))))

(defn trace-event!
  "Record a custom application event into `handle`'s HLC causal trace (linked
   automatically to component `k`'s causal ancestry). Returns the recorded event."
  ([handle op] (trace-event! handle :rig/app op {}))
  ([handle op payload] (trace-event! handle :rig/app op payload))
  ([handle k op payload]
   (let [tracer (:tracer handle)
         node (or (when (map? payload) (:node payload))
                  (when (:rig/cluster? handle) :rig/coordinator)
                  (:node-id handle)
                  :local)]
     (rtrace/record! tracer
                     (cond-> {:node node
                              :key k
                              :op op
                              :payload (if (map? payload) (dissoc payload :node :parent :error) payload)}
                       (and (map? payload) (contains? payload :parent)) (assoc :parent (:parent payload))
                       (and (map? payload) (contains? payload :error)) (assoc :error (:error payload)))))))

(defn explain
  "Walk backward along HLC causal `:parent` links from `target` (an integer `:eid`
   or event map) across components and cluster nodes to its exact root cause."
  [handle target]
  (if (:rig/cluster? handle)
    (cluster/cluster-explain handle target)
    (rtrace/explain (:tracer handle) target)))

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
   or dynamic `:rig/role` placements, injecting Biscuit-signed HLC-traced TCP proxies."
  ([config] (cluster/start-cluster! config))
  ([config opts] (cluster/start-cluster! config opts)))

(defn join-node!
  "Dynamically join a new node `node-id` into a running `cluster` by `:role`
   with zero code changes and zero restarts of existing nodes."
  ([cluster node-id] (cluster/join-node! cluster node-id))
  ([cluster node-id opts] (cluster/join-node! cluster node-id opts)))

(defn leave-node!
  "Gracefully remove and stop `node-id` from a running `cluster`."
  [cluster node-id]
  (cluster/leave-node! cluster node-id))

(defn call-remote!
  "Invoke operation `op` on a cross-node remote proxy with Biscuit verification
   and automatic cross-node HLC causal trace propagation."
  ([proxy op] (cluster/call-remote! proxy op))
  ([proxy op args] (cluster/call-remote! proxy op args))
  ([proxy op args timeout-ms] (cluster/call-remote! proxy op args timeout-ms)))
