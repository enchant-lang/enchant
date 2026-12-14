(ns datom.replica.attributes
  "Opt-in private replicated attributes. One schema per scoped history.
   Stable subject strings travel between peers. Datom entity IDs stay local."
  (:require [datom :as d] [datom.db :as db] [datom.change.current :as current] [datom.conn :as conn] [datom.store :as store]))

(def schema
  [{:db/ident :sync/cell :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :sync/subject :db/valueType :db.type/string}
   {:db/ident :sync/attr :db/valueType :db.type/keyword}
   {:db/ident :sync/state :db/valueType :db.type/term}
   {:db/ident :sync/value :db/valueType :db.type/term}
   {:db/ident :sync/id :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :sync/change :db/valueType :db.type/term}
   {:db/ident :sync/edit :db/valueType :db.type/term}
   {:db/ident :sync/slot :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :sync/prefix :db/valueType :db.type/string}
   {:db/ident :sync/scope :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :sync/version :db/valueType :db.type/string}
   {:db/ident :sync/high :db/valueType :db.type/long}])

(defn check [ok kind]
  (when-not ok (throw (ex-info "Replicated attribute refused" {:kind kind}))))
(defn digest [xs]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (ec.data.bytes/term-encode xs)) :lower))
(defn label? [s] (and (string? s) (re-matches #"[A-Za-z0-9_.-]{1,128}" s)))
(defn plan [scope policies]
  (check (and (label? scope) (map? policies) (<= 1 (count policies) 128)
              (every? keyword? (keys policies))
              (every? #{:register :set :counter} (vals policies))) :invalid-policy)
  {:scope scope :policies policies
   :version (digest ["attributes.v1" scope (mapv (fn [k] [k (get policies k)]) (sort-by str (keys policies)))])})

(defn causal-plan
  "New history with optional predecessor edges between edits. A predecessor
   orders delivery across cells. Only observed cell tags withdraw values."
  [scope policies]
  (let [base (plan scope policies)]
    (assoc base :causal true :version (digest ["attributes.causal.v2" (:version base)]))))

(defn valid-plan? [p]
  (= p ((if (:causal p) causal-plan plan) (:scope p) (:policies p))))

(defn storage-version [p layout]
  (check (contains? #{:plain :packed} layout) :invalid-layout)
  (if (= layout :packed) (str "packed.v1/" (:version p)) (:version p)))

(defn tip [db p]
  (check (valid-plan? p) :schema-mismatch)
  (let [r (current/lookup-fields db [:sync/scope (:scope p)] [:sync/version :sync/high :sync/prefix])
        version (:sync/version r)
        layout (if (or (nil? r) (= version (:version p))) :plain :packed)]
    (when r (check (= version (storage-version p layout)) :schema-mismatch))
    {:high (get r :sync/high 0) :prefix (get r :sync/prefix (:version p)) :layout layout}))

(defn head [db p] (dissoc (tip db p) :layout))

(defn stored-edit [layout e]
  ;; Only the local term changes. Hash the original vectors on decode.
  (if (= layout :packed)
    (tuple :edit.v1 (:version e) (:nonce e)
           (apply tuple (mapv (fn [[s k op x seen]] (tuple s k op x (apply tuple seen))) (:ops e)))
           (:after e))
    e))

(defn unpack-edit [raw]
  (if-not (tuple? raw) raw
    (let [[tag version nonce rows after] (vec raw)]
      (check (and (= :edit.v1 tag) (= 5 (count raw)) (tuple? rows) (<= 1 (count rows) 64)
                  (or (nil? after) (string? after))) :invalid-envelope)
      (let [ops (mapv (fn [r]
                        (check (and (tuple? r) (= 5 (count r)) (tuple? (elem r 4))) :invalid-envelope)
                        (assoc (vec r) 4 (vec (elem r 4)))) rows)
            id (digest (cond-> [version nonce ops] after (conj after)))]
        (cond-> {:id id :version version :nonce nonce :ops ops} after (assoc :after after))))))

(defn- expand [row]
  (if (tuple? (:sync/edit row))
    (let [edit (unpack-edit (:sync/edit row))]
      (check (= (:sync/id row) (:id edit)) :history-mismatch)
      (assoc row :sync/edit edit))
    row))

(defn entry [db p i]
  ;; A pinned source can serve many pages. Hydrate without retaining every
  ;; completed slot in the basis-wide entity cache.
  (expand (first (db/entities db [[:sync/slot (str (:scope p) "/" i)]]))))
(defn prefix-at
  "Read just the digest of a slot in a validated local history."
  [db p i]
  (if (zero? i) (:version p)
    (:sync/prefix (current/lookup-fields db [:sync/slot (str (:scope p) "/" i)] [:sync/prefix]))))
(defn event [db id] (:sync/edit (expand (d/entity db [:sync/id id]))))
(defn- cell-id [p subject attr] (digest [(:version p) subject attr]))
(defn- row [db p s a] (current/lookup-fields db [:sync/cell (cell-id p s a)] [:sync/state :sync/value]))

(defn- checked-edit [row p high id]
  (let [row (expand row) slot (:sync/slot row) offset (inc (count (:scope p)))
        n (when (and (string? slot) (< offset (count slot))) (parse-long (subs slot offset)))]
    (check (and (= id (:sync/id row) (get-in row [:sync/edit :id]))
                (= (:version p) (get-in row [:sync/edit :version]))
                (int? n) (<= 1 n high) (= slot (str (:scope p) "/" n))) :behind)
    (:sync/edit row)))

(defn- check-floor! [db p high floor]
  ;; Only hydrate a small batch at once. A dropped lookup must not shift
  ;; the remaining evidence or turn a missing edit into a successful read.
  (doseq [ids (partition-all 16 floor)]
    (check (every? string? ids) :behind)
    (let [rows (db/entities db (mapv (fn [id] [:sync/id id]) ids))]
      (check (= (count rows) (count ids)) :behind)
      (doseq [[id row] (map vector ids rows)]
        (checked-edit row p high id)))))

(defn snapshot!
  "The floor is a collection of edit hashes. Pin the immutable result for a complete read."
  ([c p] (snapshot! c p []))
  ([c p floor]
   (check (and (store/durable? (:store c)) (vector? floor)) :invalid-snapshot)
   (conn/serialized! c
     (fn []
       (let [db (d/db c)]
         (check-floor! db p (:high (head db p)) floor)
         (store/sync! (:store c))
         db)))))

(defn check-cut!
  "Check that a local prefix includes the caller's edit IDs. A high
   water from another replica cannot stand in for this test. The caller
   owns the immutable, synced source snapshot."
  [db p through floor]
  (let [high (:high through) top (:high (head db p))]
    (check (and (map? through) (int? high) (<= 0 high) (string? (:prefix through))
                (vector? floor) (every? string? floor)) :bad-floor)
    (check (<= high top) :behind)
    (check (= (:prefix through)
              (prefix-at db p high)) :diverged)
    (check-floor! db p high floor)
    true))

(defn inspect [db p subject attr]
  (head db p)
  (let [r (row db p subject attr) st (:sync/state r) kind (get (:policies p) attr)]
    (check kind :unknown-attribute)
    (cond
      (nil? r) {:status :absent}
      (and (= :register kind) (> (count st) 1))
      {:status :conflict :versions (mapv (fn [id] [id (get st id)]) (sort (keys st)))}
      (nil? (:sync/value r)) {:status :deleted}
      :else {:status :present :value (:sync/value r)})))

(def ^:private insert-parent-limit 16)

(defn- validate-op [p op]
  (let [[s a verb x seen] op]
    (check (and (vector? op) (= 5 (count op)) (label? s) (vector? seen)
                (every? string? seen) (= seen (vec (sort (distinct seen))))
                (case (get (:policies p) a)
                  :register (and (= verb :put) (or (nil? x) (string? x)))
                  :counter (and (= verb :add) (int? x) (<= -1000000 x 1000000) (empty? seen))
                  :set (and (contains? #{:insert :remove} verb) (label? x)
                            (or (= :remove verb) (empty? seen)
                                (and (:causal p) (<= (count seen) insert-parent-limit))))
                  false)) :invalid-op)
    op))

(defn envelope
  "Canonical edit for already observed operations. Bind the optional
   predecessor into the digest and byte budget on causal histories."
  [p nonce ops after]
  (check (or (nil? after)
             (and (:causal p) (string? after) (re-matches #"[a-f0-9]{64}" after)))
         :invalid-predecessor)
  (check (and (label? nonce) (vector? ops) (<= 1 (count ops) 64)
              (= (count ops) (count (set (map #(take 2 %) ops))))) :invalid-batch)
  (doseq [op ops] (validate-op p op))
  (let [payload (cond-> [(:version p) nonce ops] after (conj after))]
    (check (<= (ec.data.bytes/size (ec.data.bytes/term-encode payload)) 131072) :oversize-edit)
    (cond-> {:id (digest payload) :version (:version p) :nonce nonce :ops ops}
      after (assoc :after after))))

(defn validate! [p e]
  (check (= e (envelope p (:nonce e) (:ops e) (:after e))) :invalid-envelope) e)

(defn prepare
  ([db p nonce edits] (prepare db p nonce edits nil))
  ([db p nonce edits after]
   (head db p)
   (check (vector? edits) :invalid-batch)
   (envelope p nonce
     (mapv (fn [requested]
             (let [[s a verb x] requested]
               (check (and (vector? requested) (= 4 (count requested))) :invalid-op)
               (let [st (:sync/state (row db p s a))
                     ;; A repeated add can retire observed tags for this
                     ;; member. Cap the extra context per insert so a large
                     ;; concurrent frontier can shrink without sending it all.
                     seen (case verb
                            :put (keys st)
                            :remove (get st x)
                            :insert (when (:causal p) (take insert-parent-limit (sort (get st x))))
                            [])]
                 [s a verb x (vec (sort seen))]))) edits) after)))

(defn- calculate [db p id [s a verb x seen]]
  (let [r (row db p s a) old (:sync/value r) st (:sync/state r)]
    (doseq [parent seen]
      (let [e (event db parent)]
        (check (and (= (:version p) (:version e))
                    (some (fn [[s0 a0 op v _]]
                            (and (= s s0) (= a a0)
                                 (if (= verb :put) (= op :put)
                                   (and (= op :insert) (= v x))))) (:ops e))) :missing-parent)))
    (let [new (case verb
                :put (assoc (reduce dissoc (or st {}) seen) id x)
                :add (+ (or st 0) x)
                :insert (assoc (or st {}) x (conj (reduce disj (get st x #{}) seen) id))
                :remove (let [remaining (reduce disj (get st x #{}) seen)]
                          (if (seq remaining) (assoc st x remaining) (dissoc (or st {}) x))))
          value (case verb
                  :put (when (= 1 (count new)) (first (vals new)))
                  :add new
                  (vec (sort (keys new))))
          cell (cond-> {:sync/cell (cell-id p s a) :sync/subject s :sync/attr a :sync/state new}
                 (some? value) (assoc :sync/value value))]
      {:cell cell :old old :value value :eid (:db/id r) :key [s a]})))

(defn- difference [cells]
  (vec (mapcat (fn [{:keys [key old value]}]
                 (when-not (= old value)
                   (cond-> []
                     (some? old) (conj [-1 key old])
                     (some? value) (conj [1 key value])))) cells)))

(defn oldest-cursor
  "Earliest change cursor still readable on an intact local snapshot.
   A lagging consumer needs its missing changes before it can move here.
   Never install this cursor without the matching materialized state."
  [db p]
  ;; A rebuild can replace a contiguous prefix of deltas with digests.
  ;; Subsequent local commits append full deltas only.
  (loop [lo 0 hi (inc (:high (head db p)))]
    (if (= (inc lo) hi)
      {:high lo :prefix (prefix-at db p lo)}
      (let [mid (quot (+ lo hi) 2)
            slot (str (:scope p) "/" mid)
            change (:sync/change (current/lookup-fields db [:sync/slot slot] [:sync/change]))]
        (cond
          (vector? change) (recur lo mid)
          (and (ec.core.types/binary? change) (= 32 (ec.data.bytes/size change))) (recur mid hi)
          :else (check false :resnapshot-required))))))

(defn changes!
  "Read the durable local change log on one synced basis. Pass nil at
   genesis or the head saved with a materialization. Save :through with
   the resulting view, never ahead of it. The byte limit covers batches.
   Requests before oldest-cursor fail with :resnapshot-required.
   Optional until pins :head to an inclusive local cut {high, prefix}.
   Validate it on every page, even when newer edits are available."
  ([c p after limit budget] (changes! c p after limit budget nil))
  ([c p after limit budget until]
   (let [db (snapshot! c p)
         top (if (nil? until) (head db p)
               (do (check-cut! db p until [])
                   (select-keys until [:high :prefix])))
         cursor (or after {:high 0 :prefix (:version p)})
         start (:high cursor)]
     (check (and (or (nil? after) (map? after)) (string? (:prefix cursor))
                 (int? limit) (<= 1 limit 64) (int? budget) (<= 1 budget 1048576)
                 (int? start) (<= 0 start)) :invalid-page)
     (check (<= start (:high top)) (if (nil? until) :invalid-page :past-cut))
     (check (= (:prefix cursor) (prefix-at db p start)) :diverged)
     (loop [through cursor batches [] bytes 0]
       (let [i (inc (:high through))
             done {:after cursor :through through :head top :batches batches :bytes bytes}]
         (if (or (> i (:high top)) (= limit (count batches))) done
           (let [row (entry db p i)
                 delta (:sync/change row)
                 prefix (digest [(:prefix through) (:sync/id row)])]
             (check (and (vector? delta) (= prefix (:sync/prefix row))) :resnapshot-required)
             (let [batch {:position i :id (:sync/id row) :delta delta}
                   size (+ bytes (ec.data.bytes/size (ec.data.bytes/term-encode batch)))]
               (if (> size budget)
                 (do (check (seq batches) :budget-too-small) done)
                 (recur {:high i :prefix prefix} (conj batches batch) size))))))))))

(defn acceptance
  "Plan one edit on the current writer basis. The caller must commit :tx
   in that same turn. Tempid -3 is reserved for the repair cursor."
  [db p {:keys [id ops] :as e}]
  (validate! p e)
  (let [{:keys [high prefix layout]} (tip db p) prior (event db id)]
    (if prior
      (do (check (= prior e) :id-conflict)
          {:tx [] :result {:id id :duplicate true :delta []}})
      (let [_ (when-let [parent (:after e)]
                ;; The predecessor has to be earlier in this local history.
                ;; A concurrent delivery missing the edge must retry.
                (let [prior (event db parent)]
                  (check (and (= parent (:id prior)) (= (:version p) (:version prior)))
                         :missing-parent)))
            _ (check (< high 100000000) :history-limit)
            i (inc high) h (digest [prefix id])
            cells (mapv #(calculate db p id %) ops)
            delta (difference cells)
            rows (mapv (fn [j] (assoc (:cell (nth cells j)) :db/id (- -10 j))) (range (count cells)))
            drops (for [{:keys [old value eid]} cells :when (and (some? old) (nil? value))]
                    [:db/retract eid :sync/value old])
            tx (into (conj rows
                           {:db/id -1 :sync/scope (:scope p) :sync/version (storage-version p layout)
                            :sync/high i :sync/prefix h}
                           {:db/id -2 :sync/id id :sync/edit (stored-edit layout e) :sync/change delta
                            :sync/slot (str (:scope p) "/" i) :sync/prefix h}) drops)]
        {:tx tx :result {:id id :position i :delta delta}}))))

(defn- commit-edit! [c tx group]
  (if-not group
    (d/transact! c tx)
    (let [old (ec.system.process/pdict-put :datom.replica/reserving (:count group))]
      (try (d/transact! c tx)
        (finally
          (if (= old :undefined)
            (ec.system.process/clear-local :datom.replica/reserving)
            (ec.system.process/pdict-put :datom.replica/reserving old)))))))

(defn- flush! [s group]
  (store/sync! s)
  (when group (reset! (:count group) 0))
  :ok)

(defn accept!
  "One private transaction per envelope. Exact retries return an empty delta.
   An opted-in replica can share a durability barrier with other writer turns.
   Never return any receipt before a successful sync covering its own turn."
  [c p e]
  (let [s (:store c) group (:replica-group s)]
    (check (store/durable? s) :invalid-envelope)
    (let [[reply deferred?]
          (conn/serialized! c
            (fn []
              (let [{:keys [tx result]} (acceptance (d/db c) p e)
                    reply (if (seq tx) (assoc result :report (commit-edit! c tx group)) result)
                    defer? (and group (seq tx) (< (swap! (:count group) inc) (:limit group)))]
                (when-not defer? (flush! s group))
                [reply defer?])))]
      ;; Other queued writers can now append. No timer, detached worker,
      ;; or dependence on a subsequent arrival. A nested writer re-enters
      ;; immediately. Every caller keeps its own admission and report.
      (when deferred? (conn/serialized! c #(flush! s group)))
      reply)))

(defn confirmed-retry
  "Return a duplicate receipt only for the complete validated edit on
   an already durable view. Nil means no proof, including after reopen."
  [c p e]
  (when-let [db (conn/confirmed-view c)]
    (validate! p e)
    (let [high (:high (head db p)) id (:id e)]
      (when-let [row (d/entity db [:sync/id id])]
        (check (= e (checked-edit row p high id)) :id-conflict)
        {:id id :duplicate true :delta []}))))

(defn retry!
  "Resubmit the original envelope after an uncertain response. If no
   durable receipt is available, use normal serialized admission."
  [c p e]
  (or (confirmed-retry c p e) (accept! c p e)))
