(ns datom.replica.audit
  "Independent reference for small copied histories. Never run in a writer turn."
  (:require [datom :as d] [datom.conn :as conn] [datom.db :as db] [datom.current :as current] [datom.replica.attributes :as a]))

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
                     (:ops (get prior parent))) :missing-parent))
    [(assoc cells key updated)
     (if (= before after) changes
       (cond-> changes
         (some? before) (conj [-1 key before])
         (some? after) (conj [1 key after])))]))

(defn- check-state! [db p [[s k] tags]]
  (let [key (a/digest [(:version p) s k])
        ref [:sync/cell key]
        row (d/entity db ref)
        fields [:sync/state :sync/value]
        projected (current/lookup-fields db ref fields)
        policy (get (:policies p) k)
        expected (case policy
                   :register tags
                   :counter (visible policy tags)
                   :set (reduce (fn [m [id v]] (assoc m v (conj (get m v #{}) id))) {} tags))]
    (a/check (and (= s (:sync/subject row)) (= k (:sync/attr row))
                  (= (select-keys row fields) (select-keys projected fields))
                  (ec.lang.compare/= expected (:sync/state row))
                  (= (visible policy tags) (:sync/value row))) :projection-mismatch)))

(defn- verified-events [db p]
  (let [{:keys [high prefix]} (a/head db p)]
    (a/check (and (int? high) (<= 0 high 4096)) :audit-limit)
    (loop [i 1 chain (:version p) prior {} cells {} events []]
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
          (let [[updated changes] (reduce (partial step p prior id) [cells []] (:ops e))]
            (a/check (ec.lang.compare/= changes (:sync/change row)) :change-mismatch)
            (recur (inc i) next (assoc prior id e) updated (conj events e))))))))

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
(defn- append-row [[rows bytes] row]
  (let [next (assoc row :db/id (- -1 (count rows)))
        total (+ bytes (ec.data.bytes/size (ec.data.bytes/term-encode next)))]
    (a/check (and (< (count rows) 4096) (<= total 1048576)) :copy-limit)
    [(conj rows next) total]))

(defn- append-entities [source acc ids fields]
  (reduce (fn [out batch]
            (let [entities (db/entities source batch)]
              (a/check (= (count batch) (count entities)) :copy-mismatch)
              (transduce (map #(select-keys % fields)) (completing append-row) out entities)))
          acc (partition-all 16 ids)))

(defn- copy-rows [source p cut]
  (let [tip {:sync/scope (:scope p) :sync/version (:version p)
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
   store with the same policy. Keep every slot and signed delta, but only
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
                      (= reference (compare-cut after p))) :copy-mismatch)
        {:through cut :written (count rows)}))))
