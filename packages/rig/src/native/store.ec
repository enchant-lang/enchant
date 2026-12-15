;; rig.native.store — The world lives in a Datom database.
;;
;; One entity per component key. `:want/*` is what people asked for; `:is/*`
;; is what the reconciler last recorded. Nothing else holds system state:
;; the reconciler reads a world out of the database before every step and
;; writes back what changed.

(ns ^:native rig.native.store
  "Datom-backed world: guarded commits of desired state, recorded observed state, queries."
  (:require [datom]
            [datom.store.durable :as durable]
            [rig.native.core :as c]))

(def schema
  [{:db/ident :c/id        :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :c/key       :db/valueType :db.type/term}
   {:db/ident :want/hash   :db/valueType :db.type/string}
   {:db/ident :want/spec   :db/valueType :db.type/term}
   {:db/ident :want/memory :db/valueType :db.type/long}
   {:db/ident :want/needs  :db/valueType :db.type/ref  :db/cardinality :db.cardinality/many}
   {:db/ident :want/port   :db/valueType :db.type/long :db/cardinality :db.cardinality/many}
   {:db/ident :is/status   :db/valueType :db.type/keyword :db/index true}
   {:db/ident :is/gen      :db/valueType :db.type/long}
   {:db/ident :is/state    :db/valueType :db.type/term}])

(def rules
  "(needs ?a ?b): component ?a stands, directly or not, on component ?b."
  '[[(needs ?a ?b) [?a :want/needs ?b]]
    [(needs ?a ?b) [?a :want/needs ?x] (needs ?x ?b)]])

(defn- cid [k] (str "k" (pr-str k)))

(defn open
  "Open the system database: in memory, or durable under `dir`."
  ([] (datom/connect schema))
  ([dir] (datom/connect-with (durable/open dir) schema)))

(defn- entity-of [db k] (datom/entity db [:c/id (cid k)]))

(defn world
  "Read {:want {k spec} :is {k state}} out of a database value."
  [db]
  (let [eids (map first (datom/q '[:find ?e :where [?e :c/id _]] db))]
    (reduce (fn [w e]
              (let [ent (datom/pull db '[*] e)
                    k (:c/key ent)]
                (cond-> w
                  (:want/hash ent) (assoc-in [:want k] (:want/spec ent))
                  (:is/state ent) (assoc-in [:is k] (:is/state ent)))))
            {:want {} :is {}}
            eids)))

(defn- want-tx
  "Transaction data that makes the database want exactly `want`."
  [db want]
  (let [ks (vec (sort-by pr-str (keys want)))
        tid (reduce (fn [m i] (assoc m (nth ks i) (- (inc i)))) {} (range (count ks)))
        old (world db)
        upserts (mapv (fn [k]
                        (let [spec (get want k)]
                          (cond-> {:db/id (get tid k)
                                   :c/id (cid k)
                                   :c/key k
                                   :want/hash (:hash spec)
                                   :want/spec spec
                                   :want/memory (or (:memory spec) 0)}
                            (seq (:needs spec)) (assoc :want/needs (mapv (fn [n] (get tid n)) (:needs spec)))
                            (seq (:ports spec)) (assoc :want/port (vec (:ports spec))))))
                      ks)
        ;; cardinality-many values only grow on assert: retract what is gone
        shrink (mapcat
                (fn [k]
                  (when-let [ent (entity-of db k)]
                    (let [e (:db/id ent)
                          was (get-in old [:want k])
                          now (get want k)
                          gone-needs (remove (set (:needs now)) (:needs was))
                          gone-ports (remove (set (:ports now)) (:ports was))]
                      (concat
                       (map (fn [n] [:db/retract e :want/needs (:db/id (entity-of db n))]) gone-needs)
                       (map (fn [p] [:db/retract e :want/port p]) gone-ports)
                       (when-not now
                         [[:db/retract e :want/hash (:hash was)]
                          [:db/retract e :want/spec was]])))))
                (keys (:want old)))]
    (vec (concat shrink upserts))))

(defn db-problems
  "Reasons a database value must not become the desired state, asked of the
   database itself: a cycle is a component that needs itself; a clash is one
   port wanted twice; the budget is a sum."
  [db limits]
  (let [cycle (datom/q '[:find ?k :in $ % :where (needs ?e ?e) [?e :c/key ?k]] db rules)
        clash (datom/q '[:find ?p ?ka ?kb
                         :where [?a :want/port ?p] [?b :want/port ?p]
                                [?a :c/key ?ka] [?b :c/key ?kb] [(< ?a ?b)]]
                       db)
        total (or (ffirst (datom/q '[:find (sum ?m) :where [?e :want/hash _] [?e :want/memory ?m]] db)) 0)]
    (vec (concat
          (when (seq cycle) [{:problem :cycle :keys (vec (sort-by pr-str (map first cycle)))}])
          (map (fn [row] {:problem :port-clash :port (nth row 0) :keys [(nth row 1) (nth row 2)]})
               (sort-by pr-str clash))
          (when (and (:memory limits) (> total (:memory limits)))
            [{:problem :memory-over :wanted total :limit (:memory limits)}])))))

(defn preview
  "Speculate: the database value that would result from wanting `want`, and
   the problems with it. Nothing is committed."
  [conn want limits]
  (let [dangling (filterv (fn [p] (= :missing-need (:problem p))) (c/problems want))]
    (if (seq dangling)
      {:problems dangling}
      (let [report (datom/with conn (want-tx (datom/db conn) want))]
        {:db (:db-after report) :problems (db-problems (:db-after report) limits)}))))

(defn commit-want!
  "Make `want` the desired state, or refuse with the problems. Returns the transaction id."
  [conn want limits]
  (let [p (preview conn want limits)]
    (when (seq (:problems p))
      (throw (ex-info "blueprint refused" {:problems (:problems p)})))
    (:tx (datom/transact! conn (want-tx (datom/db conn) want)))))

(defn record!
  "Write the difference between two :is maps as observed facts."
  [conn before after]
  (let [db (datom/db conn)
        changed (filterv (fn [k] (not= (get before k) (get after k))) (keys after))
        gone (filterv (fn [k] (not (contains? after k))) (keys before))
        tx (vec (concat
                 (map-indexed (fn [i k]
                                (let [is (get after k)]
                                  {:db/id (- (inc i)) :c/id (cid k) :c/key k
                                   :is/status (:status is) :is/gen (or (:gen is) 0) :is/state is}))
                              changed)
                 (keep (fn [k] (when-let [ent (entity-of db k)] [:db/retractEntity (:db/id ent)])) gone)))]
    (when (seq tx) (datom/transact! conn tx))))

(defn downstream
  "Every component that stands, directly or not, on `k`."
  [db k]
  (set (map first (datom/q '[:find ?d :in $ % ?id :where [?r :c/id ?id] (needs ?e ?r) [?e :c/key ?d]]
                           db rules (cid k)))))

(defn timeline
  "Every status `k` has had, oldest first, as [{:t tx :status s}]."
  [db k]
  (when-let [ent (entity-of db k)]
    (mapv (fn [ch] {:t (:t ch) :status (:value ch)})
          (filter :added (datom/changes db (:db/id ent) :is/status)))))
