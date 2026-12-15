(ns datom.replica.concurrent
  "Multi-writer registers for private, mergeable string facts. Each peer owns
   its own durable store. The host authenticates peers and authorizes every
   read and edit. Use one qualified key per authorization lifetime."
  (:require [datom :as d] [datom.conn :as conn]
            [datom.change.current :as current] [datom.store :as store]))

(def schema
  [{:db/ident :concurrent/key :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :concurrent/heads :db/valueType :db.type/term}
   {:db/ident :concurrent/value :db/valueType :db.type/string}
   {:db/ident :concurrent/hash :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :concurrent/edit :db/valueType :db.type/term}])

(defn- check [ok kind]
  (when-not ok (throw (ex-info "Concurrent fact refused" {:kind kind}))))

(defn- name? [x] (and (string? x) (re-matches #"[a-zA-Z0-9_.-]{1,128}" x)))
(defn- hash? [x] (and (string? x) (re-matches #"[a-f0-9]{64}" x)))
(defn- heads? [xs]
  (and (vector? xs) (every? hash? xs) (= xs (vec (sort (distinct xs))))))

(defn edit
  "Prepare once and keep the returned envelope across retries. Use nil to
   delete. Parents must be the heads actually observed by this editor."
  [{:keys [key heads]} nonce value]
  (check (and (name? key) (name? nonce) (heads? heads)
              (or (nil? value) (and (string? value) (<= (ec.data.bytes/size value) 65536))))
         :invalid-edit)
  (let [payload ["datom.concurrent.v1" key heads nonce value]
        id (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (ec.data.bytes/term-encode payload)) :lower)]
    {:id id :key key :parents heads :nonce nonce :value value}))

(defn- validate [key id e]
  (check (and (name? key) (hash? id) (= id (:id e)) (= key (:key e))
              (= e (edit {:key key :heads (:parents e)} (:nonce e) (:value e)))) :invalid-envelope)
  e)

(defn- lookup [db id] (:concurrent/edit (d/entity db [:concurrent/hash id])))
;; The key entity changes with every edit. Read just the projected fields
;; at this basis, falling back to history if another commit overtook us.
(defn- heads-at [db key]
  (get (current/lookup-fields db [:concurrent/key key] [:concurrent/heads])
       :concurrent/heads []))
(defn- committed! [c f]
  (check (store/durable? (:store c)) :durability-unavailable)
  (conn/serialized! c
    (fn []
      (let [result (f (d/db c))]
        (store/sync! (:store c))
        result))))

(defn- versions [db key ids]
  (mapv (fn [id]
          (let [e (lookup db id)]
            (check e :behind)
            (validate key id e))) ids))

(defn snapshot!
  "Read at least the supplied frontier on one synced basis. Concurrent
   values, including deletions, require explicit reconciliation."
  ([c key] (snapshot! c key []))
  ([c key floor]
   (check (and (name? key) (heads? floor)) :invalid-frontier)
   (let [db (committed! c identity)
         _ (versions db key floor)
         heads (heads-at db key)
         values (mapv :value (versions db key heads))]
     {:key key :heads heads :values values
      :status (cond (empty? heads) :absent (> (count heads) 1) :conflict
                    (nil? (first values)) :deleted :else :present)})))

(defn accept!
  "Persist the edit, new frontier and queryable value atomically. Replays
   sync again even if the first reply was lost. Reject missing parents."
  [c key {:keys [id parents value] :as e}]
  (validate key id e)
  (committed! c
    (fn [db]
      (if-let [old (lookup db id)]
        (check (= e old) :history-conflict)
        (let [_ (versions db key parents)
              r (current/lookup-fields db [:concurrent/key key]
                                       [:concurrent/heads :concurrent/value])
              heads (vec (sort (conj (reduce disj (set (:concurrent/heads r)) parents) id)))
              visible (and (= 1 (count heads)) (some? value))
              current (cond-> {:db/id -1 :concurrent/key key :concurrent/heads heads}
                        visible (assoc :concurrent/value value))]
          (d/transact! c
            (cond-> [current {:db/id -2 :concurrent/hash id :concurrent/edit e}]
              (and (not visible) (some? (:concurrent/value r)))
              (conj [:db/retract (:db/id r) :concurrent/value (:concurrent/value r)])))))
      id)))

(defn fetcher!
  "Capture a private immutable source. Pass only its heads and serve
   authenticated requests for this key. A later round picks up new edits."
  [c key]
  (check (name? key) :invalid-key)
  (let [db (committed! c identity)]
    {:heads (heads-at db key)
     :fetch (fn [id]
              (check (hash? id) :invalid-id)
              (first (versions db key [id])))}))

(defn pull!
  "Fetch missing ancestors outside writer turns. Parents commit first.
   Restart from the same heads after interruption. Run in both directions."
  [c key {:keys [heads fetch]}]
  (check (and (name? key) (heads? heads)) :invalid-frontier)
  (loop [pending (mapv (fn [id] [id nil]) heads)]
    (if (empty? pending) (snapshot! c key heads)
      (let [[id e] (peek pending) more (pop pending)]
        (cond
          (lookup (d/db c) id) (recur more)
          e (do (accept! c key e) (recur more))
          :else (let [event (validate key id (fetch id))]
                  (recur (into (conj more [id event])
                               (mapv (fn [p] [p nil]) (:parents event))))))))))
