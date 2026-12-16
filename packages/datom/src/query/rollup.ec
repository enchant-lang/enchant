(ns datom.query.rollup
  "Maintain a grouped sum or entity count through a cardinality-one reference.
   Retain [count sum] per owner and per visible group, never the joined jobs."
  (:require [datom.db :as db] [datom.schema :as schema]
            [compiler.datalog.parse :as parse] [compiler.datalog.agg :as agg]))

(defn match-plan [sch {:keys [find with patterns excluded filters attrs]}]
  ;; Counts already project job identity. Sums need :with to preserve it.
  (let [[group expr] find
        op (when (agg/aggregate-form? expr) (first expr))
        counting? (= 'count op)
        job (if counting? (second expr) (first with))]
    (when (and (= 2 (count find)) (empty? filters)
               (if counting? (empty? with) (and (= 'sum op) (= 1 (count with))))
               (= (if counting? 2 3) (count patterns)) (<= (count excluded) 1)
               (= (count attrs) (+ (count patterns) (count excluded)))
               (every? #(and (true? (:live/track (get sch %))) (not (schema/many? sch %))) attrs))
      (let [amount (second expr)
            by-value (fn [x] (first (filter #(= x (get % 2)) patterns)))
            [person label] (by-value group)
            [j value] (if counting? [job nil] (by-value amount))
            [k owner] (by-value person)
            [h hidden flag] (first excluded)
            vars (if counting? [group job person] [group job person amount])]
        (when (and (= (count vars) (count (set vars))) (every? parse/variable? vars)
                   (= j k job) (schema/ref? sch owner)
                   (or counting? (= :db.type/long (schema/value-type sch value)))
                   (#{:db.type/string :db.type/keyword} (schema/value-type sch label))
                   (or (empty? excluded)
                       (and (= job h) (true? flag) (= :db.type/boolean (schema/value-type sch hidden)))))
          {:job job :person person :value value :owner owner :label label :hidden hidden})))))

(defn- post [m key n amount]
  (let [[count-before sum-before] (get m key [0 0])
        size (+ count-before n) total (+ sum-before amount)]
    (when (or (neg? size) (and (zero? size) (not (zero? total))))
      (throw (ex-info "Invalid rollup delta" {:reason :rebuild-required})))
    (if (zero? size) (dissoc m key) (assoc m key [size total]))))

(defn- contribution [database spec job owner]
  (when (and owner (or (nil? (:hidden spec))
                       (not (true? (db/attr-value database job (:hidden spec))))))
    (when-let [amount (if-let [a (:value spec)] (db/attr-value database job a) 1)]
      [owner amount])))

(defn- group-of [database spec person]
  (db/attr-value database person (:label spec)))

(defn- install [view owners totals rows added removed jobs people pages]
  (assoc view :rollup {:owners owners :totals totals} :rows rows
         :added added :removed removed :job-reads jobs :owner-reads people
         :visited (+ jobs people) :pages pages :regrouped? false))

(defn- summarize [database view owners jobs pages]
  (let [spec (get-in view [:plan :rollup])
        totals (reduce (fn [m [person [n sum]]]
                         (if-let [group (group-of database spec person)]
                           (post m group n sum) m)) {} owners)
        rows (into #{} (map (fn [[group pair]] [group (second pair)])) totals)
        old (:rows view)]
    (install view owners totals rows (reduce disj rows old) (reduce disj old rows)
             jobs (count owners) pages)))

(defn build [database view]
  ;; Each visible reference appears once. Empty pages of retractions still advance.
  (let [spec (get-in view [:plan :rollup])
        step (fn [m fact]
               (let [[job _ owner] fact]
                 (if-let [pair (contribution database spec job owner)]
                   (post m owner 1 (second pair)) m)))]
    (loop [cursor nil owners {} seen 0 pages 0]
      (let [page (db/attribute-page database (:owner spec) cursor 128)
            facts (:datoms page) next (reduce step owners facts)
            visited (+ seen (count facts))]
        (if (:more? page)
          (recur (:after-eid page) next visited (inc pages))
          (assoc (summarize database view next visited (inc pages))
                 :seeds 0 :entity-seeds 0))))))

(defn- edit-jobs [database spec jobs sign state]
  (reduce (fn [acc job]
            (let [[owners changed] acc owner (db/attr-value database job (:owner spec))]
              (if-let [pair (contribution database spec job owner)]
                [(post owners owner sign (* sign (second pair))) (conj changed owner)]
                acc))) state jobs))

(defn- update-owners [before after spec jobs owners people]
  (edit-jobs after spec jobs 1 (edit-jobs before spec jobs -1 [owners people])))

(defn regroup [view before after seeds]
  ;; Only label coverage expired. Owners without labels also have subtotals.
  (let [spec (get-in view [:plan :rollup])
        jobs (into #{} (keep #(get % (:job spec))) seeds)
        [owners _] (update-owners before after spec jobs (get-in view [:rollup :owners]) #{})]
    (assoc (summarize after view owners (* 2 (count jobs)) 0)
           :regrouped? true :seeds (count seeds) :entity-seeds (count seeds))))

(defn- edit-groups [database spec owners people sign state]
  (reduce (fn [acc person]
            (let [[totals changed] acc pair (get owners person)]
              (if-let [group (when pair (group-of database spec person))]
                [(post totals group (* sign (first pair)) (* sign (second pair))) (conj changed group)]
                acc))) state people))

(defn- row [totals group]
  (when-let [pair (get totals group)] [group (second pair)]))

(defn advance [view before after facts seeds]
  (let [spec (get-in view [:plan :rollup])
        attrs (get-in view [:plan :attrs])
        role (fn [a] (if (= a (:label spec)) (:person spec) (:job spec)))
        touched (into seeds (keep (fn [fact] (let [[e a] fact] (when (contains? attrs a) {(role a) e})))) facts)
        jobs (into #{} (keep #(get % (:job spec))) touched)
        people (into #{} (keep #(get % (:person spec))) touched)
        {:keys [owners totals]} (:rollup view)
        ;; Replace both job contributions before moving any owner. A job
        ;; and its owner may move in the same transaction or missed interval.
        [next changed] (update-owners before after spec jobs owners people)
        lost (edit-groups before spec owners changed -1 [totals #{}])
        [fresh groups] (edit-groups after spec next changed 1 lost)
        [rows added removed]
        (reduce (fn [acc g]
                  (let [[rows plus minus] acc a (row totals g) b (row fresh g)]
                    (if (= a b) acc
                      [(cond-> rows a (disj a) b (conj b))
                       (if b (conj plus b) plus) (if a (conj minus a) minus)])))
                [(:rows view) #{} #{}] groups)]
    (assoc (install view next fresh rows added removed (* 2 (count jobs)) (* 2 (count changed)) 0)
           :seeds (count touched) :entity-seeds (count seeds))))
