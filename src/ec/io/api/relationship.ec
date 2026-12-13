(ns ^:native ec.io.api.relationship
  "Trusted host planner for bounded dependent reads. The left result names
   a resource in a second reviewed operation. Keep plans and ticks private."
  (:require [ec.io.api.access :as access] [connector.connected :as connected]
            [datom :as d] [datom.dbsp :as dbsp] [datom.query.relation :as rel]))

(defn- ensure! [ok]
  (when-not ok (throw (ex-info "Relationship unavailable" {}))))

(defn plan
  "Compile two host-selected {operation account} templates and a root set.
   No authority, network or storage effects. No arbitrary provider URLs."
  [host left roots right]
  (let [spec (get-in host [:catalog (:operation left)])
        target (get-in host [:catalog (:operation right)])
        targets (when (and spec target) (access/choices (:result spec)))]
    (ensure! (and (vector? roots) (<= 1 (count roots) 64)
                  (every? #(= #{:operation :account} (set (keys %))) [left right])
                  (seq targets) (every? string? targets)
                  (every? #(access/accepts? (:resource target) %) targets)))
    (let [ids (vec (distinct roots))]
      (doseq [[template resources] [[left ids] [right targets]] id resources]
        (ensure! (:wire (access/prepare host (assoc template :resource id)))))
      {:left left :right right :roots ids
       :explain {:strategy :distinct-dependent-lookup :join :keyed-inner
                 :left-reads (count ids) :max-right-reads (min (count targets) (count ids))}})))

(defn- fetch! [ledger host template id mode]
  (let [req (assoc template :resource id)
        p (access/prepare host req)
        v (access/view (d/db ledger) p)]
    ;; A reusable relationship must never promote one-shot consent.
    (ensure! (= :allowed (:status v)))
    (let [e (access/read-evidence! ledger host req (:expected v) mode)]
      (ensure! (:receipt e))
      e)))

(defn- stage! [ledger host template ids refresh]
  (reduce (fn [m id]
            (assoc m id (fetch! ledger host template id
                                (if (contains? refresh (assoc template :resource id))
                                  :refresh :prefer-cache))))
          {} ids))

(defn- validate! [db at e]
  (let [now (access/current db (:plan e))
        row (connected/query-at db (:receipt e) at)]
    (ensure! (and (= :allowed (:status now)) (= (:revision e) (:revision now))
                  (= (:observation e) (:observation row)) (= (:ok e) (:value row))))
    (:expires-at row)))

(defn- project [evidence key]
  (reduce (fn [m [id e]] (assoc m id {:id id key (:ok e)})) {} evidence))

(defn- changes [old new]
  (reduce (fn [m id]
            (if (= (get old id) (get new id)) m (assoc m id (get new id))))
          {} (into (set (keys old)) (keys new))))

(defn- receipts [evidence]
  (reduce (fn [m [id e]] (assoc m id (:receipt e))) {} evidence))

(defn replay
  "Pure historical oracle. Missing either dependency suppresses that row."
  [db proof at]
  (reduce (fn [out [id receipt]]
            (let [k (:value (connected/query-at db receipt at))
                  r (get-in proof [:right k])
                  row (when r (connected/query-at db r at))]
              (if row (assoc out id [k (:value row)]) out)))
          {} (:left proof)))

(rel/defrelation :~connector/dependent-read
  {:arity 3 :modes #{:ff :bf}
   :reads #{:observation/query-key :observation/at :observation/expires-at
            :observation/complete? :observation/payload}
   :provider (fn [db _ bounds [proof at]]
               (let [id (:e bounds)
                     subset (if id (assoc proof :left (select-keys (:left proof) [id])) proof)]
                 (mapv (fn [[root [k v]]] [root k v]) (replay db subset at))))})

(defn tick!
  "Refresh selected requests. Return a private tick or a bounded error.
   Rebuild after restart with nil previous. Never serve a previous tick on error."
  [ledger host query previous refresh]
  (try
    (let [{:keys [left roots right]} query
          _ (ensure! (= query (plan host left roots right)))
          l (stage! ledger host left roots refresh)
          demanded (distinct (map :ok (vals l)))
          r (stage! ledger host right demanded refresh)
          evidence (concat (vals l) (vals r))
          _ (doseq [e evidence]
              (connected/context! (:session e) (get-in e [:plan :wire :path])))
          db (d/db ledger) at (connected/now)
          expiry (reduce min (map #(validate! db at %) evidence))
          partition [(select-keys host [:space :user :app :mode])
                     (mapv (fn [template]
                             [template (get-in host [:catalog (:operation template) :revision])
                              (select-keys (get-in host [:accounts (:account template)])
                                           [:provider :generation :broker-scope])
                              (get-in host [:accounts (:account template) :session :location])])
                           [left right])]
          before (if (= partition (:partition previous)) (:state previous)
                   @(:state (dbsp/create-join [] [] :id :id :target :id)))
          step (dbsp/join-step {:left-fk :target} before
                 (changes (:l-map before) (project l :target))
                 (changes (:r-by-k before) (project r :value)))
          rows (reduce (fn [m [id [a b]]] (assoc m id [(:target a) (:value b)]))
                       {} (get-in step [:state :joined]))
          checked (connected/now)]
      (ensure! (and (<= at checked) (< checked expiry)
                    (= (d/basis-t db) (d/basis-t (d/db ledger)))))
      (assoc step :partition partition :rows rows :basis (d/basis-t db) :at at
                  :proof {:left (receipts l) :right (receipts r)}))
    (catch e {:error :relationship-unavailable})))
