(ns datom.replica.audit
  "Independent audit of small histories and paged replay into private replacements. Never run in a writer turn."
  (:require [datom :as d] [datom.conn :as conn] [datom.db :as db]
            [datom.index :as index] [datom.store :as store]
            [datom.change.current :as current] [datom.replica.attributes :as a]))

(defn relations
  "A tag names a contribution within one cell. An observed tag stays
   withdrawn regardless of the order in which its observers arrive."
  [events]
  (let [ops (set (for [e events [s k op value _] (:ops e)]
                   [[s k] (:id e) op value]))
        parents (set (for [e events [s k _ _ seen] (:ops e) id seen]
                       [[s k] (:id e) id]))
        withdrawn (set (map (fn [[cell _ id]] [cell id]) parents))
        live (set (filter (fn [[cell id op _]]
                            (and (not= op :remove) (not (contains? withdrawn [cell id])))) ops))]
    {:operations ops :parents parents :live live}))

(defn project [p events]
  (let [{:keys [operations live] :as history} (relations events)
        grouped (group-by first live)]
    (reduce
      (fn [result cell]
        (let [tags (get grouped cell []) values (map last tags)
              policy (get (:policies p) (second cell))
              conflict (and (= policy :register) (> (count tags) 1))
              value (case policy
                      :counter (reduce + 0 values)
                      :set (vec (sort (distinct values)))
                      :register (when-not conflict (first values)))]
          (cond-> result
            conflict (update :conflicts conj cell)
            (some? value) (update :rows conj (conj cell value)))))
      (assoc history :conflicts #{} :rows #{}) (set (map first operations)))))

;; An intact projection alone cannot certify a restore. A corrupt live tag
;; changes the NEXT edit, while a corrupt withdrawal changes a DBSP consumer.
;; Keep live contributions by tag for sets and registers. Counter edits
;; cannot withdraw a tag, so a running sum suffices after deduplication.
(defn- visible [policy tags]
  (when (some? tags)
    (case policy
      :counter tags
      :register (when (= 1 (count tags)) (first (vals tags)))
      :set (vec (sort (set (vals tags)))))))

(defn- step [p prior id [cells changes] [s k op x seen]]
  (let [key [s k] policy (get (:policies p) k)
        tags (get cells key)
        updated (if (= :add op) (+ (or tags 0) x)
                  (let [remaining (reduce dissoc (or tags {}) seen)]
                    (if (= :remove op) remaining (assoc remaining id x))))
        before (visible policy tags) after (visible policy updated)]
    ;; Concurrent edits may both observe a tag already retired here.
    (doseq [parent seen]
      (a/check (some (fn [[subject attr action value]]
                       (and (= s subject) (= k attr)
                            (if (= :register policy) (= :put action)
                              (and (= :insert action) (= x value)))))
                     (:ops (prior parent))) :missing-parent))
    [(assoc cells key updated)
     (if (= before after) changes
       (cond-> changes
         (some? before) (conj [-1 key before])
         (some? after) (conj [1 key after])))]))

(defn- state-of [policy tags]
  (if (= :set policy)
    (reduce (fn [m [id v]] (assoc m v (conj (get m v #{}) id))) {} tags)
    tags))

(defn- check-state! [db p [[s k] tags]]
  (let [key (a/digest [(:version p) s k])
        ref [:sync/cell key]
        row (d/entity db ref)
        fields [:sync/state :sync/value]
        projected (current/lookup-fields db ref fields)
        policy (get (:policies p) k)
        expected (state-of policy tags)]
    (a/check (and (= s (:sync/subject row)) (= k (:sync/attr row))
                  (= (select-keys row fields) (select-keys projected fields))
                  (ec.core.compare/= expected (:sync/state row))
                  (= (visible policy tags) (:sync/value row))) :projection-mismatch)))

(defn- change-digest [prefix changes]
  (ec.io.crypto/sha256 (ec.data.bytes/term-encode ["datom.change.v1" prefix changes])))

(defn- verify-change! [row changes]
  (let [stored (:sync/change row)]
    (a/check (ec.core.compare/= stored (if (vector? stored) changes
                                         (change-digest (:sync/prefix row) changes)))
             :change-mismatch)))

(defn- verified-events [db p]
  (let [{:keys [high prefix]} (a/head db p)]
    (a/check (and (int? high) (<= 0 high 4096)) :audit-limit)
    (loop [i 1 chain (:version p) prior {} cells {} events [] live? false]
      (if (> i high)
        (do
          ;; A dangling unique key can redirect the next upsert even if no
          ;; visible row currently refers to it. This copy holds one scope.
          (a/check (= prefix chain) :history-mismatch)
          (doseq [attr [:sync/edit :sync/id :sync/slot]]
            (a/check (= high (count (d/datoms db :aevt attr))) :history-mismatch))
          (a/check (= (count cells) (count (d/datoms db :aevt :sync/cell))) :projection-mismatch)
          (doseq [cell cells] (check-state! db p cell))
          events)
        (let [row (a/entry db p i)
              e (a/validate! p (:sync/edit row))
              id (:id e) next (a/digest [chain id])]
          (a/check (and (= id (:sync/id row)) (not (contains? prior id))
                        (= next (:sync/prefix row))) :history-mismatch)
          (when-let [parent (:after e)]
            (a/check (contains? prior parent) :missing-parent))
          (let [[updated changes] (reduce (partial step p (fn [hash] (get prior hash)) id) [cells []] (:ops e))]
            (verify-change! row changes)
            (let [full? (vector? (:sync/change row))]
              (a/check (or full? (not live?)) :change-mismatch)
              (recur (inc i) next (assoc prior id e) updated (conj events e) full?))))))))

(defn compare-cut
  "Full independent recomputation for a private, isolated audit copy.
   The data query includes every materialized cell and catches stray rows."
  [db p]
  (let [events (verified-events db p)
        expected (project p events)
        rows (d/q '[:find ?s ?k ?v :where [?e :sync/subject ?s] [?e :sync/attr ?k]
                                           [?e :sync/value ?v]] db)
        cells (d/q '[:find ?s ?k :where [?e :sync/subject ?s] [?e :sync/attr ?k]] db)
        conflicting (set (filter (fn [[s k]] (= :conflict (:status (a/inspect db p s k)))) cells))]
    (a/check (and (= cells (set (map first (:operations expected))))
                  (= rows (:rows expected)) (= conflicting (:conflicts expected))) :projection-mismatch)
    expected))

(defn replay-copy!
  "Rehearse an additive schema change against one immutable source cut.
   Use a separate, unpublished destination. Exact prefix retries are safe."
  [source from destination to]
  (let [n (:high (a/head source from))
        snapshot (a/snapshot! destination to) existing (:high (a/head snapshot to))]
    (a/check (and (<= existing n 4096) (or (not (:causal from)) (:causal to))
                  (every? (fn [[k kind]] (= kind (get (:policies to) k))) (:policies from)))
             :incompatible-copy)
    (let [reference (compare-cut source from)
          _ (compare-cut snapshot to)]
      (loop [i 1 ids {}]
        (if (> i n)
          (let [result (compare-cut (a/snapshot! destination to) to)]
            (a/check (= (select-keys reference [:rows :conflicts])
                        (select-keys result [:rows :conflicts])) :copy-mismatch)
            {:through n :rewritten (- n existing)})
          (let [original (:sync/edit (a/entry source from i))
                mapped (mapv (fn [[s k op v seen]]
                               (a/check (every? #(contains? ids %) seen) :missing-parent)
                               [s k op v (vec (sort (map #(get ids %) seen)))]) (:ops original))
                after (when-let [parent (:after original)]
                        (a/check (contains? ids parent) :missing-parent)
                        (get ids parent))
                e (a/envelope to (:nonce original) mapped after)]
            (if (<= i existing)
              (a/check (= e (:sync/edit (a/entry snapshot to i))) :divergent-copy)
              (a/accept! destination to e))
            (recur (inc i) (assoc ids (:id original) (:id e)))))))))

;; One unpublished replacement, one atomic commit. Leave the old store
;; untouched for historical readers and rollback. Slot order, never the
;; destination transaction time, defines the replicated change stream.
(defn- append-op [[rows bytes] next]
  (let [total (+ bytes (ec.data.bytes/size (ec.data.bytes/term-encode next)))]
    (a/check (and (< (count rows) 4096) (<= total 1048576)) :copy-limit)
    [(conj rows next) total]))

(defn- append-row [acc row]
  (append-op acc (assoc row :db/id (- -1 (count (first acc))))))

(defn- append-entities [source acc ids fields]
  (reduce (fn [out batch]
            (let [entities (db/entities source batch)]
              (a/check (= (count batch) (count entities)) :copy-mismatch)
              (transduce (map #(select-keys % fields)) (completing append-row) out entities)))
          acc (partition-all 16 ids)))

(defn- copy-rows [source p cut]
  (let [tip {:sync/scope (:scope p) :sync/version (a/storage-version p (:layout (a/tip source p)))
             :sync/high (:high cut) :sync/prefix (:prefix cut)}
        ids (db/datoms-many source :aevt [[:sync/slot] [:sync/cell]])
        by-attr (group-by d/datom-a ids)
        slots (mapv d/datom-e (get by-attr :sync/slot []))
        cells (mapv d/datom-e (get by-attr :sync/cell []))]
    (a/check (= (:high cut) (count slots)) :history-mismatch)
    (a/check (<= (+ 1 (count slots) (count cells)) 4096) :copy-limit)
    (let [log (append-entities source (append-row [[] 0] tip) slots
                [:sync/id :sync/slot :sync/edit :sync/change :sync/prefix])]
      (first (append-entities source log cells
               [:sync/cell :sync/subject :sync/attr :sync/state :sync/value])))))

(defn compact-copy!
  "Copy one authenticated, synced replica snapshot to an empty private
   store with the same policy. Keep every slot and its stored change or digest, but only
   the latest state per cell. The host supplies the trusted cut separately.
   Use a new replica identity. No local transaction history, repair receipts
   or session state are migrated. Exact retries verify the resulting cut.
   Maximum 4096 rows and 1 MiB of term-encoded input rows per copy."
  [source p cut destination]
  (a/check (= cut (a/head source p)) :unexpected-cut)
  (a/check (and (int? (:high cut)) (<= 0 (:high cut) 4096)) :audit-limit)
  (let [before (a/snapshot! destination p)
        existing (a/head before p)
        fresh? (zero? (:high existing))]
    (a/check (or fresh? (= cut existing)) :divergent-copy)
    ;; Retrying a copy after carrying a read proof is safe. A live
    ;; repair cursor still disqualifies the destination.
    (a/check (every? #(and (not fresh?) (re-matches #"coverage/[a-f0-9]{64}" (d/datom-v %)))
                     (d/datoms before :aevt :sync/source)) :used-destination)
    (when fresh?
      (a/check (empty? (db/datoms-many before :aevt (mapv #(vector (:db/ident %)) a/schema)))
               :used-destination))
    (let [rows (when (and fresh? (pos? (:high cut))) (copy-rows source p cut))
          reference (compare-cut source p)]
      (when (seq rows)
        (conn/serialized! destination
          (fn []
            (a/check (= (d/basis-t before) (d/basis-t (d/db destination))) :destination-changed)
            (d/transact! destination rows))))
      (let [after (a/snapshot! destination p)]
        (a/check (and (= cut (a/head after p))
                      (= reference (compare-cut after p))
                      (= (a/oldest-cursor source p) (a/oldest-cursor after p))) :copy-mismatch)
        {:through cut :written (count rows)}))))

;; A private replacement may be built across many restarts. A page folds
;; only its touched cells, retaining the signed changes of every slot.
(defn- load-cell [db p [s k] loaded-bytes]
  ;; The intact private copy already encodes each visible value in its
  ;; tags. Only a register can become invisible and need a retraction.
  (let [r (current/lookup-fields db [:sync/cell (a/digest [(:version p) s k])] [:sync/state])
        st (:sync/state r)
        policy (get (:policies p) k)
        total (if r (+ loaded-bytes (ec.data.bytes/size (ec.data.bytes/term-encode r))) loaded-bytes)]
    (a/check (<= total 1048576) :copy-limit)
    [(when (= :register policy)
       (when-let [v (visible policy st)] {:db/id (:db/id r) :sync/value v}))
     total
     (if (and st (= :set policy))
       (reduce (fn [m [v ids]] (reduce (fn [m id] (assoc m id v)) m ids)) {} st)
       st)]))

(defn- page-tx [p through out cells original layout]
  (let [tip {:sync/scope (:scope p) :sync/version (a/storage-version p layout)
             :sync/high (:high through) :sync/prefix (:prefix through)}]
    (reduce
      (fn [acc [[s k] tags]]
        (let [kind (get (:policies p) k)
              old (get original [s k])
              value (visible kind tags)
              row (cond-> {:sync/cell (a/digest [(:version p) s k])
                           :sync/subject s :sync/attr k :sync/state (state-of kind tags)}
                    (some? value) (assoc :sync/value value))
              next (append-row acc row)]
          (if (and (nil? value) (some? (:sync/value old)))
            (append-op next [:db/retract (:db/id old) :sync/value (:sync/value old)])
            next)))
      (append-row out tip) cells)))

(defn- build-page [source db p start end retire layout]
  (loop [i (inc (:high start)) chain (:prefix start) edits {}
         cells {} original {} out [[] 0] loaded-bytes 0]
    (if (> i end)
      (let [through {:high end :prefix chain}
            [tx bytes] (page-tx p through out cells original layout)]
        {:through through :tx tx :bytes bytes})
      (let [row (a/entry source p i)
            e (a/validate! p (:sync/edit row))
            id (:id e) next (a/digest [chain id])
            prior (fn [hash]
                    (or (get edits hash)
                        (when-let [row (current/lookup-fields db [:sync/id hash] [:sync/edit])]
                          (let [edit (a/unpack-edit (:sync/edit row))]
                            (a/check (= hash (:id edit)) :history-mismatch)
                            edit))))]
        (a/check (and (= id (:sync/id row)) (= (str (:scope p) "/" i) (:sync/slot row))
                      (= next (:sync/prefix row)) (nil? (prior id))) :history-mismatch)
        (when-let [parent (:after e)] (a/check (prior parent) :missing-parent))
        (let [[loaded before total]
              (reduce (fn [[m old size] [s k _ _ _]]
                        (let [key [s k]]
                          (if (contains? m key) [m old size]
                            (let [[r bytes tags] (load-cell db p key size)]
                              [(assoc m key tags) (assoc old key r) bytes]))))
                      [cells original loaded-bytes] (:ops e))
              [updated changes] (reduce (partial step p prior id) [loaded []] (:ops e))]
          (verify-change! row changes)
          (recur (inc i) next (assoc edits id e) updated before
                 (append-row out (assoc (select-keys row [:sync/id :sync/slot :sync/prefix])
                                   :sync/edit (a/stored-edit layout e)
                                   :sync/change (if (<= i retire) (change-digest next changes) changes)))
                 total))))))

(defn- unused! [db attr]
  (let [lo (index/key-prefix :aevt attr)]
    (a/check (empty? (:datoms (store/page-datoms (db/store-of db) lo nil (index/prefix-end lo) 1)))
             :used-destination)))

(defn- retirement [source p high consumers]
  (if (nil? consumers) 0
    (do
      (a/check (and (vector? consumers) (seq consumers)) :missing-consumers)
      ;; Validate every cursor even after a consumer pins genesis.
      (transduce
        (map (fn [cut]
               (let [n (:high cut)]
                 (a/check (and (int? n) (<= 0 n high) (string? (:prefix cut))
                               (= (:prefix cut) (a/prefix-at source p n))) :unverified-cut)
                 n)))
        (completing min) high consumers))))

(defn- fit-page [start end build]
  ;; Only retry private planning. Never repeat a transaction or sync here.
  (loop [n (- end start)]
    (let [page (try (build (+ start n))
                    (catch e
                      (if (and (> n 1) (= :copy-limit (:kind (ex-data e))))
                        nil
                        (throw e))))]
      (if page page (recur (quot n 2))))))

(defn rebuild-page!
  "Replay up to limit slots of a trusted immutable source into a private,
   intact replacement. Start empty and dedicate the destination to this
   rebuild. Resume from its synced head, including after a lost reply.
   Authenticate cut separately. Keep the copy unpublished until :done?.
   Limit 1..64 edits and 1 MiB each of encoded prior cells and transaction rows.
   On overflow halve the requested range until it fits. A single oversized
   edit still fails with :copy-limit. Resume from :through until :done?.
   Optional consumers must contain every protected durable change cursor.
   Retire deltas through their minimum verified position. Keep this set fixed
   across restarts. Omit it to reconstruct all changes from the edit log.
   Optional layout :packed stores lossless tuple edits on nonempty rebuilds.
   Default :plain is compatible with older writers. Keep layout fixed on resume."
  ([source p cut destination limit]
   (rebuild-page! source p cut destination limit nil))
  ([source p cut destination limit consumers]
   (rebuild-page! source p cut destination limit consumers :plain))
  ([source p cut destination limit consumers layout]
   (a/storage-version p layout)
   (a/check (and (int? limit) (<= 1 limit 64)) :invalid-page)
   (let [high (:high cut)]
     (a/check (and (int? high) (<= 0 high 100000000) (<= high (:high (a/head source p)))
                   (string? (:prefix cut)) (= (:prefix cut) (a/prefix-at source p high))) :unexpected-cut)
     (a/check (or (pos? high) (= layout :plain)) :empty-packed-history)
     (let [db (a/snapshot! destination p) tip (a/tip db p) start (dissoc tip :layout)
           retire (retirement source p high consumers)
           n (:high start) end (min high (+ n limit))]
       (a/check (and (<= 0 n high) (= (:prefix start) (a/prefix-at source p n))) :divergent-copy)
       (when (pos? n)
         (a/check (= layout (:layout tip)) :layout-mismatch)
         (a/check (= (min n retire) (:high (a/oldest-cursor db p))) :retention-mismatch))
       (unused! db :sync/source)
       (when (zero? n) (doseq [attr a/schema] (unused! db (:db/ident attr))))
       (let [{:keys [through tx bytes]} (if (= n end) {:through start :bytes 0}
                                          (fit-page n end #(build-page source db p start % retire layout)))
             reached (:high through)]
         (when (= reached high) (a/check (= through cut) :history-mismatch))
         (conn/serialized! destination
           (fn []
             (a/check (= (d/basis-t db) (d/basis-t (d/db destination))) :destination-changed)
             (when tx (d/transact! destination tx))
             (store/sync! (:store destination))
             (a/check (= through (a/head (d/db destination) p)) :copy-mismatch)))
         {:through through :written (- reached n) :bytes bytes :done? (= reached high)})))))
