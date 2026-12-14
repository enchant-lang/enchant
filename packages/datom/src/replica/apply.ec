;; Apply entries that a replica has read from its authoritative committed log.
;; A local fence serializes publishers at one durable writer. Quorum and
;; authenticating the caller remain the host's responsibility.
(ns datom.replica.apply
 (:require [datom :as d] [datom.change.current :as current] [datom.conn :as conn] [datom.store :as store]))

(def schema
 [{:db/ident :replica/stream :db/valueType :db.type/string :db/unique :db.unique/identity}
  {:db/ident :replica/fence :db/valueType :db.type/term}
  {:db/ident :replica/position :db/valueType :db.type/long}
  {:db/ident :replica/operation :db/valueType :db.type/string :db/unique :db.unique/identity}
  {:db/ident :replica/entry :db/valueType :db.type/term}
  {:db/ident :replica/result :db/valueType :db.type/term}])

(defn install! [connection]
 (let [installed (d/schema connection)
       missing (filterv #(nil? (get installed (:db/ident %))) schema)]
  (when (seq missing) (d/install-schema! connection missing))))

(defn- refuse [kind] (throw (ex-info "Replica command refused" {:kind kind})))

(defn- identifier? [s]
 (and (string? s) (Regex/match? #"^[A-Za-z0-9_.-]{1,128}$" s)))

(defn- validate! [{:keys [stream position id command input] :as entry}]
 (when-not (and (map? entry) (= #{:stream :position :id :command :input} (set (keys entry)))
                (identifier? stream) (identifier? id) (identifier? command)
                (ec.core.types/integer? position) (<= 1 position 9223372036854775807) (map? input))
  (refuse :invalid-entry)))

(defn- lookup [db attribute value]
 (if (= attribute :replica/stream)
   (current/lookup-fields db [attribute value] [:replica/position :replica/fence])
   (d/entity db [attribute value])))

(defn position
 "Applied logical position for this stream on this exact immutable database
  value. Use the same value for data queries that require this position."
 [db stream]
 (get (lookup db :replica/stream stream) :replica/position 0))

(defn db-at-least
 "Return one immutable snapshot at or beyond the required committed position.
  The caller obtains that floor from the authoritative log. Poll catch-up
  outside the Datom writer turn."
 [connection stream required]
 (when-not (and (identifier? stream) (ec.core.types/integer? required) (<= 0 required 9223372036854775807))
  (refuse :invalid-position))
 (let [db (d/db connection)]
  (when (< (position db stream) required) (refuse :replica-behind))
  db))

(defn- durable-store [connection]
 (let [substrate (:store connection)]
  (when-not (store/durable? substrate) (refuse :durability-unavailable))
  substrate))

(defn- valid-fence? [stream token]
 (and (map? token) (= #{:stream :epoch :owner :start} (set (keys token)))
      (= stream (:stream token)) (identifier? (:owner token))
      (ec.core.types/integer? (:epoch token)) (<= 1 (:epoch token) 9223372036854775807)
      (ec.core.types/integer? (:start token)) (<= 0 (:start token) 9223372036854775807)))

(defn handoff!
 "Trusted host only. Compare the previous fence (nil at enrollment) and
  applied position in one writer turn. Sync before returning the new fence.
  An identical retry after a lost reply returns the same epoch. Owners are
  authenticated by the host. The token is a precondition, never a secret."
 [connection stream expected previous owner]
 (when-not (and (identifier? stream) (identifier? owner)
                (ec.core.types/integer? expected) (<= 0 expected 9223372036854775807)
                (or (nil? previous) (valid-fence? stream previous)))
  (refuse :invalid-handoff))
 (let [substrate (durable-store connection)
       epoch (get previous :epoch 0)]
  (when (= epoch 9223372036854775807) (refuse :epoch-exhausted))
  (conn/serialized! connection
   (fn []
    (let [db (d/db connection)
          current (:replica/fence (lookup db :replica/stream stream))
          token {:stream stream :epoch (inc epoch) :owner owner :start expected}]
     (when-not (= current token)
      (when-not (= current previous) (refuse :writer-fenced))
      (when-not (= expected (position db stream)) (refuse :position-changed))
      (d/transact! connection [{:db/id -900000001 :replica/stream stream
                                :replica/position expected :replica/fence token}]))
     (store/sync! substrate)
     token)))))

(defn committed-db!
 "Return a synced immutable basis for transport. Do all delivery outside
  the writer turn. A failed prior sync must be retried before publication."
 [connection stream floor]
 (let [substrate (durable-store connection)]
  (conn/serialized! connection
   (fn []
    (let [db (db-at-least connection stream floor)]
     (store/sync! substrate)
     db)))))

(defn- receipt-row [tempid entry result]
 {:db/id tempid :replica/operation (str (:stream entry) "/" (:id entry))
  :replica/entry entry :replica/result {:position (:position entry) :result result}})

(defn append-results!
 "Install up to eight precomputed log results in one durable transaction.
  Only for receipt-only streams with numeric IDs equal to position.
  Call build on the fenced basis to obtain consecutive [entry result]
  pairs. On an uncertain reply resample committed-db! before retrying."
 [connection stream token after build]
 (when-not (valid-fence? stream token) (refuse :writer-fenced))
 (let [substrate (durable-store connection)]
  (conn/serialized! connection
   (fn []
    (let [db (d/db connection)
          pin (lookup db :replica/stream stream)]
     (when-not (= token (:replica/fence pin)) (refuse :writer-fenced))
     (when-not (= after (:replica/position pin)) (refuse :position-changed))
     (let [pairs (conn/observing #(build db))]
      (when-not (and (vector? pairs) (<= 1 (count pairs) 8)) (refuse :invalid-plan))
      (let [rows (mapv (fn [j]
                         (let [[entry result] (nth pairs j)
                               i (+ after 1 j)]
                          (validate! entry)
                          (when-not (and (= stream (:stream entry)) (= i (:position entry))
                                         (= (str i) (:id entry)) (map? result))
                           (refuse :invalid-entry))
                          (let [row (receipt-row (- -900000002 j) entry result)]
                           (when (lookup db :replica/operation (:replica/operation row))
                            (refuse :operation-conflict))
                           row))) (range (count pairs)))
            cursor {:db/id -900000001 :replica/stream stream :replica/position (+ after (count rows))}]
       (d/transact! connection (conj rows cursor))
       (store/sync! substrate)
       (:replica/entry (peek rows)))))))))

(defn apply!
 "Commit a host-approved entry in position order. plan is trusted application
  code that receives the prior DB, command name and data and returns a map with
  :tx and :result. It must be deterministic, use stable business identities,
  avoid system time and provider calls, and reserve the :replica namespace
  and tempids -900000001 and -900000002.
  Pass the current handoff token on enrolled streams, including retries.
  No network wait belongs in a writer turn. Writes, applied position and command
  receipt share one transaction. Stable-storage sync precedes every returned
  receipt, including an exact replay whose earlier sync outcome was unknown."
 ([connection entry plan] (apply! connection entry plan nil))
 ([connection {:keys [stream id command input] logical-position :position :as entry} plan token]
  (validate! entry)
  (let [substrate (durable-store connection)]
   (conn/serialized! connection
    (fn []
     (let [db (d/db connection) operation (str stream "/" id)
           current (:replica/fence (lookup db :replica/stream stream))
           _ (when-not (and (= current token)
                            (or (nil? token) (valid-fence? stream token)))
               (refuse :writer-fenced))
           receipt
           (if-let [previous (lookup db :replica/operation operation)]
            (do
             (when-not (= entry (:replica/entry previous)) (refuse :operation-conflict))
             (:replica/result previous))
            (do
             (when-not (= logical-position (inc (position db stream))) (refuse :out-of-order))
             (let [{:keys [tx result]} (conn/observing #(plan db command input))]
              (when-not (and (vector? tx) (map? result)) (refuse :invalid-plan))
              (let [row (receipt-row -900000002 entry result)]
               (d/transact! connection
                (conj tx {:db/id -900000001 :replica/stream stream :replica/position logical-position} row))
               (:replica/result row)))))]
      (store/sync! substrate)
      receipt))))))
