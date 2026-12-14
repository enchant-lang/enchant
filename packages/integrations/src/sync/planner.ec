(ns ^:native integrations.sync.planner
  "Trusted host planner for bounded dependent reads. The left result names
   a resource in a second reviewed operation. Keep plans and ticks private."
  (:require [integrations.preview :as access] [integrations.sync.connected :as connected]
            [datom :as d] [datom.change.dbsp.join :as join] [datom.change.dbsp :as dbsp] [compiler.datalog.relation :as rel]))

(defn- ensure! [ok]
  (when-not ok (throw (ex-info "Relationship unavailable" {}))))

(defn plan
  "Compile two host-selected {operation account} templates and a root set.
   No authority, network or storage effects. No arbitrary provider URLs."
  [host left roots right]
  (let [spec (get-in host [:catalog (:operation left)])
        target (get-in host [:catalog (:operation right)])
        targets (when (and (= :read (:effect spec)) (= :read (:effect target)))
                  (access/choices (:result spec)))]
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

(defn- fetch! [ledger host template id refresh prior]
  (let [req (assoc template :resource id)
        p (access/prepare host req)
        force? (contains? refresh req)]
    (or (when-not force? (access/resume-evidence ledger host p prior))
        (let [v (access/view (d/db ledger) p)]
          ;; A reusable relationship must never promote one-shot consent.
          (ensure! (= :allowed (:status v)))
          (let [e (access/read-evidence! ledger host req (:expected v)
                                         (if force? :refresh :prefer-cache))]
            (ensure! (:receipt e))
            e)))))

(defn- stage! [ledger host template ids refresh prior]
  (reduce (fn [m id]
            (assoc m id (fetch! ledger host template id refresh (get prior id))))
          {} ids))

(defn- validate! [db at e]
  (let [now (access/current db (:plan e))
        row (connected/query-at db (:receipt e) at)]
    (ensure! (and (= :allowed (:status now)) (= (:revision e) (:revision now))
                  (= (:observation e) (:observation row)) (= (:ok e) (:value row))))
    (:expires-at row)))

(defn- project [evidence key]
  (reduce (fn [m [id e]] (assoc m id {:id id key (:ok e)})) {} evidence))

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
          l (stage! ledger host left roots refresh (get-in previous [:proof :left]))
          ;; A dependent call can itself disclose a preference. Recheck the
          ;; whole left stage before selecting a remote target, and again at release.
          _ (doseq [e (vals l)]
              (connected/context! (:session e) (get-in e [:plan :wire :path])))
          input-db (d/db ledger) input-time (connected/now)
          _ (doseq [e (vals l)] (validate! input-db input-time e))
          demanded (distinct (map :ok (vals l)))
          r (stage! ledger host right demanded refresh (get-in previous [:proof :right]))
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
                 (join/changes (:l-map before) (project l :target))
                 (join/changes (:r-by-k before) (project r :value)))
          rows (reduce (fn [m [sign [a b]]]
                         (if (neg? sign) (dissoc m (:id a))
                           (assoc m (:id a) [(:target a) (:value b)])))
                       (if (= partition (:partition previous)) (:rows previous) {})
                       (:delta step))
          checked (connected/now)]
      (ensure! (and (<= at checked) (< checked expiry)
                    (= (d/basis-t db) (d/basis-t (d/db ledger)))))
      (assoc step :partition partition :rows rows :basis (d/basis-t db) :at at
                  :valid-until expiry :continued (count (filter :continued? evidence))
                  :proof {:left (receipts l) :right (receipts r)}))
    (catch e {:error :relationship-unavailable})))

(defn patch
  "Project a successful private tick onto a trusted ordered stream. Start
   every new authority partition at position one with nil previous. The
   publisher supplies the actual predecessor and fences concurrent writers.
   Only internal replicas with the same data permissions may receive this."
  [stream position previous tick]
  (ensure! (and (string? stream) (seq stream) (int? position) (pos? position)
                (:state tick) (:partition tick)
                (if (= 1 position) (nil? previous)
                  (and (:state previous) (= (:partition previous) (:partition tick))))))
  {:lineage stream :position position
   :left (join/changes (get-in previous [:state :l-map]) (get-in tick [:state :l-map]))
   :right (join/changes (get-in previous [:state :r-by-k]) (get-in tick [:state :r-by-k]))})

;; A stage reads a root or one earlier stage's result. Multiple stages may
;; consume the same result. Only the trusted host selects these edges.
(defn graph [host roots stages]
  (ensure! (and (vector? roots) (<= 1 (count roots) 64)
                (vector? stages) (<= 1 (count stages) 16)))
  (let [ids (vec (distinct roots))
        bounds
        (mapv (fn [i]
                (let [{:keys [from operation] :as stage} (nth stages i)
                      template (dissoc stage :from)
                      spec (get-in host [:catalog operation])]
                  (ensure! (and (= :read (:effect spec))
                                (= #{:operation :account} (set (keys template)))
                                (or (nil? from) (and (int? from) (<= 0 from) (< from i)))))
                  (let [domain (if (nil? from) ids
                                 (access/choices (get-in host [:catalog (:operation (nth stages from)) :result])))]
                    (ensure! (and (seq domain) (every? string? domain)))
                    (doseq [id domain]
                      (ensure! (:wire (access/prepare host (assoc template :resource id)))))
                    (min (count ids) (count domain)))))
              (range (count stages)))]
    {:roots ids :stages stages
     :explain {:strategy :distinct-per-stage :max-reads (reduce + 0 bounds) :bounds bounds}}))

(defn- validate-all! [ledger evidence]
  (doseq [e (vals evidence)]
    (connected/context! (:session e) (get-in e [:plan :wire :path])))
  (let [db (d/db ledger) at (connected/now)
        until (reduce min (map #(validate! db at %) (vals evidence)))
        checked (connected/now)]
    (ensure! (and (<= at checked) (< checked until)
                  (= (d/basis-t db) (d/basis-t (d/db ledger)))))
    {:basis (d/basis-t db) :at at :valid-until until}))

(defn- requests [paths stage]
  (let [from (:from stage)]
    (reduce (fn [m [root values]]
              (assoc m root (assoc (dissoc stage :from)
                                   :resource (if (nil? from) root (nth values from)))))
            {} paths)))

(defn- extend-paths [paths by-root lookup]
  (reduce (fn [m [root req]]
            (assoc m root (conj (get paths root []) (lookup req)))) {} by-root))

(defn trace-at
  "Trusted historical replay. Return value paths and the observation IDs
   supporting each one. Never use historical receipts as current authority."
  [db tick]
  (ensure! (= (:basis tick) (d/basis-t db)))
  (let [proof (reduce (fn [m [req receipt]]
                        (let [row (connected/query-at db receipt (:at tick))]
                          (ensure! row)
                          (assoc m req row))) {} (:proof tick))]
    (reduce (fn [{:keys [rows observations]} stage]
              (let [by-root (requests rows stage)]
                {:rows (extend-paths rows by-root #(get-in proof [% :value]))
                 :observations (extend-paths observations by-root #(get-in proof [% :observation]))}))
            {:rows (zipmap (get-in tick [:graph :roots]) (mapv (fn [_] []) (get-in tick [:graph :roots]))) :observations {}}
            (get-in tick [:graph :stages]))))

(defn- resolve-stage! [ledger host prior evidence needed limits used]
  (loop [todo needed ev evidence spent used]
    (if (empty? todo) {:evidence ev :spent spent}
      (let [req (first todo) p (access/prepare host req)
            provider (get-in p [:spec :provider])
            reuse (access/resume-evidence ledger host p (get-in prior [:proof req]))
            n (get spent provider 0)]
        ;; Reserve a slot before any operation that may dispatch. A cache
        ;; hit releases it. No partial rows escape a scheduling boundary.
        (if (and (nil? reuse) (>= n (get limits provider 1024)))
          {:deferred provider :proof (receipts ev) :spent spent :rows {}}
          (let [e (or reuse (fetch! ledger host (dissoc req :resource) (:resource req) #{} nil))]
            (recur (rest todo) (assoc ev req e)
                   (if (= :provider (:source e)) (assoc spent provider (inc n)) spent))))))))

(defn run-graph!
  "Trusted host only. Limit distinct reads and optionally provider dispatches
   per tick. Pass a deferred result back as prior to resume. Suppress output
   on any error or deferral. The host owns scheduling and retry deadlines."
  ([ledger host query prior budget] (run-graph! ledger host query prior budget {}))
  ([ledger host query prior budget limits]
   (try
     (let [{:keys [roots stages]} query]
       (ensure! (and (= query (graph host roots stages)) (int? budget) (pos? budget)
                     (map? limits) (every? string? (keys limits))
                     (every? #(and (int? %) (<= 0 %)) (vals limits))))
       (loop [remaining stages paths (zipmap roots (mapv (fn [_] []) roots)) evidence {} used {}]
         (if (seq remaining)
           (let [stage (first remaining) by-root (requests paths stage)
                 needed (filterv #(not (contains? evidence %)) (distinct (vals by-root)))]
             (ensure! (<= (+ (count evidence) (count needed)) budget))
             (when (some? (:from stage)) (validate-all! ledger evidence))
             (let [step (resolve-stage! ledger host prior evidence needed limits used)
                   next-evidence (:evidence step)]
               (if (:deferred step) step
                 (recur (rest remaining)
                        (extend-paths paths by-root #(get-in next-evidence [% :ok]))
                        next-evidence (:spent step)))))
           (assoc (validate-all! ledger evidence)
                  :graph query :rows paths :proof (receipts evidence) :spent used
                  :reads (count evidence)
                  :sources (frequencies (map #(if (:continued? %) :continued (:source %)) (vals evidence)))))))
     (catch e {:error :relationship-unavailable :rows {}}))))

(defn inspect-graph
  "Host-only diagnostics. Count evidence without returning paths, identity
   scopes or values. A cached candidate still needs live broker checks."
  [ledger host tick]
  (let [proof (:proof tick)
        per-provider
        (reduce (fn [out [req receipt]]
                  (let [p (access/prepare host req)
                        service (get-in p [:spec :provider] "unbound")
                        fresh? (access/resume-evidence ledger host p receipt)
                        bucket (if fresh? :reusable :needs-check)
                        counts (get out service {})]
                    (assoc out service (assoc counts bucket (inc (get counts bucket 0))))))
                {} proof)]
    {:basis (:basis tick) :valid-until (:valid-until tick) :providers per-provider
     :deferred (:deferred tick) :spent (:spent tick) :sources (:sources tick)}))

(defn listen! [ledger]
  "Call from a dedicated host process before the initial tick.
   Call datom/unlisten! in finally. Only basis notifications enter the mailbox."
  (d/listen! ledger {:payload :basis :attrs #{:access/decision :observation/latest}}))

(defn next-graph!
  "Wake on invalidation or consent change, or poll by the freshness deadline.
   Broker changes can happen outside Datom. Recheck before every disclosure."
  [ledger host query prior budget limits wait-ms]
  (ensure! (and (int? wait-ms) (<= 0 wait-ms 60000)))
  (let [now (connected/now)
        delay (max 0 (min wait-ms (- (or (:valid-until prior) now) now)))]
    (when (= (:basis prior) (d/basis-t (d/db ledger)))
      (loop []
        (let [remaining (max 0 (- (+ now delay) (connected/now)))
              signal (receive [:datom/changed basis _attrs] basis (after remaining nil))]
          (when (and signal (<= signal (:basis prior)) (pos? remaining)) (recur)))))
    (run-graph! ledger host query prior budget limits)))
