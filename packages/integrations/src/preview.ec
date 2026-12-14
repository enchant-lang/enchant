;; A bounded host for reviewed reads and one-use commands. Catalog and account bindings are trusted inputs.
;; No network, credential or identity assertions cross the application interface.
(ns ^:native integrations.preview
  (:require [veritas :as v] [gateway.client :as api]
            [datom :as d]
            [datom.conn :as conn]
            [datom.store :as store]
            [integrations.sync.connected :as connected]
            [integrations.sync.observation :as obs]))

(defn choices
  "Only small, fully enumerated domains can become pickers in this prototype."
  [g]
  (let [xs (v/gen-enumerate g)]
    (when (and (vector? xs) (<= 1 (count xs) 64)) xs)))

(defn accepts? [g x]
  (boolean (some #(= x %) (choices g))))

(defn- write? [spec] (= :write (:effect spec)))

(defn- resolve-operation [spec resource]
  (if-not (write? spec) (connected/plan (:read spec) resource)
    (let [op (:write spec) intent (:intent op)
          req ((:request op) resource)]
      (when-not (and (string? intent) (re-matches #"[A-Za-z0-9_-]{1,128}" intent)
                     (fn? (:confirm op)) (= (:revision spec) (str (:revision op)))
                     (int? (:revision op)) (pos? (:revision op))
                     (= #{:method :path :body} (set (keys req)))
                     (= :post (:method req)) (map? (:body req))
                     (re-matches #"/[a-zA-Z0-9_-]+(/[a-zA-Z0-9_-]+)*" (:path req)))
        (throw (ex-info "Invalid command contract" {})))
      {:request req
       :query [:write intent (ec.io.crypto/hex-encode
                     (ec.io.crypto/sha256 (ec.data.bytes/term-encode [req (:idempotent? op)])) :lower)]})))

(defn intent-key [plan]
  (when (write? (:spec plan))
    (let [[space mode user app provider] (:scope plan)]
      (ec.io.crypto/hex-encode
        (ec.io.crypto/sha256 (ec.data.bytes/term-encode
          [space mode user app provider (get-in plan [:spec :write :intent])])) :lower))))

(defn bind-account!
  "On the trusted host, resolve one reviewed resource through the broker.
   The session owns location, generation and cache lifetime. Recheck at use."
  [session spec resource]
  (let [op (get spec (:effect spec))]
    (when-not (and (contains? #{:read :write} (:effect spec)) (string? (:provider spec))
                   (string? (:revision spec)) (= (:revision spec) (str (:revision op)))
                   (string? resource) (accepts? (:resource spec) resource) (or (write? spec) (choices (:result spec))))
      (throw (ex-info "Invalid account binding" {:reason :invalid-binding})))
    (let [req (:request (resolve-operation spec resource))
          scope (:scope (api/read-scope (:service session) (:method req) (:path req)))]
      (when-not (and (string? scope) (seq scope))
        (throw (ex-info "Broker refused account binding" {})))
      {:provider (:provider spec) :connected? true :generation (:generation session)
       :broker-scope scope :session session})))

(defn prepare
  "Resolve an app request using a trusted catalog and account directory.
   Unavailable operations return a repair action without echoing caller data."
  [host request]
  (let [{:keys [operation account resource]} request
        spec (get (:catalog host) operation)
        conn (get (:accounts host) account)]
    (cond
      (not (and (map? request) (= #{:operation :resource :account} (set (keys request)))
                (every? string? [operation resource account])))
      {:error :invalid-request}
      (not (and (contains? #{:personal :managed} (:mode host))
                (every? string? [(:space host) (:user host) (:app host)])))
      {:error :unverified-host}
      (nil? spec) {:error :missing-operation :action :request-provider}
      (not (and (string? (:revision spec)) (string? (:provider spec))
                (or (and (= :read (:effect spec)) (choices (:result spec)))
                    (and (write? spec) (:write spec) (:broker-scope conn)))))
      {:error :unsupported-contract}
      (not (accepts? (:resource spec) resource)) {:error :invalid-resource}
      (or (nil? conn) (not= (:provider spec) (:provider conn)))
      {:error :missing-account :action :choose-account}
      (not (and (boolean? (:connected? conn)) (int? (:generation conn)) (pos? (:generation conn))))
      {:error :unverified-account}
      :else
      (let [resolved (when (:broker-scope conn)
                       (try (resolve-operation spec resource) (catch e nil)))]
        (if (and (:broker-scope conn) (nil? resolved))
          {:error :unbound-operation}
          {:scope (cond-> [(:space host) (:mode host) (:user host) (:app host)
                           (:provider spec) operation (:revision spec) account
                           (:generation conn) (:connected? conn) resource]
                    resolved (conj [(:broker-scope conn)
                                    (get-in conn [:session :service])
                                    (get-in conn [:session :location]) (:query resolved)]))
           :wire (:request resolved) :spec spec :request request :mode (:mode host)
           :initial (if (:connected? conn) :review :disconnected)})))))

;; Only the host can report a successful account link. The app can only run.
;; An administrator may decide a submitted request, never initiate it.
(defn transitions [mode status role]
  (case role
    :owner
    (case status
      :review (if (= mode :managed)
                {:ask :pending :deny :denied}
                {:once :once :allow :allowed :deny :denied})
      :pending {:cancel :review}
      :once {:revoke :revoked}
      :allowed {:revoke :revoked}
      :revoking {:revoke :revoked}
      :denied {:review :review}
      :revoked {:review :review}
      :spent {:review :review}
      {})
    :admin (if (and (= mode :managed) (= status :pending))
             {:approve :allowed :decline :denied} {})
    :provider (if (= status :disconnected) {:link :review} {})
    :app (case status :once {:run :spent} :allowed {:run :allowed} {})
    {}))

(defn step [plan state role action]
  (when-let [next-status (get (transitions (:mode plan) (:status state) role) action)]
    (when-not (and (write? (:spec plan)) (= action :allow))
      {:status (if (and (write? (:spec plan)) (= action :approve)) :once next-status)
       :revision (inc (:revision state))})))

(def schema
  [{:db/ident :effect/key :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :effect/decision :db/valueType :db.type/ref}
   {:db/ident :effect/status :db/valueType :db.type/keyword}
   {:db/ident :access/stream :db/valueType :db.type/term :db/unique :db.unique/identity}
   {:db/ident :access/grants :db/valueType :db.type/term}
   {:db/ident :access/shares :db/valueType :db.type/term}
   {:db/ident :access/retiring :db/valueType :db.type/boolean :db/index true}
   {:db/ident :access/head :db/valueType :db.type/term :db/unique :db.unique/identity}
   {:db/ident :access/decision :db/valueType :db.type/ref}
   {:db/ident :access/approval :db/valueType :db.type/long}
   {:db/ident :access/scope :db/valueType :db.type/term :db/index true}
   {:db/ident :access/revision :db/valueType :db.type/long}
   {:db/ident :access/status :db/valueType :db.type/keyword}
   {:db/ident :access/action :db/valueType :db.type/keyword}
   {:db/ident :access/role :db/valueType :db.type/keyword}])

(defn open-ledger
  "Use the fixture ledger or a host-owned Datom store with both schemas."
  ([] (d/connect (into schema obs/schema)))
  ([store] (d/connect-with store (into schema obs/schema))))

(defn history
  "Read only one host-resolved scope at the supplied Datom basis."
  [db plan]
  (vec (sort-by first
         (d/q '[:find ?rev ?state ?role ?action
                :in $ ?scope
                :where [?e :access/scope ?scope] [?e :access/revision ?rev]
                       [?e :access/status ?state] [?e :access/role ?role]
                       [?e :access/action ?action]]
              db (:scope plan)))))

(defn- decision [db plan]
  (let [scope (:scope plan)
        head (when (contains? (:schema db) :access/head)
               (d/lookup-ref db [:access/head scope]))
        record (when head (d/entity db head))
        e (:access/decision record)
        row (when e (d/entity db e))]
    (if head
      (do
        (when-not (and (= scope (:access/scope row)) (:access/approval row))
          (throw (ex-info "Incomplete access ledger" {})))
        {:revision (:access/revision row)
         :status (if (:access/retiring record) :revoking (:access/status row))
         :approval (:access/approval row)})
      (let [events (history db plan)]
        (if-let [[rev status] (last events)]
          {:revision rev :status status
           :approval (first (last (remove #(= :run (nth % 3)) events)))}
          {:status (:initial plan) :revision 0})))))

(defn current [db plan]
  (dissoc (decision db plan) :approval))

(defn- approval [db scope]
  (let [s (decision db {:scope scope})]
    (when (= :allowed (:status s)) (:approval s))))

(defn- stored-pins [db key]
  (when-let [id (d/lookup-ref db [:access/stream key])]
    (or (:access/grants (d/entity db id))
        (throw (ex-info "Incomplete stream binding" {:kind :invalid-binding})))))

(defn- shares [db scope]
  (when-let [id (d/lookup-ref db [:access/head scope])]
    (:access/shares (d/entity db id))))

(defn- share-link [db scope key context]
  (let [id (d/lookup-ref db [:access/head scope])
        links (assoc (or (shares db scope) {}) key context)]
    (when-not (and id (<= (count links) 64))
      (throw (ex-info "Expected indexed approval with room for a stream" {:kind :invalid-binding})))
    {:db/id id :access/shares links}))

(defn- pin! [ledger key context host requests shared? chosen]
  (when-not (and (store/durable? (:store ledger)) (some? key) (some? context)
                 (vector? requests) (<= 1 (count requests) 64))
    (throw (ex-info "Expected durable read dependencies" {:kind :invalid-binding})))
  (let [scopes (mapv (fn [req]
                       (let [plan (prepare host req)
                             session (get-in host [:accounts (:account req) :session])]
                         (when-not (and (= :read (get-in plan [:spec :effect]))
                                        (:wire plan) (identical? ledger (:conn session)))
                           (throw (ex-info "Expected a reviewed read" {:kind :invalid-binding})))
                         (:scope plan))) requests)]
    (conn/serialized! ledger
      (fn []
        (let [db (d/db ledger)
              pins (into {} (map (fn [scope] [scope (approval db scope)])) scopes)
              prior (stored-pins db key)
              id (when shared? (or (get prior 2)
                                   (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 32) :lower)))
              value (cond-> [context pins] shared? (conj id))]
          (when-not (every? pos-int? (vals pins))
            (throw (ex-info "Standing approval required" {:kind :not-approved})))
          (when (or (and chosen (not= chosen id)) (and prior (not= value prior)))
            (throw (ex-info "Stream already bound" {:kind :binding-changed})))
          (when-not prior
            ;; Record every reverse dependency before a majority may
            ;; accept a grant. A crash can leave an extra veto, never a gap.
            (let [tx [{:db/id -1 :access/stream key :access/grants value}]]
              (d/transact! ledger
                (if shared? (into tx (map #(share-link db % key context)) (keys pins)) tx))))
          (store/sync! (:store ledger))
          (or id :bound))))))

(defn pin-reads!
  "Bind a trusted host's exact read approvals. Rebinding is forbidden."
  [ledger key context host requests]
  (pin! ledger key context host requests false nil))

(defn pin-shared!
  "Register a dedicated stream before voting. Revocation must now
   withdraw every registered stream, including interrupted enrollments."
  [ledger key context host requests chosen]
  (pin! ledger key context host requests true chosen))

(defn reads-current?
  "Check one durable binding against its indexed approval heads. An app
   run preserves approval. Revocation and reapproval change it permanently."
  [db key context]
  (let [[expected pins] (stored-pins db key)]
    (when-not (and (= expected context) (map? pins) (<= 1 (count pins) 64))
      (throw (ex-info "Missing or mismatched stream binding" {:kind :invalid-binding})))
    (every? (fn [[scope rev]] (and (pos-int? rev) (= rev (approval db scope)))) pins)))

(defn- forget-share! [ledger key]
  ;; Only a permanently closed stream reaches here. Unlink it from all
  ;; its scopes in one turn. Keep the immutable pin to forbid rebinding.
  (conn/serialized! ledger
    (fn []
      (let [db (d/db ledger)
            [_ pins id] (stored-pins db key)
            unlink (fn [scope]
                     (let [links (shares db scope)]
                       (when (contains? links key)
                         {:db/id (d/lookup-ref db [:access/head scope])
                          :access/shares (dissoc links key)})))
            tx (into [] (keep unlink) (keys pins))]
        (when-not id (throw (ex-info "Missing stream pin" {:kind :invalid-binding})))
        (when (seq tx) (d/transact! ledger tx))
        (store/sync! (:store ledger))))))

(defn- apply-in-turn!
  "The host supplies the role and re-resolves the plan.
   A view carries its scope and revision so stale approvals fail closed."
  [ledger plan expected role action]
  (if (:error plan) plan
    (let [before (decision (d/db ledger) plan)
          after (step plan before role action)
          key (when (= action :run) (intent-key plan))
          links (when (= action :revoke) (shares (d/db ledger) (:scope plan)))
          approval (if (= action :run) (:approval before) (:revision after))]
      (cond
        (not= expected [(:scope plan) (:revision before)]) {:error :stale-view}
        (nil? after) {:error :forbidden}
        (seq links) {:error :withdrawal-required}
        (and key (not (store/durable? (:store ledger)))) {:error :durable-ledger-required}
        (and key (d/lookup-ref (d/db ledger) [:effect/key key])) {:error :already-attempted}
        :else
        (let [tx [{:db/id -1 :access/scope (:scope plan)
                   :access/revision (:revision after) :access/status (:status after)
                   :access/role role :access/action action :access/approval approval}
                  (cond-> {:db/id -2 :access/head (:scope plan) :access/decision -1}
                    (= :revoking (:status before)) (assoc :access/retiring false))]]
          (d/transact! ledger (cond-> tx
                                key (conj {:db/id -3 :effect/key key :effect/decision -1
                                           :effect/status :uncertain})))
          (when (store/durable? (:store ledger)) (store/sync! (:store ledger)))
          (assoc after :approval approval))))))

(defn apply!
  "Check and spend the expected revision in one writer turn. Network work
   runs after this turn has completed."
  [ledger plan expected role action]
  (dissoc (conn/serialized! ledger (fn [] (apply-in-turn! ledger plan expected role action))) :approval))

(defn- begin-revocation! [ledger plan expected]
  (conn/serialized! ledger
    (fn []
      (let [db (d/db ledger) before (decision db plan) scope (:scope plan)
            links (shares db scope)]
        (cond
          (not= expected [scope (:revision before)]) {:error :stale-view}
          (nil? (step plan before :owner :revoke)) {:error :forbidden}
          (empty? links) (dissoc (apply-in-turn! ledger plan expected :owner :revoke) :approval)
          :else
          (do
            ;; Close local admission and freeze the dependency set before
            ;; the first network request. Keep this intent across a crash.
            (when-not (= :revoking (:status before))
              (d/transact! ledger [{:db/id (d/lookup-ref db [:access/head scope])
                                    :access/retiring true}]))
            (store/sync! (:store ledger))
            {:links links}))))))

(defn revoke-through!
  "Trusted owner path. Persist intent, then confirm each closure outside
   the writer turn. An unavailable majority leaves a resumable intent."
  [ledger plan expected close!]
  (let [start (if (:error plan) plan (begin-revocation! ledger plan expected))
        retire (fn [[key context]]
                 (when (true? (close! key context))
                   (forget-share! ledger key)
                   true))]
    (cond
      (nil? (:links start)) start
      (every? retire (:links start)) (apply! ledger plan expected :owner :revoke)
      :else {:error :withdrawal-required})))

(defn pending-revocations
  "Trusted host only. Enumerate unfinished owner requests by index."
  [db]
  (vec (d/q '[:find ?scope ?revision
              :where [?h :access/retiring true]
                     [?h :access/head ?scope]
                     [?h :access/decision ?e]
                     [?e :access/revision ?revision]]
            db)))

(defn view [db plan]
  (if (:error plan) plan
    (let [s (current db plan) k (intent-key plan)
          attempted? (and k (d/lookup-ref db [:effect/key k]))]
      (assoc s :expected [(:scope plan) (:revision s)]
               :actions (cond-> (transitions (:mode plan) (:status s) :owner)
                          (write? (:spec plan)) (dissoc :allow))
               :can-run? (boolean (and (not attempted?) (:run (transitions (:mode plan) (:status s) :app))))))))

(defn context [plan revision]
  {:connection (get-in plan [:request :account]) :scope (:scope plan)
   :grant-generation revision})

(defn run!
  "The fixture executor receives a validated operation only after admission.
   Spend one-use authority before dispatch. Recheck before releasing a result."
  [ledger host request expected execute now]
  (let [p (prepare host request)
        admission (if (write? (:spec p)) {:error :unsupported-contract}
                    (apply! ledger p expected :app :run))]
    (if (:error admission) admission
      (let [value (try (execute (:request p)) (catch e nil))
            revision (:revision admission)]
        (cond
          (not= admission (current (d/db ledger) p)) {:error :access-changed}
          (not (accepts? (get-in p [:spec :result]) value)) {:error :invalid-result}
          :else
          (do (obs/put! ledger (context p revision) [(:operation request) (:resource request)]
                        {:at now :expires-at (+ now 60) :complete? true :payload value})
              {:ok value :revision revision}))))))

(defn need
  "App-visible readiness. A check has no effects and carries no authority."
  [db host request]
  (let [p (prepare host request)
        v (view db p)]
    (cond
      (:error v) v
      (:can-run? v) {:status :ready}
      (= :pending (:status v)) {:status :pending}
      (= :disconnected (:status v)) {:status :needs-account :action :sign-in}
      (contains? #{:denied :revoking :revoked} (:status v)) {:status :blocked}
      :else {:status :needs-consent :action :open-settings})))

(defn resume-evidence
  "Host-only continuation. Reconstruct the exact current read and verify the
   receipt at this basis. The caller must recheck the broker before release."
  [ledger host p receipt]
  (when (and receipt (:wire p) (= :read (get-in p [:spec :effect])))
    (let [db (d/db ledger)
          state (decision db p)
          binding (get-in host [:accounts (get-in p [:request :account])])
          session (:session binding)
          scope (:broker-scope binding)
          ctx {:connection (:service session) :grant-generation (:generation session)
               :scope [(:location session) scope]}]
      (when (and (= :allowed (:status state)) (string? scope) (seq scope)
                 (= (:generation binding) (:generation session))
                 (identical? ledger (:conn session))
                 (= ctx (:context receipt)) (= (:ttl session) (:ttl receipt)))
        (let [op (assoc (get-in p [:spec :read]) :request (fn [_] (:wire p))
                        :partition [(:scope p) (:approval state)])
              resolved (connected/plan op (get-in p [:request :resource]))]
          (when (= (:query resolved) (:query receipt))
            (let [row (connected/query-at db receipt (connected/now))]
              (when (and row (accepts? (get-in p [:spec :result]) (:value row)))
                {:ok (:value row) :revision (:revision state) :plan p :continued? true
                 :session (assoc session :expected-scope scope)
                 :receipt receipt :observation (:observation row)}))))))))

(defn read-evidence!
  "Host only. Retain a receipt for a final check across several reads."
  [ledger host request expected mode]
  (let [p (prepare host request)
        account (get-in host [:accounts (:account request)])
        session (:session account)
        scope (:broker-scope account)
        op (get-in p [:spec :read])
        domain (get-in p [:spec :result])]
    (cond
      (:error p) p
      (write? (:spec p)) {:error :unsupported-contract}
      (not (and (map? session) (identical? ledger (:conn session)) (= (:generation session) (:generation account))
                (string? scope) (seq scope) (map? op)
                (= (str (:revision op)) (get-in p [:spec :revision]))))
      {:error :unbound-operation}
      :else
      (let [spent (conn/serialized! ledger (fn [] (apply-in-turn! ledger p expected :app :run)))
            admission (dissoc spent :approval)]
        (if (:error admission) admission
          (try
            (let [approval (:approval spent)
                  project (:project op)
                  checked (assoc op :request (fn [_] (:wire p)) :partition [(:scope p) approval]
                            :project (fn [resource body]
                                       (let [value (project resource body)]
                                         (when (and (accepts? domain value)
                                                    (= admission (current (d/db ledger) p)))
                                           value))))
                  result (connected/read! (assoc session :expected-scope scope)
                                          checked (:resource request) mode)]
              (cond
                (not= admission (current (d/db ledger) p)) {:error :access-changed}
                (not (accepts? domain (:value result))) {:error :invalid-result}
                :else {:ok (:value result) :revision (:revision admission)
                       :plan p :session (assoc session :expected-scope scope)
                       :source (:source result) :receipt (:receipt result) :observation (:observation result)}))
            (catch e {:error :read-unavailable})))))))

(defn run-connected!
  "App-visible result of one authorized operation."
  [ledger host request expected]
  (select-keys (read-evidence! ledger host request expected :prefer-cache)
               [:ok :revision :error :action]))

(defn invalidate-read!
  "Trusted feed handler. Supersede only the observation under this approval.
   An invalidation grants no permission and dispatches no provider read."
  [ledger host request]
  (let [p (prepare host request)
        account (get-in host [:accounts (:account request)])
        session (:session account)]
    (when-not (and (:wire p) (= :read (get-in p [:spec :effect]))
                   (identical? ledger (:conn session)))
      (throw (ex-info "Unbound read" {})))
    (let [state (decision (d/db ledger) p)]
      (when (= :allowed (:status state))
        (connected/invalidate! (assoc session :expected-scope (:broker-scope account))
          (assoc (get-in p [:spec :read]) :request (fn [_] (:wire p))
                 :partition [(:scope p) (:approval state)])
          (:resource request))))))
