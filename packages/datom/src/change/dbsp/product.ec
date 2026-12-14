(ns datom.change.dbsp.product
  "Fixed-key counts over disjoint, independently writable Datom shards.
   Only exchange authenticated summaries. Never add overlapping copies."
  (:require [datom :as d] [datom.db :as db] [datom.store :as store]
            [datom.replica.attributes :as a] [datom.replica.ballot :as ballot]
            [datom.query.live :as live]))

(def schema [{:db/ident :product/origin :db/valueType :db.type/term}])

(defn plan
  "One immutable query, scope and set of [name epoch] origins. Install
   exactly one :product/origin fact per source at provisioning."
  [scope origins query]
  (a/check (and (a/label? scope) (vector? origins) (<= 1 (count origins) 128)
                (every? #(and (vector? %) (= 2 (count %)) (a/label? (first %))
                              (int? (second %)) (pos? (second %))) origins)
                (= (count origins) (count (set (map first origins))))
                (vector? query)) :invalid-plan)
  (let [order (vec (sort-by first origins))]
    {:scope scope :origins order :query query
     :stream (a/digest ["datom.count-product.v1" scope order query])}))

(defn- check-plan [p]
  (a/check (= p (plan (:scope p) (:origins p) (:query p))) :invalid-plan))

(defn- origin [database p]
  (let [{:keys [datoms more?]} (d/attribute-page database :product/origin nil 2)
        source (get (first datoms) 2)]
    (a/check (and (not more?) (= 1 (count datoms))
                  (contains? (set (:origins p)) source)) :wrong-source)
    source))

(defn- valid-slot? [slot]
  (and (vector? slot) (= 3 (count slot)) (every? int? slot)
       (pos? (first slot)) (<= 0 (second slot)) (<= 0 (nth slot 2))))

(defn- checked [p state]
  (let [known (set (:origins p)) slots (:slots state)]
    (a/check (and (= (:stream p) (:stream state)) (map? slots)
                  (<= (count slots) (count known))
                  (every? (fn [[k v]] (and (contains? known k) (valid-slot? v))) slots))
             :wrong-subscription)
    slots))

(defn resume
  "On the source, restore just its own slot from a trusted summary.
   A missing slot requires a bounded local scan. The source must retain
   its committed history and may never roll back under the same epoch."
  [database p state]
  (check-plan p)
  (let [source (origin database p)
        slot (when state (get (checked p state) source))]
    (live/resume-product database (:query p) slot)))

(defn sample!
  "Seal a view from this trusted source. Sync before announcing it.
   After concurrent changes catch up the view and try again."
  [conn p view]
  (check-plan p)
  (let [database (d/db conn) s (db/store-of database)
        source (origin database p) [l r] (:factors view)]
    (a/check (and (store/durable? s) (= (:view view) (db/view-key database))
                  (= (:basis view) (d/basis-t database)) (= (:query p) (:query view))
                  (= :count-product (get-in view [:plan :strategy]))
                  (= (:rows view) (live/product-rows [l r]))) :stale-view)
    (store/sync! s)
    {:stream (:stream p) :slots {source [(:basis view) l r]}}))

(defn- newer [x y]
  (cond (> (first x) (first y)) x
        (< (first x) (first y)) y
        (= x y) x
        :else (a/check false :diverged)))

(defn combine
  "Merge independently and in any order, including disconnected.
   A source's position orders its own replacements, including decreases."
  [p x y]
  (check-plan p)
  {:stream (:stream p) :slots (merge-with newer (checked p x) (checked p y))})

(defn rows
  "Return exact private rows at the supplied vector of source positions.
   Missing origins never count as zero. Recheck disclosure separately."
  [p state]
  (check-plan p)
  (let [slots (checked p state)
        add (fn [x y]
              (a/check (<= x (- 9223372036854775807 y)) :count-overflow)
              (+ x y))]
    (a/check (= (count (:origins p)) (count slots)) :incomplete-snapshot)
    (live/product-rows
      (reduce (fn [[l r] [_ x y]] [(add l x) (add r y)]) [0 0] (vals slots)))))

;; One compact cut per query. Positions start above zero. An all-zero
;; triple reserves space for a source that has not yet reported.
(defn- unpack [directory p decision]
  (let [values (:values decision)]
    (when decision
      (a/check (and (= :cut.v1 (:publication decision)) (= (:group decision) (:ballot/group directory))
                    (= (:stream p) (:stream decision)) (= (* 3 (count (:origins p))) (count values))
                    (= (:basis decision) (a/digest [(:stream p) values]))) :wrong-subscription))
    (let [slots (if decision
                  (into {} (keep (fn [[k triple]]
                                   (let [slot (vec triple)]
                                     (when (not= [0 0 0] slot) [k slot]))))
                        (map vector (:origins p) (partition 3 values))) {})
          state {:stream (:stream p) :slots slots}]
      (checked p state)
      state)))

(defn read!
  "Read the latest private summary from a cut-group majority."
  [directory p]
  (check-plan p)
  (a/check (:ballot/cut directory) :invalid-plan)
  (unpack directory p (ballot/latest! directory (:stream p) nil)))

(defn publish!
  "Merge a trusted summary with the current choice in one bounded
   cut-group vote. Retry the same summary on contention or lost reply."
  [directory p state]
  (check-plan p)
  (a/check (:ballot/cut directory) :invalid-plan)
  (checked p state)
  (let [build (fn [prior]
                (let [current (unpack directory p prior)
                      merged (combine p current state)]
                  (when (not= current merged)
                    (let [values (into [] (mapcat #(get (:slots merged) % [0 0 0])) (:origins p))]
                      {:publication :cut.v1 :stream (:stream p) :group (:ballot/group directory)
                       :revision (inc (get prior :revision 0)) :basis (a/digest [(:stream p) values])
                       :values values}))))
        [old decision] (ballot/advance! directory (:stream p) build)]
    (unpack directory p (or decision old))))
