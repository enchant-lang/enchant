(ns ^:native rig.mesh
  "Developer-facing distributed Datom API built on `rig` and `datom`.

   Supervises durable or in-memory Datom nodes as `rig` component fibers with:
     - First-class fenced leases & expiry facts (`datom.lease`, monotonic epochs)
     - Crash-safe disk-backed >16 MiB atomic imports (`datom.store.staging`)
     - Convergent causal anti-entropy replication (`datom.replica.concurrent`)
     - Optional live DBSP causal provenance maintenance (`datom.change.dbsp.provenance`)

   Quick start:
     (def m (mesh/start! {:dir \"/tmp/app\" :schema my-schema
                          :nodes {:east {:role :primary}
                                  :west {:role :replica :needs [:east]}}}))
     (def tok (mesh/acquire-lease! m :east \"orders\" \"east\" 5000))
     (mesh/transact-fenced! m :east tok [{:db/id -1 :order/id \"o-1\"}])
     (mesh/put-register! m :east \"desk-status\" \"open\")
     (mesh/sync-register! m :east :west \"desk-status\")
     (mesh/close! m)"
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.change.dbsp.provenance :as prov]
            [datom.lease :as lease]
            [datom.replica.concurrent :as concurrent]
            [datom.replica.exchange :as exchange]
            [datom.store :as store]
            [datom.store.durable :as disk]
            [datom.store.staging :as staging]
            [rig]
            [rig.mesh.process :as proc]))

(defn- safe-name [k]
  (str/replace (if (keyword? k) (name k) (str k)) #"[^A-Za-z0-9_.-]" "_"))

(defn- merged-schema [user-schema provenance?]
  (let [base (into (into (into (vec lease/schema) concurrent/schema) proc/schema)
                   (if provenance? prov/schema []))
        seen (atom (set (map :db/ident base)))]
    (reduce (fn [acc attr]
              (let [id (:db/ident attr)]
                (if (contains? @seen id)
                  acc
                  (do (swap! seen conj id) (conj acc attr)))))
            base
            (or user-schema []))))

(defn blueprint
  "Compile a distributed mesh topology spec into a plain `rig` blueprint.
   `spec` keys:
     :dir         optional root directory for durable stores (nil = in-memory)
     :schema      optional vector of application Datom schema definitions
     :provenance? optional boolean to attach live DBSP causal provenance per node
     :nodes       map of `{node-key {:role ... :needs [...] :schema [...]}}`"
  [spec]
  (let [root (:dir spec)
        base-schema (or (:schema spec) [])
        prov? (boolean (:provenance? spec))
        nodes (:nodes spec)]
    (when-not (and (map? nodes) (seq nodes))
      (throw (ex-info "rig.mesh/blueprint requires a non-empty :nodes map"
                      {:kind :invalid-topology})))
    (reduce (fn [bp [k cfg]]
              (let [node-dir (when root (str root "/nodes/" (safe-name k)))
                    node-schema (merged-schema (into (vec base-schema) (or (:schema cfg) []))
                                               (or (:provenance? cfg) prov?))]
                (assoc bp k
                       {:kind :value
                        :start 'rig.mesh/start-node
                        :stop 'rig.mesh/stop-node
                        :handle 'rig.mesh/handle-node
                        :needs (vec (or (:needs cfg) []))
                        :node-key k
                        :role (or (:role cfg) :node)
                        :node-dir node-dir
                        :node-schema node-schema
                        :provenance? (boolean (or (:provenance? cfg) prov?))})))
            {}
            nodes)))

;; ── Rig component fiber callbacks ───────────────────────────────────────────

(defn start-node
  "Rig `:value` component `:start` callback. Opens a Datom connection (durable
   when `:node-dir` is set), recovers any interrupted staged import, and
   optionally attaches live DBSP causal provenance maintenance."
  [cfg _inputs]
  (let [dir (:node-dir cfg)
        sch (:node-schema cfg)
        conn (if dir
               (d/connect-with (disk/open dir {:layout :paged-ranges}) sch)
               (d/connect sch))
        _ (staging/recover! conn)
        prov-handle (when (:provenance? cfg)
                      (prov/attach! conn {:refresh? true}))]
    {:node-key (:node-key cfg)
     :role (:role cfg)
     :dir dir
     :conn conn
     :provenance prov-handle}))

(defn stop-node
  "Rig `:value` component `:stop` callback. Stops provenance listener and
   cleanly closes the Datom connection."
  [inst]
  (when-let [p (:provenance inst)]
    ((:stop! p)))
  (d/close! (:conn inst))
  :stopped)

(defn- dispatch-node [inst msg]
  (let [conn (:conn inst)
        op (first msg)]
    (case op
      :db (d/db conn)
      :transact (d/transact! conn (nth msg 1))
      :acquire-lease (lease/acquire! conn (nth msg 1) (nth msg 2) (nth msg 3) (or (nth msg 4) {}))
      :renew-lease (lease/renew! conn (nth msg 1) (nth msg 2) (or (nth msg 3) {}))
      :handoff-lease (lease/handoff! conn (nth msg 1) (nth msg 2) (nth msg 3) (or (nth msg 4) {}))
      :release-lease (lease/release! conn (nth msg 1) (or (nth msg 2) {}))
      :revoke-lease (lease/revoke! conn (nth msg 1) (or (nth msg 2) {}))
      :transact-fenced (lease/transact-fenced! conn (nth msg 1) (nth msg 2) (or (nth msg 3) {}))
      :sweep-expired (lease/sweep-expired! conn (or (nth msg 1) {}))
      :import-stage (staging/commit-stage! conn (nth msg 1) (or (nth msg 2) {}))
      :recover-staging (staging/recover! conn)
      :put-register
      (let [k (nth msg 1)
            v (nth msg 2)
            opts (or (nth msg 3) {})
            snap (concurrent/snapshot! conn k)
            nonce (or (:nonce opts)
                      (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 12) :lower))
            ev (concurrent/edit snap nonce v)]
        (concurrent/accept! conn k ev)
        (concurrent/snapshot! conn k))
      :read-register (concurrent/snapshot! conn (nth msg 1))
      :fetcher (concurrent/fetcher! conn (nth msg 1))
      :pull-register (concurrent/pull! conn (nth msg 1) (nth msg 2))
      :serve-register-unix (exchange/serve-once! conn (nth msg 1) (nth msg 2))
      :pull-register-unix (exchange/pull! conn (nth msg 1) (nth msg 2))
      :step-process (proc/step! conn (nth msg 1) (nth msg 2) (nth msg 3) (nth msg 4) (or (nth msg 5) {}))
      :read-process (proc/read-process (d/db conn) (nth msg 1))
      :read-receipt (proc/read-receipt (d/db conn) (nth msg 1))
      :fire-deadlines (proc/fire-deadlines! conn (nth msg 1) (or (nth msg 2) {}))
      :list-obligations (proc/list-obligations (d/db conn) (or (nth msg 1) {}))
      :dispatch-obligations (proc/dispatch-pending! conn (nth msg 1) (nth msg 2) (or (nth msg 3) {}))
      :read-db
      (let [opts (or (nth msg 1) {})
            mode (or (:consistency opts) :local)
            db0 (d/db conn)
            bt (d/basis-t db0)]
        (case mode
          :local db0
          :session
          (let [floor (or (:min-basis opts) 0)]
            (when (< bt floor)
              (throw (ex-info (str "Session floor not satisfied: need " floor ", observed " bt)
                              {:kind :session-lag :node (:node-key inst) :required floor :observed bt})))
            db0)
          :authoritative
          (let [tok (:lease opts)
                now (if (int? (:now opts)) (:now opts) (ec.core.time/unix-now :millisecond))
                floor (or (:min-basis opts) 0)]
            (when-not (lease/valid-token? tok)
              (throw (ex-info "Authoritative read requires a valid :lease token"
                              {:kind :invalid-lease-token :node (:node-key inst)})))
            (when-not (lease/active? db0 tok now)
              (throw (ex-info (str "Authoritative read refused: lease fenced or expired for " (:resource tok))
                              {:kind :authority-refused :resource (:resource tok)
                               :token tok :current (lease/read-lease db0 (:resource tok)) :now now})))
            (when (< bt floor)
              (throw (ex-info (str "Authoritative read below session floor: need " floor ", observed " bt)
                              {:kind :session-lag :node (:node-key inst) :required floor :observed bt})))
            db0)
          (throw (ex-info (str "Unknown consistency mode: " mode)
                          {:kind :invalid-consistency :mode mode}))))
      :provenance-sync (when-let [p (:provenance inst)] ((:sync! p)) :synced)
      :node-status (let [db (d/db conn)]
                     {:node (:node-key inst)
                      :role (:role inst)
                      :basis-t (d/basis-t db)
                      :durable? (store/durable? (:store conn))
                      :provenance? (some? (:provenance inst))})
      (throw (ex-info (str "Unknown rig.mesh node message: " op) {:kind :unknown-op :op op})))))

(defn handle-node
  "Rig `:value` component `:handle` callback. Executes `msg` safely inside the
   node fiber without crashing the supervisor on application/fencing refusals."
  [inst msg]
  (try
    {:mesh/ok (dispatch-node inst msg)}
    (catch e
      {:mesh/error (ex-message e)
       :mesh/data (or (ex-data e) {})})))

;; ── Developer-facing distributed API ────────────────────────────────────────

(defn- ask-node
  ([m node-key msg] (ask-node m node-key msg 15000))
  ([m node-key msg timeout-ms]
   (let [addr (rig/address (:rig m) node-key)]
     (when (nil? addr)
       (throw (ex-info (str "Mesh node is not running: " node-key)
                       {:kind :node-unavailable :node node-key})))
     (let [res (rig/ask addr msg timeout-ms)]
       (if (and (map? res) (contains? res :mesh/error))
         (throw (ex-info (:mesh/error res) (:mesh/data res)))
         (:mesh/ok res))))))

(defn start!
  "Boot a supervised distributed Datom mesh under `rig`.
   Opts:
     :await-ms  convergence timeout in ms (default 10000)
     :limits    optional rig resource limits map"
  ([spec] (start! spec {}))
  ([spec opts]
   (let [bp (blueprint spec)
         rig-opts (cond-> {:cgroup-root false}
                    (:dir spec) (assoc :dir (str (:dir spec) "/rig"))
                    (:limits opts) (assoc :limits (:limits opts)))
         h (rig/open rig-opts)
         await-ms (or (:await-ms opts) 10000)]
     (try
       (rig/apply! h bp)
       (when-not (rig/await h await-ms)
         (throw (ex-info "Mesh failed to converge before timeout"
                         {:kind :mesh-start-timeout :status (rig/status h)})))
       {:rig h
        :spec spec
        :dir (:dir spec)
        :nodes (vec (sort-by pr-str (keys (:nodes spec))))}
       (catch e
         (try (rig/close! h) (catch _ nil))
         (throw e))))))

(defn close!
  "Stop all mesh nodes leaves-first and cleanly close all Datom stores."
  [m]
  (rig/close! (:rig m)))

(defn status
  "Return `{node-key {:rig-status ... :basis-t ... :durable? ...}}` for every
   node in mesh `m`."
  [m]
  (let [rig-st (rig/status (:rig m))]
    (reduce (fn [acc k]
              (let [st (get rig-st k)]
                (assoc acc k
                       (if (= :up st)
                         (assoc (ask-node m k [:node-status]) :rig-status st)
                         {:node k :rig-status st}))))
            {}
            (:nodes m))))

(defn db
  "Return an O(1) immutable Datom database value from `node-key`."
  [m node-key]
  (ask-node m node-key [:db]))

(defn q
  "Run Datalog `query` against `node-key`'s current immutable database value."
  [m node-key query & inputs]
  (apply d/q query (db m node-key) inputs))

(defn transact!
  "Commit `tx-data` to `node-key`."
  [m node-key tx-data]
  (ask-node m node-key [:transact tx-data]))

(defn acquire-lease!
  "Acquire a native fenced lease with monotonic epoch on `node-key`."
  ([m node-key resource owner ttl-ms]
   (acquire-lease! m node-key resource owner ttl-ms {}))
  ([m node-key resource owner ttl-ms opts]
   (ask-node m node-key [:acquire-lease resource owner ttl-ms opts])))

(defn renew-lease!
  "Extend an active lease token on `node-key` while keeping its epoch."
  ([m node-key token ttl-ms]
   (renew-lease! m node-key token ttl-ms {}))
  ([m node-key token ttl-ms opts]
   (ask-node m node-key [:renew-lease token ttl-ms opts])))

(defn handoff-lease!
  "Atomically transfer an active lease on `node-key` to `new-owner` with a bumped epoch."
  ([m node-key token new-owner ttl-ms]
   (handoff-lease! m node-key token new-owner ttl-ms {}))
  ([m node-key token new-owner ttl-ms opts]
   (ask-node m node-key [:handoff-lease token new-owner ttl-ms opts])))

(defn release-lease!
  "Release `token` on `node-key` while preserving its monotonic epoch."
  ([m node-key token]
   (release-lease! m node-key token {}))
  ([m node-key token opts]
   (ask-node m node-key [:release-lease token opts])))

(defn revoke-lease!
  "Revoke the lease for `resource` on `node-key`, bumping its epoch to fence active holders."
  ([m node-key resource]
   (revoke-lease! m node-key resource {}))
  ([m node-key resource opts]
   (ask-node m node-key [:revoke-lease resource opts])))

(defn transact-fenced!
  "Commit `tx-data` on `node-key` guarded atomically by `token`'s native `:db/fence`."
  ([m node-key token tx-data]
   (transact-fenced! m node-key token tx-data {}))
  ([m node-key token tx-data opts]
   (ask-node m node-key [:transact-fenced token tx-data opts])))

(defn sweep-expired!
  "Sweep expired leases and `:db/expires-at` facts on `node-key`."
  ([m node-key]
   (sweep-expired! m node-key {}))
  ([m node-key opts]
   (ask-node m node-key [:sweep-expired opts])))

(defn import-stage!
  "Atomically commit a sealed disk-backed stage (>16 MiB supported) onto `node-key`,
   optionally fenced by `:lease token` in `opts`."
  ([m node-key stage-or-dir]
   (import-stage! m node-key stage-or-dir {}))
  ([m node-key stage-or-dir opts]
   (let [dir (if (map? stage-or-dir) (:dir stage-or-dir) stage-or-dir)]
     (ask-node m node-key [:import-stage dir opts] (or (:timeout-ms opts) 120000)))))

(defn put-register!
  "Write a causal multi-writer register value on durable `node-key` via
   `datom.replica.concurrent`. Concurrent writes on disconnected nodes are
   preserved as explicit conflicts on sync."
  ([m node-key key value]
   (put-register! m node-key key value {}))
  ([m node-key key value opts]
   (ask-node m node-key [:put-register key value opts])))

(defn read-register
  "Read the current causal register snapshot `{:key :heads :values :status}` on `node-key`."
  [m node-key key]
  (ask-node m node-key [:read-register key]))

(defn sync-register!
  "Run one anti-entropy pull for causal register `key` from `from-node` into `to-node`."
  [m from-node to-node key]
  (let [fetcher (ask-node m from-node [:fetcher key])]
    (ask-node m to-node [:pull-register key fetcher])))

(defn sync-all!
  "Converge causal register `key` across all nodes in mesh `m` via pairwise anti-entropy."
  [m key]
  (let [ns (:nodes m)]
    (doseq [src ns dst ns :when (not= src dst)]
      (sync-register! m src dst key))
    (reduce (fn [acc k] (assoc acc k (read-register m k key))) {} ns)))

(defn sync-provenance!
  "Wait for `node-key`'s live DBSP causal provenance maintainer (when enabled)
   to process all committed transactions."
  [m node-key]
  (ask-node m node-key [:provenance-sync]))

(defn read-db
  "Read an immutable database snapshot from `node-key` with explicit consistency:
     :consistency :local         — immediate local snapshot (default)
     :consistency :session       — fails closed (`:session-lag`) if `basis-t < :min-basis`
     :consistency :authoritative — verifies active non-expired `:lease` (and optional
                                   `:min-basis`) before releasing the snapshot"
  ([m node-key] (read-db m node-key {:consistency :local}))
  ([m node-key opts]
   (ask-node m node-key [:read-db opts])))

(defn step-process!
  "Run one durable, idempotent process transition on `node-key` (see `rig.mesh.process/step!`)."
  ([m node-key proc-id command-id payload decide-fn]
   (step-process! m node-key proc-id command-id payload decide-fn {}))
  ([m node-key proc-id command-id payload decide-fn opts]
   (ask-node m node-key [:step-process proc-id command-id payload decide-fn opts])))

(defn read-process
  "Read durable process `proc-id` from `node-key`."
  [m node-key proc-id]
  (ask-node m node-key [:read-process proc-id]))

(defn fire-deadlines!
  "Recover and fire overdue `:waiting` process deadlines (<= `:now`) on `node-key`."
  ([m node-key on-timeout-fn]
   (fire-deadlines! m node-key on-timeout-fn {}))
  ([m node-key on-timeout-fn opts]
   (ask-node m node-key [:fire-deadlines on-timeout-fn opts])))

(defn list-obligations
  "List durable outbox obligations on `node-key` (optional `:proc-id`, `:status`)."
  ([m node-key] (list-obligations m node-key {}))
  ([m node-key opts]
   (ask-node m node-key [:list-obligations opts])))

(defn dispatch-obligations!
  "Claim and dispatch `:pending` outbox obligations on `node-key`."
  ([m node-key worker-id exec-fn]
   (dispatch-obligations! m node-key worker-id exec-fn {}))
  ([m node-key worker-id exec-fn opts]
   (ask-node m node-key [:dispatch-obligations worker-id exec-fn opts])))

(defn serve-register-unix!
  "Serve one causal register anti-entropy request for `key` over Unix `listener`
   using `datom.replica.exchange/serve-once!`."
  [m node-key key listener]
  (ask-node m node-key [:serve-register-unix key listener]))

(defn pull-register-unix!
  "Pull causal register `key` into `node-key` from an authenticated Unix peer
   socket `path` using `datom.replica.exchange/pull!`."
  [m node-key key path]
  (ask-node m node-key [:pull-register-unix key path]))
