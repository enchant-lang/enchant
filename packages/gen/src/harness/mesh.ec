;; gen.harness.mesh — Datom-Backed Task Lifecycle, DAG, Leases & Kill-Switches
;;
;; Native Enchant multi-agent control-loop substrate:
;;   - Loops group related tasks with a monotonic fencing epoch, concurrency cap,
;;     and per-loop kill-switch.
;;   - Tasks form an acyclic parent/dependency DAG backed by Datom facts
;;     (:task/id, :task/loop, :task/parent, :task/role, :task/state,
;;      :task/lease, :task/budget).
;;   - Every execution step passes through `step-check!` which enforces global
;;     and per-loop kill-switches, epoch lease fencing, TTL expiry, and budgets.

(ns ^:native gen.harness.mesh
  "Datom-backed task DAG, concurrency limits, lease fencing, and kill-switches."
  (:require [datom]))

(def STATES
  "Valid lifecycle states for a mesh task."
  #{:queued :running :blocked :done :failed :stopped :fenced})

(def TERMINAL-STATES
  "Task states that no longer consume a concurrency slot or lease."
  #{:done :failed :stopped :fenced})

(def DEFAULT-LEASE-MS 30000)
(def DEFAULT-MAX-CONCURRENCY 4)
(def DEFAULT-BUDGET
  {:max-steps 24
   :steps-used 0
   :max-tokens 64000
   :tokens-used 0
   :max-ms 300000})

(def schema
  "Datom schema for mesh control, loops, and tasks."
  [;; Global kill-switch singleton ("global")
   {:db/ident :mesh/id          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :mesh/killed?     :db/valueType :db.type/boolean :db/cardinality :db.cardinality/one}
   {:db/ident :mesh/reason      :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :mesh/updated-ms  :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}

   ;; Control loops
   {:db/ident :loop/id              :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :loop/state           :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :loop/epoch           :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :loop/max-concurrency :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :loop/killed?         :db/valueType :db.type/boolean :db/cardinality :db.cardinality/one}
   {:db/ident :loop/reason          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :loop/created-ms      :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :loop/updated-ms      :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}

   ;; Tasks in a loop DAG
   {:db/ident :task/id          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :task/loop        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :task/parent      :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :task/depends-on  :db/valueType :db.type/string  :db/cardinality :db.cardinality/many}
   {:db/ident :task/role        :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :task/state       :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :task/profile     :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :task/lease       :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :task/budget      :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :task/spec        :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :task/result      :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :task/created-ms  :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :task/updated-ms  :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}])

(defn- now-ms []
  (ec.core.time/system-time :millisecond))

(defn- gen-id [prefix]
  (str prefix "-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6))))

(defn- as-db [db-or-conn]
  (if (and (map? db-or-conn) (contains? db-or-conn :basis-t))
    db-or-conn
    (datom/db db-or-conn)))

(defn install!
  "Install `gen.harness.mesh` schema on Datom connection `conn` and ensure the
   global kill-switch entity exists. Idempotent."
  [conn]
  (datom/install-schema! conn schema)
  (let [db (datom/db conn)]
    (when-not (datom/entity db [:mesh/id "global"])
      (datom/transact! conn [{:db/id -1
                              :mesh/id "global"
                              :mesh/killed? false
                              :mesh/reason ""
                              :mesh/updated-ms (now-ms)}])))
  conn)

(defn global-state
  "Return the global kill-switch state map `{:mesh/id :mesh/killed? :mesh/reason}`."
  [db-or-conn]
  (or (datom/entity (as-db db-or-conn) [:mesh/id "global"])
      {:mesh/id "global" :mesh/killed? false :mesh/reason ""}))

(defn killed?
  "True if the global kill-switch or `loop-id`'s kill-switch is active."
  ([db-or-conn]
   (boolean (:mesh/killed? (global-state db-or-conn))))
  ([db-or-conn loop-id]
   (let [db (as-db db-or-conn)
         lp (when loop-id (datom/entity db [:loop/id loop-id]))]
     (or (boolean (:mesh/killed? (global-state db)))
         (boolean (:loop/killed? lp))
         (= :stopped (:loop/state lp))))))

;; ── Loop Management ──────────────────────────────────────────────────────────

(defn create-loop!
  "Create or update a control loop with fencing epoch and concurrency limit.
   `opts`: `{:max-concurrency 4}`."
  ([conn loop-id] (create-loop! conn loop-id {}))
  ([conn loop-id opts]
   (if-not (and (string? loop-id) (> (count loop-id) 0))
     {:error :invalid-loop-id :message "loop-id must be a non-empty string"}
     (let [now (or (:now-ms opts) (now-ms))
           db (datom/db conn)
           existing (datom/entity db [:loop/id loop-id])
           max-c (max 1 (or (:max-concurrency opts)
                            (:loop/max-concurrency existing)
                            DEFAULT-MAX-CONCURRENCY))]
       (if existing
         (do
           (datom/transact! conn [{:db/id (:db/id existing)
                                   :loop/max-concurrency max-c
                                   :loop/updated-ms now}])
           (datom/entity (datom/db conn) [:loop/id loop-id]))
         (do
           (datom/transact! conn [{:db/id -1
                                   :loop/id loop-id
                                   :loop/state :active
                                   :loop/epoch 1
                                   :loop/max-concurrency max-c
                                   :loop/killed? false
                                   :loop/reason ""
                                   :loop/created-ms now
                                   :loop/updated-ms now}])
           (datom/entity (datom/db conn) [:loop/id loop-id])))))))

(defn loop-tasks
  "Return all task entities belonging to `loop-id`, sorted by creation time then id."
  [db-or-conn loop-id]
  (let [db (as-db db-or-conn)
        eids (datom/eids-by db :task/loop loop-id)]
    (vec (sort-by (fn [t] [(or (:task/created-ms t) 0) (or (:task/id t) "")])
                  (keep #(datom/entity db %) eids)))))

(defn task
  "Fetch a task entity map by `:task/id`, or `nil` if absent."
  [db-or-conn task-id]
  (when (and (string? task-id) (> (count task-id) 0))
    (datom/entity (as-db db-or-conn) [:task/id task-id])))

(defn children
  "Return all direct child tasks of `parent-id`."
  [db-or-conn parent-id]
  (let [db (as-db db-or-conn)
        eids (datom/eids-by db :task/parent parent-id)]
    (vec (sort-by (fn [t] [(or (:task/created-ms t) 0) (or (:task/id t) "")])
                  (keep #(datom/entity db %) eids)))))

(defn loop-info
  "Return loop metadata along with task counts grouped by `:task/state`."
  [db-or-conn loop-id]
  (let [db (as-db db-or-conn)
        lp (datom/entity db [:loop/id loop-id])]
    (when lp
      (let [ts (loop-tasks db loop-id)
            counts (reduce (fn [acc t]
                             (let [st (:task/state t)]
                               (assoc acc st (inc (or (get acc st) 0)))))
                           {} ts)]
        (assoc lp :task-count (count ts) :counts counts)))))

;; ── DAG & Concurrency Helpers ────────────────────────────────────────────────

(defn- deps-of [t]
  (let [d (:task/depends-on t)]
    (cond
      (nil? d) []
      (vector? d) d
      (sequential? d) (vec d)
      :else [d])))

(defn- deps-satisfied? [db dep-ids]
  (every? (fn [did]
            (= :done (:task/state (datom/entity db [:task/id did]))))
          dep-ids))

(defn- reachable-from?
  "True if `target-id` is reachable by walking `:task/depends-on` and `:task/parent`
   from any id in `start-ids` within `loop-id`."
  [db loop-id start-ids target-id]
  (let [adj (reduce (fn [acc t]
                      (let [nexts (cond-> (deps-of t)
                                    (:task/parent t) (conj (:task/parent t)))]
                        (assoc acc (:task/id t) nexts)))
                    {}
                    (loop-tasks db loop-id))]
    (loop [queue (vec start-ids) visited #{}]
      (if (empty? queue)
        false
        (let [cur (first queue)
              rest-q (subvec queue 1)]
          (cond
            (= cur target-id) true
            (contains? visited cur) (recur rest-q visited)
            :else
            (recur (into rest-q (get adj cur [])) (conj visited cur))))))))

(defn- running-count [db loop-id]
  (count (filter #(= :running (:task/state %)) (loop-tasks db loop-id))))

(defn- make-lease [holder epoch now lease-ms]
  {:holder (str (or holder "worker"))
   :epoch epoch
   :acquired-ms now
   :expires-ms (+ now (max 1 (or lease-ms DEFAULT-LEASE-MS)))})

(defn- make-budget [budget-spec now]
  (merge DEFAULT-BUDGET
         {:started-ms now}
         (if (map? budget-spec) budget-spec {})))

;; ── Task Spawning & Fan-Out ──────────────────────────────────────────────────

(defn spawn-task!
  "Spawn a task inside a loop DAG.

   `spec` accepts namespaced or short keys:
     :loop / :task/loop          — loop id (required)
     :id / :task/id              — unique task id (auto-generated if omitted)
     :parent / :task/parent      — optional parent task id
     :depends-on / :task/depends-on — optional vector of prerequisite task ids
     :role / :task/role          — keyword role (default :worker)
     :profile / :task/profile    — capability profile (default :read-facts)
     :budget / :task/budget      — budget overrides {:max-steps :max-tokens :max-ms}
     :holder                     — lease holder name (default \"worker\")
     :lease-ms                   — lease TTL in ms (default 30000)
     :start?                     — start immediately if slot & deps allow (default true)
     :spec / :task/spec          — task input payload map

   Returns the persisted task entity map, or `{:error keyword :message str}`."
  [conn spec]
  (let [loop-id (or (:task/loop spec) (:loop spec))
        tid (or (:task/id spec) (:id spec) (gen-id "task"))
        parent-id (or (:task/parent spec) (:parent spec))
        raw-deps (or (:task/depends-on spec) (:depends-on spec) [])
        dep-ids (vec (distinct (filter #(and (string? %) (> (count %) 0)) raw-deps)))
        role (or (:task/role spec) (:role spec) :worker)
        profile (or (:task/profile spec) (:profile spec) :read-facts)
        holder (or (:holder spec) "worker")
        lease-ms (or (:lease-ms spec) DEFAULT-LEASE-MS)
        start? (if (contains? spec :start?) (boolean (:start? spec)) true)
        payload (or (:task/spec spec) (:spec spec) {})
        now (or (:now-ms spec) (now-ms))]
    (cond
      (not (and (string? loop-id) (> (count loop-id) 0)))
      {:error :missing-loop :message "spawn-task! requires :loop / :task/loop"}

      (not (keyword? role))
      {:error :invalid-role :message "task :role must be a keyword"}

      (killed? conn)
      {:error :global-kill-switch :message "mesh global kill-switch is active"}

      :else
      (let [db0 (datom/db conn)
            lp (or (datom/entity db0 [:loop/id loop-id])
                   (create-loop! conn loop-id {:now-ms now}))
            db (datom/db conn)]
        (cond
          (or (:loop/killed? lp) (not= :active (:loop/state lp)))
          {:error :loop-not-active
           :state (:loop/state lp)
           :message (str "loop " loop-id " is not active (" (:loop/state lp) ")")}

          (datom/entity db [:task/id tid])
          {:error :duplicate-task-id :task-id tid :message (str "task already exists: " tid)}

          (and parent-id (= parent-id tid))
          {:error :dag-cycle :message "task cannot be its own parent"}

          (and parent-id (nil? (datom/entity db [:task/id parent-id])))
          {:error :missing-parent :parent parent-id :message (str "parent task not found: " parent-id)}

          (and parent-id (not= loop-id (:task/loop (datom/entity db [:task/id parent-id]))))
          {:error :cross-loop-parent :parent parent-id :message "parent task belongs to a different loop"}

          (some #(= % tid) dep-ids)
          {:error :dag-cycle :message "task cannot depend on itself"}

          (some #(nil? (datom/entity db [:task/id %])) dep-ids)
          {:error :missing-dependency :message "one or more :depends-on tasks do not exist"}

          (some #(not= loop-id (:task/loop (datom/entity db [:task/id %]))) dep-ids)
          {:error :cross-loop-dependency :message "dependency belongs to a different loop"}

          (reachable-from? db loop-id (cond-> dep-ids parent-id (conj parent-id)) tid)
          {:error :dag-cycle :message "task edges would introduce a cycle"}

          :else
          (let [max-c (or (:loop/max-concurrency lp) DEFAULT-MAX-CONCURRENCY)
                cur-running (running-count db loop-id)
                ready? (deps-satisfied? db dep-ids)
                run-now? (and start? ready? (< cur-running max-c))
                state (if run-now? :running :queued)
                epoch (:loop/epoch lp)
                lease (if run-now? (make-lease holder epoch now lease-ms) nil)
                budget (make-budget (or (:task/budget spec) (:budget spec)) now)
                ent (cond-> {:db/id -1
                             :task/id tid
                             :task/loop loop-id
                             :task/role role
                             :task/state state
                             :task/profile profile
                             :task/budget budget
                             :task/spec payload
                             :task/created-ms now
                             :task/updated-ms now}
                      parent-id (assoc :task/parent parent-id)
                      lease (assoc :task/lease lease))
                tx (into [ent] (map (fn [did] [:db/add -1 :task/depends-on did]) dep-ids))]
            (datom/transact! conn tx)
            (datom/entity (datom/db conn) [:task/id tid])))))))

(defn fan-out!
  "Spawn a batch of child tasks under `loop-id` and `parent-id`, respecting the
   loop's `:loop/max-concurrency` cap (excess tasks enter `:queued`)."
  ([conn loop-id parent-id specs] (fan-out! conn loop-id parent-id specs {}))
  ([conn loop-id parent-id specs opts]
   (let [results (mapv (fn [sp]
                         (spawn-task! conn
                                      (merge opts
                                             sp
                                             {:loop loop-id
                                              :parent parent-id})))
                       specs)
         errs (vec (filter :error results))
         ok (vec (remove :error results))]
     {:loop loop-id
      :parent parent-id
      :tasks ok
      :running (vec (filter #(= :running (:task/state %)) ok))
      :queued (vec (filter #(= :queued (:task/state %)) ok))
      :errors errs})))

;; ── Scheduling, Leases & Crash Recovery ──────────────────────────────────────

(defn claim-next!
  "Promote the oldest ready `:queued` task in `loop-id` to `:running` with a
   fresh epoch-bound lease, respecting `:loop/max-concurrency` and kill-switches.
   Returns the claimed task entity, or `nil` when no task can be claimed."
  ([conn loop-id holder] (claim-next! conn loop-id holder {}))
  ([conn loop-id holder opts]
   (let [now (or (:now-ms opts) (now-ms))
         lease-ms (or (:lease-ms opts) DEFAULT-LEASE-MS)
         db (datom/db conn)
         lp (datom/entity db [:loop/id loop-id])]
     (when (and lp
                (not (killed? db loop-id))
                (= :active (:loop/state lp))
                (< (running-count db loop-id)
                   (or (:loop/max-concurrency lp) DEFAULT-MAX-CONCURRENCY)))
       (let [candidate (first (filter (fn [t]
                                        (and (= :queued (:task/state t))
                                             (deps-satisfied? db (deps-of t))))
                                      (loop-tasks db loop-id)))]
         (when candidate
           (let [lease (make-lease holder (:loop/epoch lp) now lease-ms)
                 budget (assoc (or (:task/budget candidate) DEFAULT-BUDGET) :started-ms now)]
             (try
               (datom/transact! conn [[:db/cas (:db/id candidate) :task/state :queued :running]
                                      [:db/add (:db/id candidate) :task/lease lease]
                                      [:db/add (:db/id candidate) :task/budget budget]
                                      [:db/add (:db/id candidate) :task/updated-ms now]])
               (datom/entity (datom/db conn) [:task/id (:task/id candidate)])
               (catch _ nil)))))))))

(defn renew-lease!
  "Extend an active task's lease if and only if the mesh/loop are live, the
   holder matches, and the lease epoch still equals `:loop/epoch`."
  ([conn task-id holder] (renew-lease! conn task-id holder DEFAULT-LEASE-MS {}))
  ([conn task-id holder lease-ms] (renew-lease! conn task-id holder lease-ms {}))
  ([conn task-id holder lease-ms opts]
   (let [now (or (:now-ms opts) (now-ms))
         db (datom/db conn)
         t (datom/entity db [:task/id task-id])
         lp (when t (datom/entity db [:loop/id (:task/loop t)]))
         lease (:task/lease t)]
     (cond
       (nil? t) {:error :task-not-found :task-id task-id}
       (killed? db (:task/loop t)) {:error :killed :task-id task-id}
       (not= :active (:loop/state lp)) {:error :loop-fenced :epoch (:loop/epoch lp)}
       (not= :running (:task/state t)) {:error :not-running :state (:task/state t)}
       (nil? lease) {:error :no-lease :task-id task-id}
       (not= (:epoch lease) (:loop/epoch lp)) {:error :stale-epoch :lease-epoch (:epoch lease) :loop-epoch (:loop/epoch lp)}
       (not= (str holder) (:holder lease)) {:error :holder-mismatch :expected (:holder lease)}
       (> now (:expires-ms lease)) {:error :lease-expired :expired-ms (:expires-ms lease)}
       :else
       (let [nlease (assoc lease :expires-ms (+ now (max 1 lease-ms)))]
         (datom/transact! conn [[:db/add (:db/id t) :task/lease nlease]
                                [:db/add (:db/id t) :task/updated-ms now]])
         {:ok true :task-id task-id :lease nlease})))))

(defn reap-expired!
  "Fence (or requeue when `{:requeue? true}`) any `:running` task in `loop-id`
   whose lease has expired, freeing its concurrency slot after a worker crash."
  ([conn loop-id] (reap-expired! conn loop-id {}))
  ([conn loop-id opts]
   (let [now (or (:now-ms opts) (now-ms))
         requeue? (boolean (:requeue? opts))
         db (datom/db conn)
         expired (filter (fn [t]
                           (let [exp (:expires-ms (:task/lease t))]
                             (and (= :running (:task/state t))
                                  (some? exp)
                                  (> now exp))))
                         (loop-tasks db loop-id))
         next-state (if requeue? :queued :fenced)
         tx (vec (mapcat (fn [t]
                           (let [eid (:db/id t)]
                             (cond-> [[:db/add eid :task/state next-state]
                                      [:db/add eid :task/updated-ms now]
                                      [:db/add eid :task/result {:halt :lease-expired :expired-at now}]]
                               (:task/lease t) (conj [:db/retract eid :task/lease (:task/lease t)]))))
                         expired))]
     (when (seq tx)
       (datom/transact! conn tx))
     {:loop loop-id
      :reaped (mapv :task/id expired)
      :next-state next-state
      :count (count expired)})))

;; ── Per-Step Kill-Switch, Fencing & Budget Gate ──────────────────────────────

(defn- halt-task! [conn t new-state reason details now]
  (let [eid (:db/id t)
        tx (cond-> [[:db/add eid :task/state new-state]
                    [:db/add eid :task/updated-ms now]
                    [:db/add eid :task/result (merge {:halt reason} details)]]
             (:task/lease t) (conj [:db/retract eid :task/lease (:task/lease t)]))]
    (datom/transact! conn tx)
    {:ok false
     :halt reason
     :details details
     :task (datom/entity (datom/db conn) [:task/id (:task/id t)])}))

(defn step-check!
  "Enforce kill-switches, lease epoch fencing, lease TTL, and task budgets on
   every step of a task worker.

   `opts`:
     :holder   — optional expected lease holder string
     :epoch    — optional worker-held epoch to compare against `:loop/epoch`
     :steps    — steps consumed on this tick (default 0)
     :tokens   — tokens consumed on this tick (default 0)
     :now-ms   — optional deterministic timestamp override

   Returns `{:ok true :task ... :epoch ... :budget ...}` or
   `{:ok false :halt reason :details ... :task ...}`."
  ([conn task-id] (step-check! conn task-id {}))
  ([conn task-id opts]
   (let [now (or (:now-ms opts) (now-ms))
         db (datom/db conn)
         g (global-state db)
         t (datom/entity db [:task/id task-id])
         lp (when t (datom/entity db [:loop/id (:task/loop t)]))]
     (cond
       (nil? t)
       {:ok false :halt :task-not-found :details {:task-id task-id}}

       (:mesh/killed? g)
       (if (contains? TERMINAL-STATES (:task/state t))
         {:ok false :halt :global-kill-switch :details {:reason (:mesh/reason g)} :task t}
         (halt-task! conn t :stopped :global-kill-switch {:reason (:mesh/reason g)} now))

       (or (nil? lp) (:loop/killed? lp) (= :stopped (:loop/state lp)))
       (if (contains? TERMINAL-STATES (:task/state t))
         {:ok false :halt :loop-stopped :details {:loop (:task/loop t)} :task t}
         (halt-task! conn t :stopped :loop-stopped {:loop (:task/loop t) :reason (:loop/reason lp)} now))

       (= :fenced (:loop/state lp))
       (if (contains? TERMINAL-STATES (:task/state t))
         {:ok false :halt :loop-fenced :details {:epoch (:loop/epoch lp)} :task t}
         (halt-task! conn t :fenced :loop-fenced {:epoch (:loop/epoch lp) :reason (:loop/reason lp)} now))

       (not= :running (:task/state t))
       {:ok false :halt :not-running :details {:state (:task/state t)} :task t}

       :else
       (let [lease (:task/lease t)
             loop-epoch (:loop/epoch lp)
             worker-epoch (or (:epoch opts) (:epoch lease))
             budget (merge DEFAULT-BUDGET (or (:task/budget t) {}))
             add-steps (max 0 (or (:steps opts) 0))
             add-tokens (max 0 (or (:tokens opts) 0))
             next-steps (+ (or (:steps-used budget) 0) add-steps)
             next-tokens (+ (or (:tokens-used budget) 0) add-tokens)
             elapsed (- now (or (:started-ms budget) (:task/created-ms t) now))]
         (cond
           (nil? lease)
           (halt-task! conn t :fenced :missing-lease {} now)

           (or (not= (:epoch lease) loop-epoch)
               (not= worker-epoch loop-epoch))
           (halt-task! conn t :fenced :stale-epoch {:lease-epoch (:epoch lease)
                                                    :worker-epoch worker-epoch
                                                    :loop-epoch loop-epoch} now)

           (and (:holder opts) (not= (str (:holder opts)) (:holder lease)))
           {:ok false :halt :holder-mismatch :details {:expected (:holder lease) :got (:holder opts)} :task t}

           (> now (:expires-ms lease))
           (halt-task! conn t :fenced :lease-expired {:expired-ms (:expires-ms lease) :now-ms now} now)

           (and (:max-steps budget) (> next-steps (:max-steps budget)))
           (halt-task! conn t :stopped :budget-exceeded {:limit :max-steps :used next-steps :max (:max-steps budget)} now)

           (and (:max-tokens budget) (> next-tokens (:max-tokens budget)))
           (halt-task! conn t :stopped :budget-exceeded {:limit :max-tokens :used next-tokens :max (:max-tokens budget)} now)

           (and (:max-ms budget) (> elapsed (:max-ms budget)))
           (halt-task! conn t :stopped :budget-exceeded {:limit :max-ms :elapsed elapsed :max (:max-ms budget)} now)

           :else
           (let [nbudget (assoc budget :steps-used next-steps :tokens-used next-tokens)]
             (when (or (> add-steps 0) (> add-tokens 0))
               (datom/transact! conn [[:db/add (:db/id t) :task/budget nbudget]
                                      [:db/add (:db/id t) :task/updated-ms now]]))
             {:ok true
              :task (datom/entity (datom/db conn) [:task/id task-id])
              :epoch loop-epoch
              :budget nbudget})))))))

;; ── Task Completion, Loop Fencing & Global Stop ──────────────────────────────

(defn complete-task!
  "Mark task `task-id` as `:done`, releasing its lease and storing `result`."
  ([conn task-id] (complete-task! conn task-id {:ok true}))
  ([conn task-id result]
   (let [db (datom/db conn)
         t (datom/entity db [:task/id task-id])
         now (now-ms)]
     (if-not t
       {:error :task-not-found :task-id task-id}
       (let [eid (:db/id t)
             tx (cond-> [[:db/add eid :task/state :done]
                         [:db/add eid :task/result result]
                         [:db/add eid :task/updated-ms now]]
                  (:task/lease t) (conj [:db/retract eid :task/lease (:task/lease t)]))]
         (datom/transact! conn tx)
         (datom/entity (datom/db conn) [:task/id task-id]))))))

(defn fail-task!
  "Mark task `task-id` as `:failed`, releasing its lease and recording `err`."
  [conn task-id err]
  (let [db (datom/db conn)
        t (datom/entity db [:task/id task-id])
        now (now-ms)]
    (if-not t
      {:error :task-not-found :task-id task-id}
      (let [eid (:db/id t)
            tx (cond-> [[:db/add eid :task/state :failed]
                        [:db/add eid :task/result {:error err}]
                        [:db/add eid :task/updated-ms now]]
                 (:task/lease t) (conj [:db/retract eid :task/lease (:task/lease t)]))]
        (datom/transact! conn tx)
        (datom/entity (datom/db conn) [:task/id task-id])))))

(defn stop-task!
  "Stop a single task immediately, releasing its lease."
  ([conn task-id] (stop-task! conn task-id "stopped"))
  ([conn task-id reason]
   (let [db (datom/db conn)
         t (datom/entity db [:task/id task-id])
         now (now-ms)]
     (if-not t
       {:error :task-not-found :task-id task-id}
       (let [eid (:db/id t)
             tx (cond-> [[:db/add eid :task/state :stopped]
                         [:db/add eid :task/result {:stopped reason}]
                         [:db/add eid :task/updated-ms now]]
                  (:task/lease t) (conj [:db/retract eid :task/lease (:task/lease t)]))]
         (datom/transact! conn tx)
         (datom/entity (datom/db conn) [:task/id task-id]))))))

(defn fence-loop!
  "Advance `loop-id`'s fencing epoch and transition all active tasks to `:fenced`.
   Any worker holding a prior epoch lease will fail its next `step-check!` or `renew-lease!`."
  ([conn loop-id] (fence-loop! conn loop-id "fenced"))
  ([conn loop-id reason]
   (let [db (datom/db conn)
         lp (datom/entity db [:loop/id loop-id])
         now (now-ms)]
     (if-not lp
       {:error :loop-not-found :loop-id loop-id}
       (let [new-epoch (inc (or (:loop/epoch lp) 0))
             active (remove #(contains? TERMINAL-STATES (:task/state %)) (loop-tasks db loop-id))
             loop-tx [[:db/add (:db/id lp) :loop/epoch new-epoch]
                      [:db/add (:db/id lp) :loop/state :fenced]
                      [:db/add (:db/id lp) :loop/reason (str (or reason "fenced"))]
                      [:db/add (:db/id lp) :loop/updated-ms now]]
             task-tx (mapcat (fn [t]
                               (let [eid (:db/id t)]
                                 (cond-> [[:db/add eid :task/state :fenced]
                                          [:db/add eid :task/result {:fenced reason :epoch new-epoch}]
                                          [:db/add eid :task/updated-ms now]]
                                   (:task/lease t) (conj [:db/retract eid :task/lease (:task/lease t)]))))
                             active)]
         (datom/transact! conn (vec (concat loop-tx task-tx)))
         {:loop loop-id
          :epoch new-epoch
          :state :fenced
          :fenced-tasks (mapv :task/id active)})))))

(defn unfence-loop!
  "Re-activate a fenced loop under its current (incremented) fencing epoch so
   new tasks can run while old-epoch workers remain permanently fenced."
  [conn loop-id]
  (let [db (datom/db conn)
        lp (datom/entity db [:loop/id loop-id])
        now (now-ms)]
    (if-not lp
      {:error :loop-not-found :loop-id loop-id}
      (do
        (datom/transact! conn [[:db/add (:db/id lp) :loop/state :active]
                               [:db/add (:db/id lp) :loop/killed? false]
                               [:db/add (:db/id lp) :loop/reason ""]
                               [:db/add (:db/id lp) :loop/updated-ms now]])
        (datom/entity (datom/db conn) [:loop/id loop-id])))))

(defn stop-all!
  "Activate the global kill-switch and halt every active loop and task in `conn`."
  ([conn] (stop-all! conn "stop-all"))
  ([conn reason]
   (let [db (datom/db conn)
         now (now-ms)
         why (str (or reason "stop-all"))
         g (datom/entity db [:mesh/id "global"])
         loop-eids (map first (datom/q '[:find ?e :where [?e :loop/id _]] db))
         loops (keep #(datom/entity db %) loop-eids)
         active-loops (remove #(= :stopped (:loop/state %)) loops)
         task-eids (map first (datom/q '[:find ?e :where [?e :task/id _]] db))
         tasks (keep #(datom/entity db %) task-eids)
         active-tasks (remove #(contains? TERMINAL-STATES (:task/state %)) tasks)
         g-tx (if g
                [[:db/add (:db/id g) :mesh/killed? true]
                 [:db/add (:db/id g) :mesh/reason why]
                 [:db/add (:db/id g) :mesh/updated-ms now]]
                [{:db/id -1 :mesh/id "global" :mesh/killed? true :mesh/reason why :mesh/updated-ms now}])
         l-tx (mapcat (fn [lp]
                        [[:db/add (:db/id lp) :loop/state :stopped]
                         [:db/add (:db/id lp) :loop/killed? true]
                         [:db/add (:db/id lp) :loop/reason why]
                         [:db/add (:db/id lp) :loop/updated-ms now]])
                      active-loops)
         t-tx (mapcat (fn [t]
                        (let [eid (:db/id t)]
                          (cond-> [[:db/add eid :task/state :stopped]
                                   [:db/add eid :task/result {:stopped why :global true}]
                                   [:db/add eid :task/updated-ms now]]
                            (:task/lease t) (conj [:db/retract eid :task/lease (:task/lease t)]))))
                      active-tasks)]
     (datom/transact! conn (vec (concat g-tx l-tx t-tx)))
     {:killed? true
      :reason why
      :stopped-loops (mapv :loop/id active-loops)
      :stopped-tasks (mapv :task/id active-tasks)})))

(defn reset-kill-switch!
  "Clear the global kill-switch so new loops and tasks may run."
  [conn]
  (let [db (datom/db conn)
        g (datom/entity db [:mesh/id "global"])
        now (now-ms)]
    (datom/transact! conn (if g
                            [[:db/add (:db/id g) :mesh/killed? false]
                             [:db/add (:db/id g) :mesh/reason ""]
                             [:db/add (:db/id g) :mesh/updated-ms now]]
                            [{:db/id -1 :mesh/id "global" :mesh/killed? false :mesh/reason "" :mesh/updated-ms now}]))
    (global-state conn)))

;; ── DAG Inspection & Step Driver ─────────────────────────────────────────────

(defn dag
  "Return the task DAG snapshot for `loop-id`:
   `{:loop ... :nodes [...] :edges [{:from :to :kind}] :ready [...]}`."
  [db-or-conn loop-id]
  (let [db (as-db db-or-conn)
        ts (loop-tasks db loop-id)
        edges (vec (mapcat (fn [t]
                             (let [tid (:task/id t)
                                   p-edges (if (:task/parent t)
                                             [{:from (:task/parent t) :to tid :kind :parent}]
                                             [])
                                   d-edges (map (fn [did] {:from did :to tid :kind :depends-on})
                                                (deps-of t))]
                               (concat p-edges d-edges)))
                           ts))
        ready (vec (filter (fn [t]
                             (and (= :queued (:task/state t))
                                  (deps-satisfied? db (deps-of t))))
                           ts))]
    {:loop (loop-info db loop-id)
     :nodes ts
     :edges edges
     :ready ready}))

(defn run-step-loop!
  "Drive `task-id` step-by-step with kill-switch, lease-fence, and budget checks
   on every iteration.

   `step-fn` receives `{:task :step :epoch :budget :state}` and must return one of:
     {:continue next-state :tokens n}
     {:done result :tokens n}
     {:error err}

   Returns `{:status :done|:failed|:halted ...}`."
  ([conn task-id step-fn] (run-step-loop! conn task-id step-fn {}))
  ([conn task-id step-fn opts]
   (let [holder (:holder opts)
         epoch (:epoch opts)]
     (loop [step-idx 1 acc-state (:init opts)]
       (let [chk (step-check! conn task-id
                              (cond-> {:steps 1}
                                holder (assoc :holder holder)
                                epoch (assoc :epoch epoch)))]
         (if-not (:ok chk)
           {:status :halted :halt (:halt chk) :details (:details chk) :task (:task chk)}
           (let [out (try
                       (step-fn {:task (:task chk)
                                 :step step-idx
                                 :epoch (:epoch chk)
                                 :budget (:budget chk)
                                 :state acc-state})
                       (catch e {:error (str e)}))
                 toks (max 0 (or (:tokens out) 0))]
             (cond
               (contains? out :error)
               {:status :failed :error (:error out) :task (fail-task! conn task-id (:error out))}

               (contains? out :done)
               (let [tok-chk (if (> toks 0)
                               (step-check! conn task-id (cond-> {:tokens toks}
                                                           holder (assoc :holder holder)
                                                           epoch (assoc :epoch epoch)))
                               {:ok true})]
                 (if-not (:ok tok-chk)
                   {:status :halted :halt (:halt tok-chk) :details (:details tok-chk) :task (:task tok-chk)}
                   {:status :done :result (:done out) :task (complete-task! conn task-id (:done out))}))

               :else
               (let [tok-chk (if (> toks 0)
                               (step-check! conn task-id (cond-> {:tokens toks}
                                                           holder (assoc :holder holder)
                                                           epoch (assoc :epoch epoch)))
                               {:ok true})]
                 (if-not (:ok tok-chk)
                   {:status :halted :halt (:halt tok-chk) :details (:details tok-chk) :task (:task tok-chk)}
                   (recur (inc step-idx) (:continue out))))))))))))
