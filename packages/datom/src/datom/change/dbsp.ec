(ns datom.change.dbsp
  "Avenue 6: End-to-End DBSP Incremental Dataflow over Datom Transaction Deltas.

   Maintains BOTH:
     1. An entity map store (`{eid -> entity-map}`) updated in O(Delta) via
        Perceus FBIP ShapeMaps.
     2. A columnar SoA analytical store (`ec.col/build`) updated in O(Delta)
        in-place via `ec.col/apply-deltas!` — zero full-table rebuilds!

   Returns `{:changed-eids #{...} :changed-attrs #{...} :applied k}` on every
   transaction so downstream views skip work in O(1) when `:changed-attrs` does
   not intersect their statically inferred `:read-set`.")

(defn create-stream
  "Create an incremental DBSP stream over `entities` with columnar `schema`
   and primary key keyword `id-kw` (default `:id`)."
  ([entities schema] (create-stream entities schema :id))
  ([entities schema id-kw]
   (let [col-id (ec.col/build entities schema id-kw)
         by-id (loop [i 0 n (count entities) acc {}]
                 (if (< i n)
                   (let [e (nth entities i)]
                     (recur (inc i) n (assoc acc (get e id-kw) e)))
                   acc))
         order (mapv (fn [e] (get e id-kw)) entities)]
     {:col-id col-id
      :id-kw id-kw
      :schema schema
      :state (atom {:by-id by-id :order order :tx 0})})))

(defn transact-deltas!
  "Apply a batch of Datom deltas `[[eid attr val added?] ...]` in O(Delta):
     1. Updates the columnar SoA store in-place (`ec.col/apply-deltas!`).
     2. Updates only the Delta affected entities in `:by-id`.
     3. Returns `{:tx n :applied k :changed-eids #{...} :changed-attrs #{...}}`."
  [stream deltas]
  (let [applied (ec.col/apply-deltas! (:col-id stream) deltas)
        id-kw (:id-kw stream)
        res (swap! (:state stream)
                   (fn [st]
                     (let [next-tx (inc (:tx st))]
                       (loop [i 0
                              n (count deltas)
                              by-id (:by-id st)
                              order (:order st)]
                         (if (< i n)
                           (let [d (nth deltas i)
                                 eid (nth d 0)
                                 attr (nth d 1)
                                 val (nth d 2)
                                 added? (nth d 3)
                                 prev (get by-id eid)]
                             (cond
                               (and added? prev)
                                 (recur (inc i) n (assoc by-id eid (assoc prev attr val)) order)
                               (and added? (nil? prev))
                                 (recur (inc i) n
                                        (assoc by-id eid (assoc {id-kw eid} attr val))
                                        (conj order eid))
                               (and (not added?) prev (nil? val))
                                 (recur (inc i) n
                                        (dissoc by-id eid)
                                        (filterv (fn [k] (not= k eid)) order))
                               (and (not added?) prev)
                                 (recur (inc i) n (assoc by-id eid (dissoc prev attr)) order)
                               :else
                                 (recur (inc i) n by-id order)))
                           {:by-id by-id :order order :tx next-tx})))))]
    (loop [i 0 n (count deltas) eids #{} attrs #{}]
      (if (< i n)
        (let [d (nth deltas i)]
          (recur (inc i) n (conj eids (nth d 0)) (conj attrs (nth d 1))))
        {:tx (:tx res)
         :applied applied
         :changed-eids eids
         :changed-attrs attrs}))))

(defn current-entities
  "Return the current ordered vector of entity maps."
  [stream]
  (let [{:keys [by-id order]} @(:state stream)]
    (mapv (fn [eid] (get by-id eid)) order)))

(defn query-sum
  "Branchless SIMD-friendly columnar sum over the O(Delta)-maintained SoA store."
  [stream sum-col preds]
  (ec.col/query-sum (:col-id stream) sum-col preds))

(defn query-count
  "Branchless SIMD-friendly columnar count over the O(Delta)-maintained SoA store."
  [stream preds]
  (ec.col/query-count (:col-id stream) preds))

(defn stats
  "Return columnar engine telemetry `{:len n :shape-fast-hits h}`."
  [stream]
  (ec.col/stats (:col-id stream)))

;; ============================================================================
;; Relational DBSP Incremental Operators (O(Delta) Filter, Group-By, Equi-Join)
;; ============================================================================

(defn create-filter
  "Create an O(Delta) materialized filter index over `entities` matching `(pred e)`."
  [entities id-kw pred]
  (let [matched (reduce (fn [acc e]
                          (if (pred e)
                            (assoc acc (get e id-kw) e)
                            acc))
                        {}
                        entities)]
    {:id-kw id-kw :pred pred :state (atom matched)}))

(defn apply-filter-deltas!
  "Update a materialized filter in O(Delta) given `changed-eids` and current `by-id` map."
  [flt changed-eids by-id]
  (let [pred (:pred flt)]
    (swap! (:state flt)
           (fn [m]
             (reduce (fn [acc eid]
                       (let [e (get by-id eid)]
                         (if (and e (pred e))
                           (assoc acc eid e)
                           (dissoc acc eid))))
                     m
                     changed-eids)))))

(defn create-group-by
  "Create an O(Delta) incremental group-by aggregate `{group-k -> {:count n :sum s}}`.
   Maintains a per-entity contribution table so each delta subtracts the old
   contribution and adds the new contribution in O(1) — zero full scans!"
  [entities id-kw group-fn val-fn pred]
  (let [init (reduce (fn [[groups contrib] e]
                       (let [eid (get e id-kw)]
                         (if (or (nil? pred) (pred e))
                           (let [gk (group-fn e)
                                 v (or (val-fn e) 0)
                                 prev (or (get groups gk) {:count 0 :sum 0})]
                             [(assoc groups gk {:count (inc (:count prev))
                                                :sum (+ (:sum prev) v)})
                              (assoc contrib eid [gk v])])
                           [groups contrib])))
                     [{} {}]
                     entities)]
    {:id-kw id-kw
     :group-fn group-fn
     :val-fn val-fn
     :pred pred
     :state (atom {:groups (nth init 0) :contrib (nth init 1)})}))

(defn apply-group-by-deltas!
  "Apply O(Delta) updates to a `group-by` materialized view for `changed-eids`."
  [gb changed-eids by-id]
  (let [group-fn (:group-fn gb)
        val-fn (:val-fn gb)
        pred (:pred gb)]
    (:groups
      (swap! (:state gb)
             (fn [{:keys [groups contrib]}]
               (let [[g2 c2]
                     (reduce
                       (fn [[gs cs] eid]
                         ;; 1. Retract old contribution in O(1)
                         (let [old (get cs eid)
                               gs1 (if old
                                     (let [ogk (nth old 0)
                                           ov (nth old 1)
                                           cur (get gs ogk)
                                           nc (dec (:count cur))
                                           ns (- (:sum cur) ov)]
                                       (if (<= nc 0)
                                         (dissoc gs ogk)
                                         (assoc gs ogk {:count nc :sum ns})))
                                     gs)
                               cs1 (if old (dissoc cs eid) cs)
                               ;; 2. Assert new contribution in O(1)
                               e (get by-id eid)]
                           (if (and e (or (nil? pred) (pred e)))
                             (let [ngk (group-fn e)
                                   nv (or (val-fn e) 0)
                                   cur (or (get gs1 ngk) {:count 0 :sum 0})]
                               [(assoc gs1 ngk {:count (inc (:count cur))
                                                :sum (+ (:sum cur) nv)})
                                (assoc cs1 eid [ngk nv])])
                             [gs1 cs1])))
                       [groups contrib]
                       changed-eids)]
                 {:groups g2 :contrib c2}))))))

(defn create-join
  "Create an O(Delta) incremental equi-join `left ⋈ right` on `left-fk` = `right-pk`."
  [left-entities right-entities left-id-kw right-id-kw left-fk right-pk]
  (let [r-by-k (reduce (fn [m r] (assoc m (get r right-pk) r)) {} right-entities)
        l-by-k (reduce (fn [m l]
                         (let [k (get l left-fk)
                               lid (get l left-id-kw)]
                           (assoc m k (conj (or (get m k) #{}) lid))))
                       {}
                       left-entities)
        l-map (reduce (fn [m l] (assoc m (get l left-id-kw) l)) {} left-entities)
        joined (reduce (fn [m l]
                         (let [lid (get l left-id-kw)
                               k (get l left-fk)
                               r (get r-by-k k)]
                           (if r (assoc m lid [l r]) m)))
                       {}
                       left-entities)]
    {:left-id-kw left-id-kw
     :right-id-kw right-id-kw
     :left-fk left-fk
     :right-pk right-pk
     :state (atom {:r-by-k r-by-k :l-by-k l-by-k :l-map l-map :joined joined})}))

(defn apply-join-left-deltas!
  "Update equi-join in O(Delta) when left entities change."
  [jn changed-lids left-by-id]
  (let [left-fk (:left-fk jn)]
    (:joined
      (swap! (:state jn)
             (fn [{:keys [r-by-k l-by-k l-map joined]}]
               (reduce
                 (fn [{:keys [r-by-k l-by-k l-map joined]} lid]
                   (let [old-l (get l-map lid)
                         l-by-k1 (if old-l
                                   (let [ok (get old-l left-fk)]
                                     (assoc l-by-k ok (disj (or (get l-by-k ok) #{}) lid)))
                                   l-by-k)
                         new-l (get left-by-id lid)]
                     (if new-l
                       (let [nk (get new-l left-fk)
                             r (get r-by-k nk)]
                         {:r-by-k r-by-k
                          :l-by-k (assoc l-by-k1 nk (conj (or (get l-by-k1 nk) #{}) lid))
                          :l-map (assoc l-map lid new-l)
                          :joined (if r (assoc joined lid [new-l r]) (dissoc joined lid))})
                       {:r-by-k r-by-k
                        :l-by-k l-by-k1
                        :l-map (dissoc l-map lid)
                        :joined (dissoc joined lid)})))
                 {:r-by-k r-by-k :l-by-k l-by-k :l-map l-map :joined joined}
                 changed-lids))))))

;; ============================================================================
;; Ecosystem Bridge: `datom.conn/listen!` -> O(Delta) DBSP Stream
;; ============================================================================

(defn tx-datoms->deltas
  "Normalize Datom `tx-datoms` (vectors `[e a v tx added?]` or maps `{:e :a :v :added}`)
   into canonical DBSP deltas `[[e a v added?] ...]`."
  [tx-datoms]
  (let [n (count tx-datoms)]
    (loop [i 0 out []]
      (if (< i n)
        (let [d (nth tx-datoms i)]
          (cond
            (vector? d)
              (let [len (count d)]
                (if (>= len 5)
                  (recur (inc i) (conj out [(nth d 0) (nth d 1) (nth d 2) (boolean (nth d 4))]))
                  (if (>= len 4)
                    (recur (inc i) (conj out [(nth d 0) (nth d 1) (nth d 2) (boolean (nth d 3))]))
                    (recur (inc i) out))))
            (map? d)
              (recur (inc i) (conj out [(:e d) (:a d) (:v d) (if (contains? d :added) (boolean (:added d)) true)]))
            :else
              (recur (inc i) out)))
        out))))

(defn attach-conn!
  "Subscribe a `datom.change.dbsp` stream directly to a live `datom.conn` commit stream!
   Opts:
     :attrs    #{...}  — optional attribute filter passed to `datom.conn/listen!`
     :on-delta (fn [tx-res deltas]) — optional callback after each O(Delta) update.
   Returns `{:pid pid :stop (fn [] ...)}`."
  ([stream conn] (attach-conn! stream conn {}))
  ([stream conn opts]
   (let [on-delta (:on-delta opts)
         listen-opts (if (:attrs opts) {:attrs (:attrs opts)} {})
         pid (spawn
               (fn []
                 (datom.conn/listen! conn listen-opts)
                 (loop []
                   (let [msg (receive)]
                     (when-not (= msg :stop)
                       (when (and (vector? msg) (= (first msg) :datom/tx))
                         (let [deltas (tx-datoms->deltas (nth msg 2))]
                           (when (seq deltas)
                             (let [res (transact-deltas! stream deltas)]
                               (when on-delta (on-delta res deltas))))))
                       (recur))))))]
     {:pid pid
      :stop (fn [] (ec.system.process/send pid :stop))})))
