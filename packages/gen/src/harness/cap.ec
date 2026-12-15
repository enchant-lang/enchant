;; gen.harness.cap — Capability-Scoped Runners Mediated Through Gateway & ECVM
;;
;; Zero ambient host eval. Every task runs under an explicit capability profile:
;;   :read-facts       — read-only Datom/blackboard/bus queries + read-only gateway GET
;;   :multiverse-plan  — :read-facts + speculative Datom (`datom/with`) + planning messages
;;   :ecvm-sandbox     — :multiverse-plan + isolated `ecvm` microVM command execution
;;   :verify-only      — read-only facts + isolated verification in `ecvm` + verdicts/objections
;;   :publish-approved — approval-gated publishing and mutating gateway calls
;;
;; Every invocation is checked fail-closed against profile rules, kill-switches,
;; gateway policy, and explicit Datom approvals, with an append-only audit log.

(ns ^:native gen.harness.cap
  "Capability-scoped task runners mediated through gateway and ecvm."
  (:require [datom]
            [gen.harness.mesh :as mesh]
            [gen.harness.bus :as bus]
            [gateway.policy :as gw-policy]
            [gateway.client :as gw-client]
            [gateway.audit :as gw-audit]
            [ecvm.control.client :as ecvm-client]))

(def PROFILES
  "Canonical capability profiles for harness v2 tasks."
  {:read-facts
   {:name :read-facts
    :doc "Read-only Datom queries, blackboard reads, bus inbox, and read-only gateway GET."
    :actions #{:datom/query :datom/entity :datom/pull
               :bus/read :bus/get-artifact :bus/blackboard
               :gateway/call}
    :gateway-methods #{"GET"}
    :msg-kinds #{}
    :requires-approval? false}

   :multiverse-plan
   {:name :multiverse-plan
    :doc "Read facts, run speculative Datom transactions (datom/with), and publish plans/evidence."
    :actions #{:datom/query :datom/entity :datom/pull :datom/speculate
               :bus/read :bus/get-artifact :bus/blackboard :bus/post :bus/put-artifact
               :gateway/call}
    :gateway-methods #{"GET" "POST"}
    :msg-kinds #{:evidence :plan :artifact :objection}
    :requires-approval? false}

   :ecvm-sandbox
   {:name :ecvm-sandbox
    :doc "Plan and execute commands inside an isolated ECVM microVM lease; zero host eval."
    :actions #{:datom/query :datom/entity :datom/pull :datom/speculate
               :bus/read :bus/get-artifact :bus/blackboard :bus/post :bus/put-artifact
               :gateway/call :ecvm/exec}
    :gateway-methods #{"GET" "POST"}
    :msg-kinds #{:evidence :plan :artifact :objection}
    :requires-approval? false}

   :verify-only
   {:name :verify-only
    :doc "Read facts, execute verification inside an ECVM sandbox, and emit verdicts/objections."
    :actions #{:datom/query :datom/entity :datom/pull :datom/speculate
               :bus/read :bus/get-artifact :bus/blackboard :bus/post
               :gateway/call :ecvm/exec}
    :gateway-methods #{"GET"}
    :msg-kinds #{:evidence :objection :verdict}
    :sandbox-read-only? true
    :requires-approval? false}

   :publish-approved
   {:name :publish-approved
    :doc "Approval-gated publishing and mutating gateway calls bound to verified artifact digests."
    :actions #{:datom/query :datom/entity :datom/pull
               :bus/read :bus/get-artifact :bus/blackboard :bus/post :bus/put-artifact
               :gateway/call :publish/emit}
    :gateway-methods #{"GET" "POST" "PUT" "PATCH" "DELETE"}
    :msg-kinds #{:evidence :artifact :verdict}
    :requires-approval? true}})

(def schema
  "Datom schema for capability approvals and append-only capability audit logs."
  [;; Explicit approval grants for :publish-approved actions
   {:db/ident :approval/id         :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :approval/loop       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :approval/task       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :approval/action     :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :approval/target     :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :approval/approver   :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :approval/digest     :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :approval/status     :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :approval/expires-ms :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :approval/created-ms :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}

   ;; Append-only capability audit records
   {:db/ident :cap.audit/id       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :cap.audit/loop     :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :cap.audit/task     :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :cap.audit/profile  :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :cap.audit/action   :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :cap.audit/allowed? :db/valueType :db.type/boolean :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :cap.audit/reason   :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :cap.audit/meta     :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :cap.audit/at       :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}])

(defn- now-ms []
  (ec.core.time/system-time :millisecond))

(defn- gen-id [prefix]
  (str prefix "-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6))))

(defn- as-db [db-or-conn]
  (if (and (map? db-or-conn) (contains? db-or-conn :basis-t))
    db-or-conn
    (datom/db db-or-conn)))

(defn- norm-method [m]
  (cond
    (keyword? m) (String/upcase (name m))
    (string? m) (String/upcase (trim m))
    :else "GET"))

(defn install!
  "Install `gen.harness.cap` schema on Datom connection `conn`. Idempotent."
  [conn]
  (datom/install-schema! conn schema)
  conn)

(defn profile
  "Return the capability profile specification for `profile-name`, or `nil`."
  [profile-name]
  (get PROFILES profile-name))

(defn allows?
  "Pure fail-closed capability check for `profile-name` and `action`.
   Returns `{:allowed? true}` or `{:allowed? false :reason keyword :message str}`."
  ([profile-name action] (allows? profile-name action {}))
  ([profile-name action args]
   (let [p (profile profile-name)]
     (cond
       (= action :host/eval)
       {:allowed? false
        :reason :ambient-eval-forbidden
        :message "ambient host eval is forbidden in all capability profiles; use :ecvm/exec"}

       (nil? p)
       {:allowed? false
        :reason :unknown-profile
        :message (str "unknown capability profile: " (pr-str profile-name))}

       (not (contains? (:actions p) action))
       {:allowed? false
        :reason :action-not-permitted
        :message (str "profile " profile-name " does not permit action " action)}

       (and (= action :bus/post)
            (let [k (or (:msg/kind args) (:kind args))]
              (not (contains? (:msg-kinds p) k))))
       {:allowed? false
        :reason :msg-kind-not-permitted
        :message (str "profile " profile-name " cannot post message kind "
                      (or (:msg/kind args) (:kind args)))}

       (and (= action :gateway/call)
            (let [m (norm-method (:method args))]
              (not (contains? (:gateway-methods p) m))))
       {:allowed? false
        :reason :gateway-method-not-permitted
        :message (str "profile " profile-name " cannot invoke gateway HTTP method "
                      (norm-method (:method args)))}

       :else
       {:allowed? true}))))

;; ── Explicit Approvals (for :publish-approved) ───────────────────────────────

(defn approve!
  "Record an explicit approval grant in Datom for `:publish-approved` actions.

   `spec`:
     :loop      — loop id (required)
     :action    — approved action keyword (e.g. :publish/emit or :gateway/call)
     :approver  — verifier task id or operator name (default \"operator\")
     :task      — optional specific task id (nil allows any task in the loop)
     :target    — optional target path/channel (nil allows any target)
     :digest    — optional blackboard artifact SHA-256 digest bound to approval
     :ttl-ms    — validity duration in ms (default 300000)"
  [conn spec]
  (let [loop-id (:loop spec)
        action (:action spec)
        approver (str (or (:approver spec) "operator"))
        now (or (:now-ms spec) (now-ms))
        ttl (max 1 (or (:ttl-ms spec) 300000))
        aid (or (:id spec) (gen-id "appr"))]
    (cond
      (not (and (string? loop-id) (> (count loop-id) 0)))
      {:error :missing-loop :message "approve! requires :loop"}

      (not (keyword? action))
      {:error :missing-action :message "approve! requires keyword :action"}

      :else
      (let [ent (cond-> {:db/id -1
                         :approval/id aid
                         :approval/loop loop-id
                         :approval/action action
                         :approval/approver approver
                         :approval/status :approved
                         :approval/expires-ms (+ now ttl)
                         :approval/created-ms now}
                  (:task spec) (assoc :approval/task (str (:task spec)))
                  (:target spec) (assoc :approval/target (str (:target spec)))
                  (:digest spec) (assoc :approval/digest (str (:digest spec))))]
        (datom/transact! conn [ent])
        (datom/entity (datom/db conn) [:approval/id aid])))))

(defn revoke-approval!
  "Revoke an approval grant by `:approval/id`."
  [conn approval-id]
  (let [db (datom/db conn)
        ent (datom/entity db [:approval/id approval-id])]
    (if-not ent
      {:error :approval-not-found :approval-id approval-id}
      (do
        (datom/transact! conn [[:db/add (:db/id ent) :approval/status :revoked]])
        (datom/entity (datom/db conn) [:approval/id approval-id])))))

(defn approved?
  "Return the matching active, non-expired approval entity for `query`, or `nil`."
  [db-or-conn {:keys [loop task action target digest now-ms]}]
  (let [db (as-db db-or-conn)
        now (or now-ms (ec.core.time/system-time :millisecond))
        candidates (keep #(datom/entity db %) (datom/eids-by db :approval/loop loop))]
    (first
     (filter (fn [a]
               (and (= :approved (:approval/status a))
                    (= action (:approval/action a))
                    (>= (or (:approval/expires-ms a) 0) now)
                    (or (nil? (:approval/task a)) (= task (:approval/task a)))
                    (or (nil? (:approval/target a)) (= target (:approval/target a)))
                    (or (nil? (:approval/digest a)) (= digest (:approval/digest a)))))
             candidates))))

;; ── Audit Logging ────────────────────────────────────────────────────────────

(defn- record-audit! [runner action allowed? reason meta-val]
  (let [conn (:conn runner)
        now (now-ms)
        aid (gen-id "aud")
        ent {:db/id -1
             :cap.audit/id aid
             :cap.audit/loop (str (or (:loop-id runner) ""))
             :cap.audit/task (str (or (:task-id runner) ""))
             :cap.audit/profile (:profile runner)
             :cap.audit/action action
             :cap.audit/allowed? (boolean allowed?)
             :cap.audit/reason (str (or reason ""))
             :cap.audit/meta (or meta-val {})
             :cap.audit/at now}]
    (try (datom/transact! conn [ent]) (catch _ nil))
    (when (:audit-gateway? runner)
      (try
        (gw-audit/emit! {:kind :harness-cap
                         :loop (:loop-id runner)
                         :task (:task-id runner)
                         :profile (:profile runner)
                         :action action
                         :allowed? (boolean allowed?)
                         :reason (str (or reason ""))})
        (catch _ nil)))))

(defn audit-log
  "Query capability audit records filtered by `:loop`, `:task`, `:allowed?`, `:limit`."
  ([db-or-conn] (audit-log db-or-conn {}))
  ([db-or-conn opts]
   (let [db (as-db db-or-conn)
         eids (cond
                (:task opts) (datom/eids-by db :cap.audit/task (:task opts))
                (:loop opts) (datom/eids-by db :cap.audit/loop (:loop opts))
                :else (map first (datom/q '[:find ?e :where [?e :cap.audit/id _]] db)))
         rows (->> eids
                   (keep #(datom/entity db %))
                   (filter (fn [r]
                             (and (or (nil? (:loop opts)) (= (:loop opts) (:cap.audit/loop r)))
                                  (or (nil? (:task opts)) (= (:task opts) (:cap.audit/task r)))
                                  (or (not (contains? opts :allowed?))
                                      (= (boolean (:allowed? opts)) (:cap.audit/allowed? r))))))
                   (sort-by #(or (:cap.audit/at %) 0)))]
     (if-let [lim (:limit opts)]
       (vec (take lim rows))
       (vec rows)))))

;; ── Scoped Runner & Mediated Execution ───────────────────────────────────────

(defn make-runner
  "Construct a capability-scoped runner for a task. Never exposes ambient host eval.

   `opts`:
     :profile        — one of (keys PROFILES); defaults to the task's `:task/profile` or `:read-facts`
     :task-id        — optional task id bound to this runner
     :loop-id        — optional loop id (inferred from `:task-id` if present)
     :policy         — optional `gateway.policy` map for route/method/path enforcement
     :gateway-fn     — optional `(fn [service req] ...)` override (defaults to `gateway.client/call`)
     :ecvm-vm        — optional `ecvm.control.client/machine` lease atom
     :ecvm-fn        — optional `(fn [cmd opts] ...)` sandbox executor override
     :publish-fn     — optional `(fn [req] ...)` publisher callback
     :audit-gateway? — when true, also mirror audit records to `gateway.audit/emit!`"
  [conn opts]
  (let [tid (:task-id opts)
        t (when tid (mesh/task conn tid))
        prof (or (:profile opts) (:task/profile t) :read-facts)
        lid (or (:loop-id opts) (:task/loop t))]
    {:conn conn
     :task-id tid
     :loop-id lid
     :profile prof
     :policy (:policy opts)
     :gateway-fn (:gateway-fn opts)
     :ecvm-vm (:ecvm-vm opts)
     :ecvm-fn (:ecvm-fn opts)
     :publish-fn (:publish-fn opts)
     :audit-gateway? (boolean (:audit-gateway? opts))}))

(defn- task-gate-error [runner]
  (let [conn (:conn runner)
        lid (:loop-id runner)
        tid (:task-id runner)]
    (cond
      (mesh/killed? conn lid)
      {:denied true :reason :killed :message "mesh or loop kill-switch is active"}

      (and tid
           (let [t (mesh/task conn tid)]
             (and t (not= :running (:task/state t)))))
      (let [t (mesh/task conn tid)]
        {:denied true
         :reason :task-not-running
         :state (:task/state t)
         :message (str "task " tid " is not running (" (:task/state t) ")")})

      :else nil)))

(defn- exec-gateway [runner args]
  (let [service (:service args)
        method (norm-method (:method args))
        path (str (or (:path args) "/"))
        policy (:policy runner)
        p (profile (:profile runner))
        mutating? (not= method "GET")]
    (cond
      (nil? service)
      {:error :missing-service :message "gateway/call requires :service"}

      (and policy
           (let [target (str "/" (if (keyword? service) (name service) (str service)) path)
                 matched (gw-policy/route-for policy target)]
             (or (nil? matched)
                 (not (gw-policy/allowed? (:spec matched) method (:path matched))))))
      {:denied true
       :reason :gateway-policy-denied
       :service service
       :method method
       :path path
       :message (str "gateway policy denied " method " " service path)}

      (and (:requires-approval? p)
           mutating?
           (nil? (approved? (:conn runner)
                            {:loop (:loop-id runner)
                             :task (:task-id runner)
                             :action :gateway/call
                             :target (str (if (keyword? service) (name service) (str service)) path)
                             :digest (:digest args)})))
      {:denied true
       :reason :approval-required
       :service service
       :method method
       :path path
       :message "mutating gateway call under :publish-approved requires an active Datom approval"}

      :else
      (let [req {:method (keyword (String/downcase method))
                 :path path
                 :query (:query args)
                 :headers (:headers args)
                 :body (:body args)
                 :encoding (:encoding args)
                 :account (:account args)
                 :timeout-ms (:timeout-ms args)}
            call-fn (or (:gateway-fn runner) gw-client/call)]
        {:ok (call-fn service req)}))))

(defn- exec-ecvm [runner args]
  (let [cmd (:cmd args)
        p (profile (:profile runner))
        ro? (boolean (:sandbox-read-only? p))]
    (cond
      (not (and (string? cmd) (> (count cmd) 0)))
      {:error :missing-cmd :message "ecvm/exec requires non-empty string :cmd"}

      (fn? (:ecvm-fn runner))
      {:ok ((:ecvm-fn runner) cmd {:read-only? ro?
                                  :task-id (:task-id runner)
                                  :loop-id (:loop-id runner)
                                  :timeout-ms (:timeout-ms args)})}

      (some? (:ecvm-vm runner))
      {:ok (ecvm-client/exec! (:ecvm-vm runner) cmd)}

      :else
      {:error :ecvm-not-bound
       :message "no ECVM lease (:ecvm-vm) or sandbox adapter (:ecvm-fn) bound to runner"})))

(defn- exec-publish [runner args]
  (let [target (str (or (:target args) ""))
        digest (:digest args)
        appr (approved? (:conn runner)
                        {:loop (:loop-id runner)
                         :task (:task-id runner)
                         :action :publish/emit
                         :target (when (> (count target) 0) target)
                         :digest digest})]
    (if-not appr
      {:denied true
       :reason :approval-required
       :target target
       :digest digest
       :message "publish/emit requires an active approval grant matching loop/target/digest"}
      (cond
        (fn? (:publish-fn runner))
        {:ok ((:publish-fn runner) (assoc args :approval (:approval/id appr)))}

        (:service args)
        (exec-gateway runner (merge {:method :post} args))

        :else
        {:error :publish-handler-missing
         :message "publish/emit requires :publish-fn on runner or :service in args"}))))

(defn invoke!
  "Invoke `action` with `args` through capability-scoped `runner`.

   Supported actions (gated by the runner's profile):
     :datom/query      {:query q :inputs [...]}
     :datom/entity     {:eid e}
     :datom/pull       {:pattern p :eid e}
     :datom/speculate  {:tx-data [...]}  (multiverse `datom/with`; never commits)
     :bus/read         {filter-opts}
     :bus/get-artifact {:ref \"bb://...\"}
     :bus/blackboard   {:loop ...}
     :bus/post         {msg}
     :bus/put-artifact {artifact-spec}
     :gateway/call     {:service :method :path :body ...}
     :ecvm/exec        {:cmd \"...\"}
     :publish/emit     {:target :digest :payload ...}

   Always returns `{:ok value}`, `{:denied true :reason ...}`, or `{:error ...}`
   and appends an audit record to Datom."
  ([runner action] (invoke! runner action {}))
  ([runner action args]
   (let [conn (:conn runner)
         chk (allows? (:profile runner) action args)
         gate-err (when (:allowed? chk) (task-gate-error runner))]
     (cond
       (not (:allowed? chk))
       (do
         (record-audit! runner action false (:reason chk) {:args-keys (vec (keys (or args {})))})
         {:denied true
          :profile (:profile runner)
          :action action
          :reason (:reason chk)
          :message (:message chk)})

       (some? gate-err)
       (do
         (record-audit! runner action false (:reason gate-err) {:state (:state gate-err)})
         (assoc gate-err :profile (:profile runner) :action action))

       :else
       (let [res
             (case action
               :datom/query
               (let [db (datom/db conn)
                     q (:query args)
                     ins (or (:inputs args) [])]
                 {:ok (apply datom/q q db ins)})

               :datom/entity
               {:ok (datom/entity (datom/db conn) (:eid args))}

               :datom/pull
               {:ok (datom/pull (datom/db conn) (:pattern args) (:eid args))}

               :datom/speculate
               ;; Multiverse speculative branch: evaluates tx-data against current db
               ;; WITHOUT committing to the live connection.
               {:ok (datom/with conn (or (:tx-data args) []))}

               :bus/read
               {:ok (bus/inbox conn (merge (when (:loop-id runner) {:loop (:loop-id runner)})
                                           (or args {})))}

               :bus/get-artifact
               {:ok (bus/get-artifact conn (:ref args))}

               :bus/blackboard
               {:ok (bus/blackboard conn (or (:loop args) (:loop-id runner)))}

               :bus/post
               (let [r (bus/post! conn (merge {:loop (:loop-id runner)
                                               :from (or (:task-id runner) "task")}
                                              args))]
                 (if (:error r) r {:ok r}))

               :bus/put-artifact
               (let [r (bus/put-artifact! conn (merge {:loop (:loop-id runner)
                                                       :author (or (:task-id runner) "task")}
                                                      args))]
                 (if (:error r) r {:ok r}))

               :gateway/call
               (exec-gateway runner args)

               :ecvm/exec
               (exec-ecvm runner args)

               :publish/emit
               (exec-publish runner args)

               {:denied true :reason :unknown-action :message (str "unsupported action: " action)})]
         (if (:denied res)
           (do
             (record-audit! runner action false (:reason res) {:message (:message res)})
             (assoc res :profile (:profile runner) :action action))
           (do
             (record-audit! runner action true (if (:error res) (str (:error res)) "ok") {})
             res)))))))
