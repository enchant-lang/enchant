;; This module keeps the standalone WAL format and legacy value tags.
;; Never point it at a database created by datom/connect or a Fjall directory.
(ns datom.wal)

(defn- pad-tx [t]
  (format "%016d" t))

(defn open
  "Open a durable bitemporal Enchant Datom database backed by `ec.data.store` WAL."
  [dir]
  (let [sh (ec.data.store/open dir)
        meta-raw (ec.data.store/get sh "meta/last-t" nil)
        last-t (if meta-raw (first (ec.str/parse-int meta-raw)) 0)]
    {:__type :ec.datom/conn
     :dir dir
     :store sh
     :tx-atom (atom last-t)}))

(defn close [conn]
  (ec.data.store/close (:store conn)))

(defn checkpoint! [conn]
  (ec.data.store/checkpoint! (:store conn)))

(defn- commit-at!
  "Atomically commit assertions/retractions to durable WAL with bitemporal stamps.
   `tx-data` is a vector of `[:db/add e a v]` / `[:db/retract e a v]` or `{:db/id e ...}` maps.
   Optional `opts`: `{:valid-from ms :valid-to ms}`."
  [conn tx-data opts prior t]
  (let [tx-inst (ec.core.time/instant)
         vf (:valid-from opts)
         vt (:valid-to opts)
         ;; Expand map syntax {:db/id e :k v} and tuple syntax [:db/add e a v]
         raw-facts (reduce
                     (fn [acc item]
                       (cond
                         (vector? item)
                         (let [[op e a v] item]
                           (conj acc {:e e :a a :v v :t t :tx-inst tx-inst
                                      :added (not= op :db/retract)
                                      :valid-from vf :valid-to vt}))
                         (map? item)
                         (let [eid (or (:db/id item) (ec.sys/unique-id))]
                           (reduce (fn [a2 [k val]]
                                     (if (= k :db/id)
                                       a2
                                       (conj a2 {:e eid :a k :v val :t t :tx-inst tx-inst
                                                 :added true :valid-from vf :valid-to vt})))
                                   acc item))
                         :else acc))
                     []
                     tx-data)
         ops (loop [fs raw-facts idx 0 acc [[:put "meta/last-t" (str t)]]]
               (if (empty? fs)
                 acc
                 (let [f (first fs)
                       k (str "datom/" (pad-tx t) "/" (format "%06d" idx))
                       v (pr-str f)]
                   (recur (rest fs) (inc idx) (conj acc [:put k v])))))]
    (when (ec.data.store/commit! (:store conn) ops true ["meta/last-t" prior])
      (swap! (:tx-atom conn) max t)
      {:t t :tx-inst tx-inst :datoms raw-facts})))

(defn transact!
  ([conn tx-data] (transact! conn tx-data {}))
  ([conn tx-data opts]
   (ec.core.time/span (:valid-from opts) (:valid-to opts))
   (loop []
     (let [prior (ec.data.store/get (:store conn) "meta/last-t" nil)
           t (inc (if prior (first (ec.str/parse-int prior)) 0))
           result (commit-at! conn tx-data opts prior t)]
       (if result result (recur))))))

(defn db
  "Return an O(1) bitemporal database value over `conn`."
  [conn]
  (merge (ec.core.time/view) {:__type :ec.datom/db :store (:store conn) :basis-t (first (ec.str/parse-int (ec.data.store/get (:store conn) "meta/last-t" "0")))}))

(defn as-of [d t] (ec.core.time/as-of d t))
(defn since [d t] (ec.core.time/since d t))
(defn valid-at [d vt] (ec.core.time/valid-at d vt))
(defn valid-between [d from to] (ec.core.time/valid-between d from to))
(defn history [d] (ec.core.time/history d))

(defn datoms
  "Read all facts matching the bitemporal view `d`."
  [d]
  (let [rows (ec.data.store/prefix (:store d) "datom/")
        parsed (mapv (fn [[_k v]] (read-string v)) rows)]
    (ec.core.time/filter-facts parsed d)))

(defn entity
  "Materialize entity map for `eid` at bitemporal view `d` (latest value per attr)."
  [d eid]
  (when (ec.core.time/history? d)
    (throw (ex-info "datom.wal/entity refuses history view" {:eid eid})))
  (let [mine (sort-by #(:t % 0) (filter #(= (:e %) eid) (datoms d)))]
    (when (seq mine)
      (reduce (fn [m f] (assoc m (:a f) (:v f))) {:db/id eid} mine))))
