;; Apply entries that a replica has read from its authoritative committed log.
;; The log's quorum/writer fence is the transport's responsibility.
(ns datom.replica.apply
 (:require [datom :as d] [datom.conn :as conn] [datom.store :as store]))

(def schema
 [{:db/ident :replica/stream :db/valueType :db.type/string :db/unique :db.unique/identity}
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
 (d/entity db [attribute value]))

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

(defn apply!
 "Commit a quorum-approved entry in position order. plan is trusted application
  code that receives the prior DB, command name and data and returns a map with
  :tx and :result. It must be deterministic, use stable business identities,
  avoid system time and provider calls, and reserve the :replica namespace
  and tempids -900000001 and -900000002.
  No network wait belongs in a writer turn. Writes, applied position and command
  receipt share one transaction. Stable-storage sync precedes every returned
  receipt, including an exact replay whose earlier sync outcome was unknown."
 [connection {:keys [stream id command input] logical-position :position :as entry} plan]
 (validate! entry)
 (let [substrate (:store connection)]
  (when-not (store/durable? substrate) (refuse :durability-unavailable))
  (conn/serialized! connection
   (fn []
    (let [db (d/db connection) operation (str stream "/" id)
          receipt
          (if-let [previous (lookup db :replica/operation operation)]
           (do
            (when-not (= entry (:replica/entry previous)) (refuse :operation-conflict))
            (:replica/result previous))
           (do
            (when-not (= logical-position (inc (position db stream))) (refuse :out-of-order))
            (let [{:keys [tx result]} (conn/observing #(plan db command input))]
             (when-not (and (vector? tx) (map? result)) (refuse :invalid-plan))
             (let [receipt {:position logical-position :result result}]
              (d/transact! connection
               (conj tx {:db/id -900000001 :replica/stream stream :replica/position logical-position}
                        {:db/id -900000002 :replica/operation operation :replica/entry entry :replica/result receipt}))
              receipt))))]
     (store/sync! substrate)
     receipt)))))
