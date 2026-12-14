(ns datom.dbsp.grouped
  "Private incremental counts for a join between two replicated registers.
   A source subject links to a target subject. Group by the target's value.
   The destination owns a dedicated local stream per query and source history."
  (:require [datom :as d] [datom.replica.attributes :as a]
            [datom.replica.apply :as log]))

(def schema
  (into log/schema
    [{:db/ident :grouped/key :db/valueType :db.type/string :db/unique :db.unique/identity}
     {:db/ident :grouped/state :db/valueType :db.type/term}]))

(defn plan [policy stream link group]
  (a/check (and (a/label? stream) (not= link group)
                (= :register (get-in policy [:policies link]))
                (= :register (get-in policy [:policies group]))
                (= policy (a/plan (:scope policy) (:policies policy)))) :invalid-join)
  {:policy policy :stream stream :link link :group group
   :id (a/digest ["grouped.v1" stream (:version policy) link group])})

(defn- check-plan [q]
  (a/check (= q (plan (:policy q) (:stream q) (:link q) (:group q))) :invalid-join))

(defn- key-for [q type k] (a/digest [(:id q) type k]))

(defn- state [db key fallback]
  (get (d/entity db [:grouped/key key]) :grouped/state fallback))

(defn- cursor [db q n]
  (if (zero? n)
    {:high 0 :prefix (get-in q [:policy :version])}
    (let [op (str (:stream q) "/" n)
          entry (:replica/entry (d/entity db [:replica/operation op]))]
      (a/check (and (= "grouped.v1" (:command entry)) (= n (:position entry))
                    (= (:id q) (get-in entry [:input :query]))) :wrong-query)
      (get-in entry [:input :through]))))

(defn- patches [q batches]
  ;; Each signed link contributes to the multiplicity of one join key.
  ;; A conflict retracts the visible register until it has one winner.
  (reduce
    (fn [changes [sign [subject attr] value]]
      (cond
        (= attr (:link q))
          (update changes (key-for q :join value) (fn [ops] (conj (or ops []) [sign])))
        (= attr (:group q))
          (update changes (key-for q :join subject) (fn [ops] (conj (or ops []) [sign value])))
        :else changes))
    {} (mapcat :delta batches)))

(defn- integrate [[n group] [sign value]]
  (a/check (#{-1 1} sign) :invalid-weight)
  (cond
    (nil? value) (do (a/check (<= 0 (+ n sign)) :negative-support) [(+ n sign) group])
    (= sign -1) (do (a/check (= value group) :wrong-retraction) [n nil])
    :else (do (a/check (nil? group) :duplicate-group) [n value])))

(defn- contribute [changes group weight]
  (if (or (nil? group) (zero? weight)) changes
    (let [v (+ weight (get changes group 0))]
      (if (zero? v) (dissoc changes group) (assoc changes group v)))))

(defn- write-state [tx key value]
  (conj tx {:db/id (- -1 (count tx)) :grouped/key key :grouped/state value}))

(defn- step [[n old] ops delta]
  (let [[m new] (reduce integrate [n old] ops)]
    [[m new] (-> delta (contribute old (- n)) (contribute new m))]))

(defn- maintain [db q edits]
  ;; Difference the two products at the complete page boundary. A group
  ;; move costs one join-key lookup regardless of the number of links.
  (let [[pairs changes]
        (reduce (fn [[tx delta] [key ops]]
                  (let [[next changes] (step (state db key [0 nil]) ops delta)]
                    [(write-state tx key next) changes]))
                [[] {}] edits)
        tx (reduce (fn [out [group weight]]
                     (let [key (key-for q :total group)
                           total (+ weight (state db key 0))]
                       (a/check (<= 0 total) :negative-support)
                       (write-state out key total))) pairs changes)]
    {:tx tx :result {:changes changes :visited (count edits)}}))

(defn advance!
  "Consume a bounded local page. Commit counts, cursor and signed output
   together. Use a separate destination for every independently ordered
   source. Pass the current handoff token for an enrolled stream."
  [source destination q limit budget token]
  (check-plan q)
  (let [stream (:stream q) db (log/committed-db! destination stream 0)
        _ (a/check (= token (:replica/fence (d/entity db [:replica/stream stream]))) :writer-fenced)
        n (log/position db stream) after (cursor db q n)
        page (a/changes! source (:policy q) after limit budget)
        through (:through page) more (- (get-in page [:head :high]) (:high through))]
    (if (empty? (:batches page))
      {:position n :through after :pending more :visited 0}
      (let [edits (patches q (:batches page))
            entry {:stream stream :position (inc n) :id (str (inc n)) :command "grouped.v1"
                   :input {:query (:id q) :after after :through through :edits edits}}
            receipt (log/apply! destination entry
                      (fn [prior _ input]
                        (a/check (= after (cursor prior q n)) :diverged)
                        (maintain prior q (:edits input))) token)]
        {:position (:position receipt) :through through :pending more
         :visited (get-in receipt [:result :visited])}))))

(defn read!
  "Read selected counts from one synced destination basis. The floor is
   the minimum source position in this local history. Apply disclosure
   separately before sharing private counts or group names."
  [destination q groups floor]
  (check-plan q)
  (a/check (and (int? floor) (<= 0 floor) (vector? groups) (every? string? groups)) :bad-read)
  (let [db (log/committed-db! destination (:stream q) 0)
        n (log/position db (:stream q)) through (cursor db q n)]
    (a/check (<= floor (:high through)) :behind)
    {:position n :through through
     :counts (into {} (mapv (fn [g] [g (state db (key-for q :total g) 0)]) groups))}))

(defn next-change!
  "Return one committed output or nil. Consumers save the returned
   :cursor with their own result. Repeating an offset replays the same
   signed weights even if the producer has moved on."
  [destination q after]
  (check-plan q)
  (let [stream (:stream q) n (if (nil? after) 0 (:position after))
        db (log/committed-db! destination stream n)
        start (cursor db q n)]
    (when after
      (a/check (= after {:query (:id q) :position n :through start}) :diverged))
    (when (< n (log/position db stream))
      (let [i (inc n) end (cursor db q i)
            op (d/entity db [:replica/operation (str stream "/" i)])
            changes (get-in op [:replica/result :result :changes])]
        (a/check (and (map? changes) (= start (get-in op [:replica/entry :input :after]))) :diverged)
        {:cursor {:query (:id q) :position i :through end} :changes changes}))))

(defn read-after!
  "Read on a replacement host using portable edit IDs, for example a
   routing session's :floor. Both the host's source and its materialized
   query must include the requested edits on the same local prefix."
  [source destination q groups floor]
  (let [answer (read! destination q groups 0)
        p (:policy q)]
    (a/check-cut! (a/snapshot! source p) p (:through answer) floor)
    answer))
