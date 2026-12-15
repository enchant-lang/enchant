(ns datom.replica.routing
  "One durable outbox per client session. Membership and failure domains
   come from the trusted host. Publications never authorize external commands."
  (:require [datom :as d] [datom.change.current :as current] [datom.conn :as conn] [datom.store :as store]
            [datom.replica.attributes :as a] [datom.replica.repair :as repair]))

(def schema
  (into repair/schema
    [{:db/ident :route/session :db/valueType :db.type/string :db/unique :db.unique/identity}
     {:db/ident :route/state :db/valueType :db.type/term}
     {:db/ident :route/request :db/valueType :db.type/string :db/unique :db.unique/identity}
     {:db/ident :route/edit :db/valueType :db.type/term}]))

(defn- serial! [c f]
  (a/check (store/durable? (:store c)) :durability-unavailable)
  (conn/serialized! c
    (fn []
      (let [r (f (d/db c))]
        (store/sync! (:store c)) r))))

(defn- state [db session]
  (get (current/lookup-fields db [:route/session session] [:route/state]) :route/state {:pending [] :floor [] :closed false}))
(defn- save [session next]
  {:db/id -1 :route/session session :route/state next})
(defn- valid-source? [source]
  (or (nil? source)
      (and (vector? source) (= 2 (count source)) (a/label? (first source))
           (int? (second source)) (pos? (second source)))))

(defn- validate-members [m]
  ;; An authenticated empty directory withdraws all routes. Pin its epoch
  ;; even when there is nobody to contact. A missing list is still invalid.
  (a/check (and (vector? m) (<= (count m) 64)
                (= (count m) (count (set (map :id m))))
                (every? #(and (a/label? (:id %)) (a/label? (:domain %))
                              (valid-source? (:repair-source %)) (fn? (:read %)) (fn? (:write %))) m)) :bad-membership)
  (let [stores (keep :local-store-key m)]
    (a/check (= (count stores) (count (distinct stores))) :duplicate-store))
  m)

(defn local [c p id domain]
  ;; Local paths are a negative check only. Distinct directories can
  ;; still live on the same disk. Keep this key out of wire identities.
  (let [path (:path (store/identity-of (:store c)))]
    (cond-> {:id id :domain domain
             :read (fn [floor] (a/snapshot! c p floor))
             ;; A pending outbox entry can already be durable here when
             ;; a previous reply was lost or another domain was offline.
             :write (fn [e] (:id (a/retry! c p e)))}
      (string? path) (assoc :local-store-key (a/digest path)))))

(defn client [outbox p session members copies]
  (a/check (and (a/label? session) (int? copies) (<= 1 copies 64)) :invalid-client)
  (a/check (a/valid-plan? p) :schema-mismatch)
  {:outbox outbox :plan p :session (a/digest [(:version p) session copies])
   :members members :copies copies :copy-order (atom nil)})

(defn- request [db key]
  (:route/edit (d/entity db [:route/request key])))

(defn- tail-id [db s]
  (a/check (<= (count (:floor s)) 1) :invalid-chain)
  (if-let [key (peek (:pending s))]
    (let [last-edit (request db key)]
      (a/check (:id last-edit) :invalid-chain)
      (:id last-edit))
    (first (:floor s))))

(defn- enqueue! [{:keys [session outbox plan]} nonce build]
  (a/check (a/label? nonce) :invalid-batch)
  (serial! outbox
    (fn [db]
      (let [s (state db session) id (a/digest [session nonce])
            prior (request db id)
            after (when (:causal plan) (if prior (:after prior) (tail-id db s)))
            e (build prior after id)]
        (a/validate! plan e)
        (if prior
          (a/check (= e prior) :request-conflict)
          (do
            (a/check (not (:closed s)) :draining)
            (a/check (= after (:after e)) :out-of-order)
            (a/check (< (+ (if (:causal plan) 0 (count (:floor s))) (count (:pending s))) 4096)
                     :session-full)
            (d/transact! outbox [(save session (update s :pending conj id))
                                 {:db/id -2 :route/request id :route/edit e}])))
        (:id e)))))

(defn stage!
  "Persist before sending. Match the complete original envelope on retry."
  [client e]
  (enqueue! client (:nonce e) (fn [_ _ _] e)))

(defn stage-next!
  "Persist a causal intent behind the last staged request. The supplied
   source snapshot determines observed cell tags. Retry the same nonce
   and edits to reuse the original observations even after a restart.
   The wire nonce is the session-scoped request key. Independent sessions
   may both number their first request one."
  [{:keys [plan] :as client} db nonce edits]
  (a/check (:causal plan) :causal-plan-required)
  (a/check (and (vector? edits) (every? vector? edits)) :invalid-batch)
  (enqueue! client nonce
    (fn [prior after key]
      (if prior
        (do (a/check (= edits (mapv #(subvec % 0 4) (:ops prior))) :request-conflict)
            prior)
        (a/prepare db plan key edits after)))))

(defn status [{:keys [outbox session]}]
  (serial! outbox (fn [db] (state db session))))

(defn track-reads!
  "Persistently enable monotonic reads for this session, starting with
   the next successful read. Repeated calls preserve the last observation.
   For independent orders attach :repair-source [name epoch] to each node."
  [{:keys [outbox session plan]}]
  (serial! outbox
    (fn [db]
      (let [s (state db session)]
        (or (:observation s)
            (let [initial {:through {:high 0 :prefix (:version plan)} :via nil}]
              (d/transact! outbox [(save session (assoc s :observation initial))])
              initial))))))

(defn drain! [{:keys [session outbox]}]
  (serial! outbox
    (fn [db]
      (let [s (state db session)]
        (when-not (:closed s) (d/transact! outbox [(save session (assoc s :closed true))]))
        (count (:pending s))))))

(defn- membership [members]
  (let [{:keys [epoch nodes] :as m} (members)]
    (a/check (and (int? epoch) (pos? epoch)) :bad-epoch)
    (validate-members nodes)
    m))

(defn- identity-of [m]
  [(:epoch m) (mapv (fn [node]
                     (cond-> [(:id node) (:domain node)]
                       (:repair-source node) (conj (:repair-source node))))
                   (sort-by :id (:nodes m)))])

(defn- pin!
  "Pin the highest authenticated configuration even on a failed request.
   A callback change that replaces an identity must also advance its epoch."
  [{:keys [outbox session]} m pin]
  (let [epoch (:epoch m)]
    (serial! outbox
      (fn [db]
        (let [s (state db session) old (:membership s)]
          (when (not= old pin)
            (a/check (or (nil? old) (> epoch (first old))) :membership-regression)
            (d/transact! outbox [(save session (assoc s :membership pin))]))
          (assoc m :pin pin :floor (:floor s) :observation (:observation s)
                 :outbox-basis (d/basis-t (d/db outbox))))))))

(defn- observe! [client]
  (let [m (membership (:members client))]
    (pin! client m (identity-of m))))

(defn- current? [{:keys [outbox session members] :as client} before]
  ;; Never resample a change before recording it. A transient newer
  ;; directory can disappear on the very next call. Keep directory and
  ;; storage errors outside the catch for a failed remote callback.
  (let [m (membership members) pin (identity-of m)]
    (if (= pin (:pin before))
      (let [db (d/db outbox)]
        (or (= (:outbox-basis before) (d/basis-t db))
            (= pin (:membership (state db session)))))
      (do (pin! client m pin) false))))

(defn- store-key [db]
  (let [s (:store db)]
    (when (store/durable? s)
      (let [path (:path (store/identity-of s))]
        (when (string? path) (a/digest path))))))

(defn remote-copy
  "A confirmation-only member. Supply a pinned coverage relay for this
   receiver and the owner's repair identity. It cannot accept writes."
  [id domain epoch fetch]
  (a/check (fn? fetch) :bad-membership)
  {:id id :domain domain :repair-source [id epoch] :coverage fetch
   :read (fn [_] nil) :write (fn [_] nil)})

(defn- copy-status [node plan through via]
  (try
    (if-let [fetch (:coverage node)]
      (and (nil? (:local-store-key node)) (= (:id node) (first (:repair-source node)))
           (repair/coverage-status plan via (:repair-source node) through fetch))
      (let [other ((:read node) [])
            key (when other (store-key other))]
        (and key (= key (:local-store-key node))
             (repair/check-coverage! other plan through (a/head other plan) via)
             :confirmed)))
    (catch _ nil)))

(defn failure-detector
  "Call the returned function serially. True means threshold consecutive
   misses including a final bounded confirmation. Errors propagate and
   reset the count. Suspicion only triggers a recovery attempt. It grants
   neither ownership nor permission to publish."
  [probe threshold confirm]
  (a/check (and (fn? probe) (fn? confirm) (int? threshold) (<= 1 threshold 1000000))
           :invalid-standby)
  (let [misses (atom 0)]
    (fn []
      (let [attempt (inc @misses)
            _ (reset! misses 0)
            final? (= attempt threshold)
            status (if final? (confirm) (probe))]
        (a/check (contains? #{:alive :unreachable} status) :invalid-probe)
        (when (and (= :unreachable status) (not final?)) (reset! misses attempt))
        (and final? (= :unreachable status))))))

(defn confirm-cut!
  "Check an exact input prefix of a synced local source against the
   current trusted placement. Prefer recent confirmations and active
   repairs for the same source and membership. Probe every counted
   backup on each invocation. The source can have advanced past it."
  [{:keys [plan copies copy-order] :as client} owner epoch db through]
  (a/check-cut! db plan through [])
  (a/check (and (int? copies) (<= 2 copies 64)) :invalid-client)
  (let [before (observe! client)
        home (some #(when (= owner (:id %)) %) (:nodes before))
        key (store-key db)
        via [owner epoch]]
    (a/check (and key (= key (:local-store-key home)) (= via (:repair-source home))) :wrong-source)
    (let [sources (keep :repair-source (:nodes before))]
      (a/check (= (count sources) (count (distinct (map first sources)))) :duplicate-source))
    (let [scope [via (:pin before)]
          hint (when copy-order @copy-order)
          ranks (when (= scope (:scope hint)) (:ranks hint))
          nodes (:nodes before)
          candidates (if (seq ranks) (sort-by #(get ranks (:id %) 2) nodes) nodes)
          step (fn [acc node]
                 (let [[domains order] acc]
                   (cond
                     (contains? domains (:domain node)) acc
                     (not (current? client before)) (reduced [#{} {}])
                     :else
                     (case (copy-status node plan through via)
                       :confirmed
                       (let [next (conj domains (:domain node))
                             result [next (assoc order (:id node) 0)]]
                         (if (= copies (count next)) (reduced result) result))
                       :pending [domains (assoc order (:id node) 1)]
                       acc))))
          [found order] (reduce step [#{(:domain home)} {}] candidates)
          after (observe! client)]
      (a/check (= (:pin before) (:pin after)) :membership-changed)
      ;; Retain only member preferences, including partial repairs.
      ;; A concurrent writer can change the order but never the evidence.
      (when copy-order (reset! copy-order {:scope scope :ranks order}))
      (a/check (>= (count found) copies) :insufficient-copies)
      {:copies copies :epoch (:epoch before) :directory (a/digest (:pin before))})))

(defn confirm-through!
  "Check the exact head of a synced local source against independently
   placed durable snapshots. Use trusted synced local routes or dedicated
   remote-copy members. Each replica may have a different edit order. The returned
   evidence describes this check, not future availability."
  [client owner epoch db]
  (confirm-cut! client owner epoch db (a/head db (:plan client))))

(defn deliver!
  "One durable intent per turn. Retry identical bytes on timeout, stale
   membership or insufficient independent confirmations."
  [client]
  (let [{:keys [session outbox copies]} client]
    (if-let [id (first (:pending (status client)))]
      (let [e (request (d/db outbox) id)
            _ (a/validate! (:plan client) e)
            causal? (get-in client [:plan :causal])
            ;; stage-next! binds a local nonce to this session before
            ;; hashing the edit. stage! preserves an externally supplied edit.
            _ (a/check (or (and causal? (= id (:nonce e)))
                           (= id (a/digest [session (:nonce e)]))) :request-conflict)
            before (observe! client)
            _ (when causal?
                (a/check (= (:floor before) (if-let [parent (:after e)] [parent] [])) :invalid-chain))
            domains (reduce (fn [seen node]
                              (if (current? client before)
                                (try
                                  (if (= (:id e) ((:write node) e))
                                    (conj seen (:domain node)) seen)
                                  (catch _ seen))
                                (reduced #{}))) #{} (:nodes before))
            after (observe! client)
            valid-domains (if (= (:pin before) (:pin after)) domains #{})]
        (if (>= (count valid-domains) copies)
          (serial! outbox
            (fn [db]
              (let [s (state db session)]
                (a/check (= (:pin after) (:membership s)) :membership-changed)
                (a/check (= id (first (:pending s))) :concurrent-delivery)
                (a/check (= (:floor before) (:floor s)) :concurrent-delivery)
                (d/transact! outbox
                  [(save session (assoc s :pending (vec (rest (:pending s)))
                                          :floor (if causal? [(:id e)] (conj (:floor s) (:id e)))))])
                {:status :confirmed :id (:id e) :domains valid-domains :epoch (:epoch before)})))
          {:status :pending :id (:id e) :domains valid-domains}))
      {:status :idle})))

(defn- answer! [client node floor project prior via observed]
  (when-let [db ((:read node) floor)]
    (let [p (:plan client)
          view (when project (project (:id node)))
          through (if project (:through view) (a/head db p))]
      (if project
        (a/check-cut! db p through floor)
        (doseq [id floor]
          (a/check (= (:version p) (:version (a/event db id))) :behind)))
      (when prior (repair/check-coverage! db p prior through via))
      (when observed
        (repair/check-coverage! db p (:through observed) through (:via observed)))
      (cond-> (assoc {:node (:id node) :floor floor :through through}
                     (if project :view :db) (if project view db))
        observed (assoc :observation {:through (select-keys through [:high :prefix])
                                      :via (:repair-source node)})))))

(defn- remember! [{:keys [outbox session]} before next]
  ;; The callback ran outside the writer. A concurrent read may have
  ;; advanced the session even if neither membership nor writes changed.
  (serial! outbox
    (fn [db]
      (let [s (state db session)]
        (a/check (and (= (:pin before) (:membership s))
                      (= (:floor before) (:floor s))
                      (= (:observation before) (:observation s))) :unavailable)
        (d/transact! outbox [(save session (assoc s :observation next))])))))

(defn- select! [client extra project prior via]
  (a/check (and (vector? extra) (every? string? extra)) :bad-floor)
  (let [before (observe! client)
        floor (vec (distinct (into (:floor before) extra)))
        answer (some (fn [node]
                       (if (current? client before)
                         (try
                           (answer! client node floor project prior via (:observation before))
                           (catch _ nil))
                         :changed)) (:nodes before))
        after (observe! client)]
    (a/check (and (map? answer) (= (:pin before) (:pin after))
                  (= (:floor before) (:floor after))
                  (= (:observation before) (:observation after))) :unavailable)
    (when (not= (:observation before) (:observation answer))
      (remember! client before (:observation answer)))
    answer))

(defn read!
  "Serve a pinned private snapshot covering the client's confirmed writes
   and extra edit IDs. Pass the previous answer's :through and the prior
   source [name epoch] to require monotonic reads across independent
   orders. Use nil for via when histories share a prefix."
  ([client extra] (select! client extra nil nil nil))
  ([client extra prior via]
   (a/check (map? prior) :bad-floor)
   (select! client extra nil prior via)))

(defn read-view!
  "Read a private materialization by node ID. The trusted callback returns
   its answer and :through cursor without external effects. Require the
   worker itself to cover any previous cut, even when its source is ahead.
   As for read!, the application must authorize access."
  ([client extra project]
   (a/check (fn? project) :bad-projection)
   (select! client extra project nil nil))
  ([client extra project prior via]
   (a/check (fn? project) :bad-projection)
   (a/check (map? prior) :bad-floor)
   (select! client extra project prior via)))
