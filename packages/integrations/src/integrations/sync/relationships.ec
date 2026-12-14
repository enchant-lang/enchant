(ns integrations.sync.relationships
  "Resolve a HighLevel-style opportunity → contact using immutable
   connector observations. The computed relation never performs network I/O."
  (:require [integrations.sync.connected :as connected] [datom :as d] [compiler.datalog.relation :as rel]))

(def open connected/session)

(defn- endpoint [kind id]
  (when-not (and (contains? #{:opportunity :contact} kind)
                 (string? id) (re-matches #"[A-Za-z0-9_-]+" id))
    (throw (ex-info "Invalid resource identity" {})))
  (str (if (= kind :contact) "/contacts/" "/opportunities/") id))

(defn invalidate!
  "After an authenticated change, record loss of freshness. Historical
   bases still see their original facts."
  [c kind id]
  (ec.system.process/with-lock (:lock c)
    (fn []
      (let [ctx (connected/context! c (endpoint kind id))]
        (connected/persist! c ctx [kind id] (connected/now) false {:invalidated true})))))

(defn resolve-at
  "Pure join at an explicit database basis and time. Missing, partial,
   expired or future observations cannot establish an edge."
  [db ctx id at]
  (when-let [o (connected/usable db ctx [:opportunity id] at)]
    (let [contact (:value (:observation/payload o))]
      (when-let [person (connected/usable db ctx [:contact contact] at)]
        {:opportunity id :contact contact :name (:value (:observation/payload person))
         :dependencies [(:db/id o) (:db/id person)]}))))

(rel/defrelation :~connector/opportunity-contact
  {:arity 2 :modes #{:ff} :provenance true
   :reads #{:observation/query-key :observation/at :observation/expires-at
            :observation/complete? :observation/payload}
   :provider (fn [db _ _ args]
               (let [[ctx id at] args]
                 (if-let [r (resolve-at db ctx id at)]
                   [[id (:contact r)]] [])))})

(defn- read! [c kind id ctx]
  (let [path (endpoint kind id)
        [payload hit] (connected/fetch! c ctx [kind id] path {:method :get}
                        (fn [body]
                          (let [row (get body (name kind))
                                value (get row (if (= kind :contact) "name" "contactId"))]
                            (when-not (and (= id (get row "id"))
                                           (= (:location c) (get row "locationId")) (string? value))
                              (throw (ex-info "Invalid relationship response" {})))
                            (when (= kind :opportunity) (endpoint :contact value))
                            {:value value})))]
    [(:value payload) hit]))

(defn opportunity-contact!
  "One coordinator per connection. Serialize invalidation with fetch and
   recheck broker authorization on hits. Persist just the two projected fields."
  [c id]
  (ec.system.process/with-lock (:lock c)
    (fn []
      (let [ctx (connected/context! c (endpoint :opportunity id))
            [contact oh] (read! c :opportunity id ctx)
            [_ ch] (read! c :contact contact ctx)
            at (connected/now) edge (resolve-at (d/db (:conn c)) ctx id at)]
        (when-not edge (throw (ex-info "Relationship expired during resolution" {})))
        (assoc edge :hits [oh ch] :context ctx :at at)))))
