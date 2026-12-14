; The transaction writer's current-value projection. History remains authoritative
; for snapshots. These records are derived, bounded by live values, and committed
; atomically with indexes. An attribute epoch invalidates older records when a
; writer that does not maintain this projection advances the attribute marker.
(ns datom.change.current
  (:require [datom.db :as db] [datom.change.current-read :as cr] [datom.schema.marks :as marks]
            [datom.index :as index] [datom.index.derived :as derived] [datom.change.recent :as recent]
            [datom.store :as store] [datom.codec :as codec] [datom.schema :as schema]))

(defn apply-pending
  "Apply one pair's realized datoms in operation order, including intra-tx changes."
  [values datoms]
  (reduce (fn [vs d]
            (let [v (get d 2)]
              (if (get d 4)
                (if (some (fn [x] (= x v)) vs) vs (conj vs v))
                (filterv (fn [x] (not (= x v))) vs))))
          values datoms))

(defn from-history
  "One linear pass; sort only surviving assertions, never the historical log.
   A retraction at the same tx wins, matching immutable database visibility."
  [datoms]
  (let [latest (reduce (fn [m d]
                        (let [v (index/value-key (get d 2)) old (get m v)]
                          (if (or (nil? old) (> (get d 3) (get old 3))
                                  (and (= (get d 3) (get old 3)) (not (get d 4))))
                            (assoc m v d) m))) {} datoms)]
    (mapv (fn [d] (get d 2))
      (sort-by (fn [d] (get d 3)) (filterv (fn [d] (get d 4)) (vals latest))))))

(defn- read-pair [store e a m read]
  (let [p (when m (read store [:datom.current/pair e a]))]
    (if (and p (= (:epoch m) (:epoch p)))
      (:values p)
      (from-history (index/scan store :eavt e a)))))

(defn values
  "Current values for a writer, with lazy adoption of pre-projection stores.
   Never used by historical/snapshot readers. An empty projection is a hit."
  [store e a]
  (read-pair store e a (cr/marker store a) derived/get-record))

(defn transaction-reader
  "Single writer turn only. Read each pair at its pre-commit basis once.
   Pending edits are applied by callers and never enter these caches."
  ([store] (transaction-reader store nil))
  ([store ops]
   (let [read (cr/record-reader store (when (<= 2 (count ops) 31)
                                        (mapv (fn [op] [(nth op 1) (nth op 2)]) ops)))
         marks (read store [:datom.attr-basis])
         markers (volatile! {}) pairs (volatile! {})]
     (fn [e a]
       (let [k [e a]]
         (or (get @pairs k)
             (let [m (if (contains? @markers a) (get @markers a)
                       (get (vswap! markers assoc a (cr/marker store a marks read)) a))
                   vs (read-pair store e a m read)]
               (vswap! pairs assoc k vs)
               vs)))))))

(defn- pair-reader [store fresh?]
  (if fresh? (fn [_ _] []) (fn [e a] (values store e a))))

(declare reverse-ops)

(defn by-pair
  "Group once for the whole commit. Includes transaction metadata."
  [datoms]
  (let [pairs (group-by (fn [d] [(get d 0) (get d 1)]) datoms)]
    [pairs (set (mapv second (keys pairs)))]))

(defn- forward-ops
  "Projection and coverage evidence for the SAME atomic commit as datoms.
   An interrupted/legacy writer invalidates the attribute epoch, not history."
  [store sch grouped tx before]
   ;; EAGER on purpose: this runs inside every commit over every datom. A lazy
   ;; `mapcat` here creates one lazy cell per pair, and each cell walks what its
   ;; step captured (`pairs`, `datoms`, `store`) for memo resources — measured
   ;; 0.27 ms per datom, 3 s for a 2 500-datom transaction. `mapv` builds the
   ;; same op vector with no cells.
   (let [[pairs attrs] grouped
         marks (derived/get-record store [:datom.attr-basis])
         epochs (reduce (fn [m a] (assoc m a (or (:epoch (cr/marker store a marks)) tx))) {} attrs)
         headers (reduce (fn [acc a]
                           (let [ops (into acc (derived/put-ops [:datom.current/attribute a]
                                                 {:basis tx :epoch (get epochs a)}))]
                             (if-let [links (recent/record-ops sch pairs marks a tx)]
                               (into ops links) ops))) [] attrs)]
     (into headers
       (mapv (fn [[[e a] ds]]
               (let [prior (before e a)
                     values (if (and (empty? prior) (= 1 (count ds)) (get (first ds) 4))
                              [(get (first ds) 2)]
                              (apply-pending prior ds))]
                 [:put (derived/record-key [:datom.current/pair e a])
                  {:epoch (get epochs a) :basis tx :values values}]))
             pairs))))

(defn grouped-ops [store schema grouped tx before]
  (into (forward-ops store schema grouped tx before)
        (reverse-ops store schema grouped tx before)))

(defn projection-ops [store schema datoms tx before]
  (grouped-ops store schema (by-pair datoms) tx before))

(defn transaction-ops
  ([store datoms tx] (transaction-ops store datoms tx false))
  ([store datoms tx fresh?]
   (forward-ops store nil (by-pair datoms) tx (pair-reader store fresh?)))
  ([store schema datoms tx fresh?]
   (projection-ops store schema datoms tx (pair-reader store fresh?))))

(defn excision-ops
  "Erasure removes projected values as well as their historical datoms."
  [datoms]
  (let [[pairs attrs] (by-pair datoms)]
    (into (recent/erase-ops attrs)
      (mapv (fn [[e a]] [:delete (derived/record-key [:datom.current/pair e a])]) (keys pairs)))))

(defn projected-values
  "Optional point-read fast path for an immutable current database view.
   nil means use the ordinary snapshot reader. Both coverage and pair basis
   are checked: a commit between the two reads cannot leak a newer value."
  [db e a]
  (cr/projected-values db e a))

(defn lookup-fields
  "Read selected cardinality-one fields of an entity named by a unique
   lookup ref. Tracked reads use exact EAVT pairs so dependencies include
   the requested fields. An absent or stale projection falls back per pair."
  [db ref attrs]
  (when (or (not (vector? ref)) (not= 2 (count ref))
            (not= :current (:filter-mode db)))
    (throw (ex-info "Expected a unique lookup ref on a current view" {:kind :invalid-lookup})))
  (when-let [e (db/resolve-eid db ref)]
    (let [tracked? (marks/tracking?)
          read (when-not tracked?
                 (cr/record-reader (:store db) (when (and (vector? attrs) (<= 2 (count attrs) 31))
                                                (mapv (fn [a] [e a]) attrs))))]
      (reduce (fn [m a]
                (when (schema/many? (db/schema-of db) a)
                  (throw (ex-info "Expected a single-valued attribute" {:kind :many-valued})))
                (let [p (when-not tracked? (cr/projected-values db e a read))
                      v (if p (first (:values p)) (db/attr-value db e a))]
                  (if (nil? v) m (assoc m a v))))
              {:db/id e} attrs))))

;; Ordered reverse current values share the source store and source commit.
;; Rows use the existing datom representation so bounded native store pages
;; handle them without another substrate format or opaque object decoder.
(def REVERSE-PREFIX (ec.data.bytes/from-iolist (to-list [0 99 1])))
(def DIRTY-PREFIX (ec.data.bytes/from-iolist (to-list [0 99 2])))
(def REVERSE-VERSION 2) ; canonical sequential value keys
(defn- facet-prefix [prefix components]
 (codec/concat-bins (into [prefix] (mapv codec/encode-value components))))
(defn reverse-prefix [a & components] (facet-prefix REVERSE-PREFIX (into [a] components)))
(defn- dirty-prefix [a & components] (facet-prefix DIRTY-PREFIX (into [a] components)))
(defn- reverse-key [e a v] (reverse-prefix a v e))
(defn- dirty-key [e a v] (dirty-prefix a v e))
(defn- reverse-ident [a] [:datom.current/reverse a])
(defn- reverse-definition [sch a]
 {:version REVERSE-VERSION :type (schema/value-type sch a)
  :many (schema/many? sch a) :indexed (schema/indexed? sch a)})
(defn- committed-at [s a] (get (derived/get-record s [:datom.attr-basis]) a 0))
(defn reverse-certificate [s a] (derived/get-record s (reverse-ident a)))
(defn- reverse-current? [s sch a c]
 (and c (= (reverse-definition sch a) (:definition c))
      (ec.core.types/integer? (:through c)) (>= (:through c) 0)
      (ec.core.types/integer? (:epoch c)) (> (:epoch c) 0)
      (= (committed-at s a) (:through c))))
(defn- empty-prefix? [s prefix]
 (let [page (store/ordered-page s prefix nil (index/prefix-end prefix) 1 :asc)]
  (and (nil? (:refused page)) (:end? page) (empty? (:datoms page)))))
(defn- empty-attribute? [s a]
 (and (store/ordered-page-capable? s)
      (empty-prefix? s (index/key-prefix :aevt a))
      (empty-prefix? s (reverse-prefix a)) (empty-prefix? s (dirty-prefix a))))
(defn- initial-reverse [s sch a old tx]
 {:definition (reverse-definition sch a) :epoch (inc (:epoch old 0)) :through tx :coverage-basis tx
  :phase (if (and (nil? old) (empty-attribute? s a)) :complete :clear-values)})
(defn- row-ops [phase e a before after tx]
 ;; eager (reduce, not lazy mapcat/distinct/concat): runs per pair per commit
 (let [building? (= :build phase)
       after-set (set (mapv index/value-key after))
       vs (reduce (fn [acc v] (let [key (index/value-key v)]
                              (if (contains? (:seen acc) key) acc
                                {:seen (conj (:seen acc) key) :out (conj (:out acc) v)})))
                  {:seen #{} :out []} (into (vec before) after))]
  (reduce
   (fn [acc v]
    (let [live? (contains? after-set (index/value-key v))
          row [e a v tx live?] key (reverse-key e a v) dirty (dirty-key e a v)]
     (if live?
      (conj acc [:put key row] [:delete dirty])
      (if building? (conj acc [:put key row] [:put dirty row]) (conj acc [:delete key] [:delete dirty])))))
   [] (:out vs))))
(defn- reverse-ops
 "Reverse values and coverage in the SAME native source commit. Old callers
  without schema remain legacy writers: their attribute marks invalidate this
  facet rather than silently certifying partial maintenance."
 [s sch grouped tx read-before]
 (let [[pairs attrs] grouped
       ;; eager throughout: lazy keep/mapcat here cost one walked cell per pair
       headers (reduce (fn [m a]
          (if (schema/indexed? sch a)
           (let [old (reverse-certificate s a)]
            (assoc m a (if (reverse-current? s sch a old) (assoc old :through tx)
                         (initial-reverse s sch a old tx))))
           m)) {} attrs)
       head-ops (reduce (fn [acc [a header]] (into acc (derived/put-ops (reverse-ident a) header))) [] headers)]
  (if (empty? headers)
   head-ops
   (reduce (fn [acc [[e a] ds]]
    (let [header (get headers a)]
     (if (and header (contains? #{:complete :build :drain} (:phase header)))
      (let [before (read-before e a) after (apply-pending before ds)]
       (reduce conj acc (row-ops (:phase header) e a before after tx)))
      acc))) head-ops pairs))))
(defn reverse-transaction-ops [s sch datoms tx fresh?]
  (reverse-ops s sch (by-pair datoms) tx (pair-reader s fresh?)))

(defn reverse-excision-ops
 "Erase every named reverse value and dirty entry in the source erasure commit.
  Historical rows cannot survive as a derived current value."
 [s datoms tx]
 (let [attrs (set (mapv index/-a datoms))
       coords (set (mapv (fn [dt] [(index/-e dt) (index/-a dt) (index/-v dt)]) datoms))]
  (into (vec (mapcat (fn [[e a v]] [[:delete (reverse-key e a v)] [:delete (dirty-key e a v)]]) coords))
   (mapcat (fn [a]
    (when-let [header (reverse-certificate s a)]
     ;; Legacy gaps remain gaps. Erasure cannot certify incomplete coverage.
     (if (= (:through header) (committed-at s a))
      (derived/put-ops (reverse-ident a) (assoc header :through tx))
      (derived/put-ops (reverse-ident a)
       (assoc header :through tx :epoch (inc (:epoch header 0)) :phase :clear-values :after nil))))) attrs))))
(defn current-view? [db]
 (and (= :current (:filter-mode db)) (nil? (:since-t db))
      (nil? (:valid-at db)) (nil? (:valid-between db))))
(defn reverse-values
 "Certified current [entity value] rows, or nil for ordinary historical fallback.
  Excluded values are skipped physically. No hit for older/valid-time views or
  a relevant commit between header validation and row materialization."
 ([db a] (reverse-values db a {}))
 ([db a opts]
  (when (and (current-view? db) (map? opts)
             (every? #{:exclude-values} (keys opts))
             (or (nil? (:exclude-values opts)) (and (vector? (:exclude-values opts)) (<= (count (:exclude-values opts)) 64))))
   (let [s (:store db) sch (:schema db) header (reverse-certificate s a)]
    (when (and (schema/indexed? sch a) (= :complete (:phase header))
               (reverse-current? s sch a header)
               (<= (max (:through header) (:coverage-basis header 0)) (:basis-t db)))
     (let [base (reverse-prefix a) hi (index/prefix-end base)
           excluded (sort (distinct (mapv #(reverse-prefix a %) (:exclude-values opts []))))
           ranges (loop [lo base remaining excluded out []]
                    (if-let [skip (first remaining)]
                     (recur (index/prefix-end skip) (rest remaining) (conj out [lo skip]))
                     (conj out [lo hi])))
           rows (vec (mapcat (fn [[lo upper]] (store/scan-datoms s lo upper)) ranges))]
      (when (and (= header (reverse-certificate s a)) (reverse-current? s sch a header))
       {:rows (mapv (fn [dt] [(index/-e dt) (index/-v dt)]) (filterv index/assertion? rows))
        :epoch (:epoch header) :through (:through header)})))))))

(defn- page-failure [page]
 (cond (:refused page) (:refused page)
       (and (:byte-limited? page) (empty? (:datoms page))) :row-exceeds-budget
       :else nil))
(defn- clear-step [s a header limit dirty?]
 (let [prefix (if dirty? (dirty-prefix a) (reverse-prefix a))
       page (store/ordered-page s prefix nil (index/prefix-end prefix) limit :asc)]
  (if-let [reason (page-failure page)] {:status :unavailable :reason reason :ops [] :examined 0}
   (let [next (if (:end? page) (assoc header :phase (if dirty? :build :clear-dirty) :after nil) header)
         ops (mapv (fn [dt] [:delete ((if dirty? dirty-key reverse-key) (index/-e dt) a (index/-v dt))]) (:datoms page))]
    {:status :building :phase (:phase next) :header next :ops ops :examined (count (:datoms page))}))))
(defn- build-step [s a header limit]
 (let [prefix (index/key-prefix :aevt a)
       page (store/ordered-page s prefix (:after header) (index/prefix-end prefix) limit :asc)]
  (if-let [reason (page-failure page)] {:status :unavailable :reason reason :ops [] :examined 0}
   (let [rows (reduce (fn [out dt]
          (if (> (index/-tx dt) (:cutoff header)) out
           (let [key (reverse-key (index/-e dt) a (index/-v dt))
                 prior (if (contains? out key) (get out key) (store/-get s key))]
            ;; Current writer testimony beats all scanned history. At equal
            ;; history tx a retraction wins, matching from-history visibility.
            (if (and prior (or (> (index/-tx prior) (index/-tx dt))
                              (and (= (index/-tx prior) (index/-tx dt)) (index/retraction? prior)))) out
             (assoc out key dt))))) {} (:datoms page))
         ops (vec (mapcat (fn [[key dt]]
          [[:put key dt] (if (index/assertion? dt)
                          [:delete (dirty-key (index/-e dt) a (index/-v dt))]
                          [:put (dirty-key (index/-e dt) a (index/-v dt)) dt])]) rows))
         next (if (:end? page) (assoc header :phase :drain :after nil :coverage-basis (:cutoff header))
                (assoc header :after (:last page)))]
    {:status :building :phase (:phase next) :header next :ops ops :examined (count (:datoms page))}))))
(defn- drain-step [s a header limit]
 (let [prefix (dirty-prefix a)
       page (store/ordered-page s prefix nil (index/prefix-end prefix) limit :asc)]
  (if-let [reason (page-failure page)] {:status :unavailable :reason reason :ops [] :examined 0}
   (let [ops (vec (mapcat (fn [dt]
          (let [key (reverse-key (index/-e dt) a (index/-v dt)) current (store/-get s key)]
           (cond-> [[:delete (dirty-key (index/-e dt) a (index/-v dt))]]
            (and current (index/retraction? current)) (conj [:delete key])))) (:datoms page)))
         next (if (:end? page) (dissoc (assoc header :phase :complete) :after :cutoff) header)]
    {:status (if (:end? page) :complete :building) :phase (:phase next)
     :header next :ops ops :examined (count (:datoms page))}))))
(defn adoption-step
 "One physical-row-bounded reverse-facet maintenance step. Caller MUST hold
  the existing source writer through reads and returned ops commit. Partial
  coverage never authorizes a read; native source writes maintain the frontier."
 [s sch a basis limit]
 (cond
  (not (and (ec.core.types/integer? limit) (<= 1 limit 1024)))
   (throw (ex-info "Use a bounded current facet adoption page" {:kind :current-adoption-limit}))
  (not (schema/indexed? sch a)) {:status :unavailable :reason :attribute-not-indexed :ops [] :examined 0}
  (not (store/ordered-page-capable? s)) {:status :unavailable :reason :bounded-substrate-unavailable :ops [] :examined 0}
  :else
   (let [old (reverse-certificate s a) committed (committed-at s a)
         header (if (reverse-current? s sch a old) old
                  {:definition (reverse-definition sch a) :epoch (inc (:epoch old 0))
                   :through committed :phase :clear-values})
         result (case (:phase header)
          :complete {:status :complete :phase :complete :ops [] :examined 0}
          :clear-values (clear-step s a header limit false)
          :clear-dirty (let [step (clear-step s a header limit true)]
                         (if (= :build (:phase step))
                          (update step :header assoc :cutoff (max basis (or committed 0))) step))
          :build (build-step s a header limit)
          :drain (drain-step s a header limit)
          (throw (ex-info "Current facet has an unknown adoption phase" {:kind :current-adoption-phase})))]
    (if-let [next (:header result)]
     (-> result (update :ops into (derived/put-ops (reverse-ident a) next)) (dissoc :header)) result))))
