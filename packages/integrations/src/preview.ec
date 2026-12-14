;; A bounded read-only prototype. All host values come from the fixture host.
;; No network, credential or identity assertions cross the application interface.
(ns ^:native integrations.preview
  (:require [veritas :as v]
            [datom :as d]
            [integrations.sync.observation :as obs]))

(defn choices
  "Only small, fully enumerated domains can become pickers in this prototype."
  [g]
  (let [xs (v/gen-enumerate g)]
    (when (and (vector? xs) (<= 1 (count xs) 64)) xs)))

(defn accepts? [g x]
  (boolean (some #(= x %) (choices g))))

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
      (not (and (= :read (:effect spec)) (string? (:revision spec))
                (string? (:provider spec)) (choices (:result spec))))
      {:error :unsupported-contract}
      (not (accepts? (:resource spec) resource)) {:error :invalid-resource}
      (or (nil? conn) (not= (:provider spec) (:provider conn)))
      {:error :missing-account :action :choose-account}
      (not (and (boolean? (:connected? conn)) (int? (:generation conn)) (pos? (:generation conn))))
      {:error :unverified-account}
      :else
      {:scope [(:space host) (:mode host) (:user host) (:app host)
               (:provider spec) operation (:revision spec) account (:generation conn) (:connected? conn) resource]
       :spec spec :request request :mode (:mode host)
       :initial (if (:connected? conn) :review :disconnected)})))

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
    {:status next-status :revision (inc (:revision state))}))

(def schema
  [{:db/ident :access/scope :db/valueType :db.type/term :db/index true}
   {:db/ident :access/revision :db/valueType :db.type/long}
   {:db/ident :access/status :db/valueType :db.type/keyword}
   {:db/ident :access/action :db/valueType :db.type/keyword}
   {:db/ident :access/role :db/valueType :db.type/keyword}])

(defn open-ledger []
  (d/connect (into schema obs/schema)))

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

(defn current [db plan]
  (if-let [[rev status] (last (history db plan))]
    {:status status :revision rev}
    {:status (:initial plan) :revision 0}))

(defn apply!
  "Single writer demo. The host supplies the role and re-resolves the plan.
   A view carries its scope and revision so stale approvals fail closed."
  [ledger plan expected role action]
  (if (:error plan) plan
    (let [before (current (d/db ledger) plan)
          after (step plan before role action)]
      (cond
        (not= expected [(:scope plan) (:revision before)]) {:error :stale-view}
        (nil? after) {:error :forbidden}
        :else
        (do (d/transact! ledger [{:db/id -1 :access/scope (:scope plan)
                                  :access/revision (:revision after)
                                  :access/status (:status after)
                                  :access/role role :access/action action}])
            after)))))

(defn view [db plan]
  (if (:error plan) plan
    (let [s (current db plan)]
      (assoc s :expected [(:scope plan) (:revision s)]
               :actions (transitions (:mode plan) (:status s) :owner)
               :can-run? (boolean (:run (transitions (:mode plan) (:status s) :app)))))))

(defn context [plan revision]
  {:connection (get-in plan [:request :account]) :scope (:scope plan)
   :grant-generation revision})

(defn run!
  "The fixture executor receives a validated operation only after admission.
   Spend one-use authority before dispatch. Recheck before releasing a result."
  [ledger host request expected execute now]
  (let [p (prepare host request)
        admission (apply! ledger p expected :app :run)]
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
      (contains? #{:denied :revoked} (:status v)) {:status :blocked}
      :else {:status :needs-consent :action :open-settings})))
