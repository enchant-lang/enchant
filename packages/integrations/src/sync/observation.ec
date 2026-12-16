; Immutable, scoped observations. Freshness is a query with explicit time,
; never a periodically mutated "fresh" flag. Partial pulls remain partial.
(ns integrations.sync.observation (:require [datom :as d] [datom.conn :as conn] [compiler.datalog.relation :as rel]))
(def schema
  [{:db/ident :observation/head :db/valueType :db.type/term :db/unique :db.unique/identity}
   {:db/ident :observation/latest :db/valueType :db.type/ref}
   {:db/ident :observation/key :db/valueType :db.type/term :db/unique :db.unique/identity}
   {:db/ident :observation/query-key :db/valueType :db.type/term}
   {:db/ident :observation/at :db/valueType :db.type/long}
   {:db/ident :observation/expires-at :db/valueType :db.type/long}
   {:db/ident :observation/complete? :db/valueType :db.type/boolean}
   {:db/ident :observation/coverage :db/valueType :db.type/term}
   {:db/ident :observation/payload :db/valueType :db.type/term}])
(defn key [context query]
  (when-not (and (:connection context) (:scope context) (ec.core.types/integer? (:grant-generation context)))
    (throw (ex-info "Observation context needs connection, scope and grant generation" {:code :scope})))
  [(:connection context) (:scope context) (:grant-generation context) query])
(defn- historical [db qk]
  (let [rows (d/q '[:find ?e :in $ ?q :where [?e :observation/query-key ?q]] db qk)]
    (reduce (fn [best [e]]
              (let [row (d/entity db e)]
                (if (or (nil? best) (> (:observation/at row) (:observation/at best))
                        (and (= (:observation/at row) (:observation/at best))
                             (> e (:db/id best)))) row best)))
            nil rows)))

(defn- newest [db qk]
  (let [head (when (contains? (:schema db) :observation/head)
               (d/lookup-ref db [:observation/head qk]))
        e (when head (:observation/latest (d/entity db head)))
        row (when e (d/entity db e))]
    (if (= qk (:observation/query-key row)) row (historical db qk))))

(defn put! [conn context query observation]
  (when-not (and (int? (:at observation)) (int? (:expires-at observation))
                 (>= (:expires-at observation) (:at observation)) (boolean? (:complete? observation)))
    (throw (ex-info "Observation needs bounded freshness and explicit completeness" {:code :observation})))
  (let [qk (key context query)
        at (:at observation)
        id [qk at (crypto/hash :sha256 (ec.data.bytes/term-encode observation))]]
    (conn/serialized! conn
      (fn []
        (d/install-schema! conn schema)
        (let [db (d/db conn)
              prior (newest db qk)
              old-id (when (= at (:observation/at prior)) (d/lookup-ref db [:observation/key id]))
              wins (or (nil? prior) (> at (:observation/at prior))
                       (and (= at (:observation/at prior))
                            (or (nil? old-id) (> old-id (:db/id prior)))))]
          (d/transact! conn
            (cond-> [{:db/id -1 :observation/key id :observation/query-key qk
                      :observation/at at :observation/expires-at (:expires-at observation)
                      :observation/complete? (:complete? observation) :observation/coverage (:coverage observation {})
                      :observation/payload (:payload observation)}]
              wins (conj {:db/id -2 :observation/head qk :observation/latest -1}))))))
    id))

(defn latest [database context query now]
  (when-let [row (newest database (key context query))]
    (assoc row :observation/fresh? (and (<= (:observation/at row) now)
                                       (< now (:observation/expires-at row))))))
(rel/defrelation :~connector/observation
  {:arity 2 :modes #{:ff} :provenance true
   :provider (fn [database _ _ args]
               (let [[context query now] args row (latest database context query now)]
                 (if row [[(:db/id row) row]] [])))})
