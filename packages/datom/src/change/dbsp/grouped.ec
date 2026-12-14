(ns datom.change.dbsp.grouped
  "Private incremental counts for a join between two replicated registers.
   Group by a linked subject's value or count pairs with equal values.
   The destination owns a dedicated local stream per query and source history."
  (:require [datom :as d] [datom.change.current :as current] [datom.replica.attributes :as a]
            [datom.replica.apply :as log] [datom.change.dbsp.join :as join]))

(def schema
  (into log/schema
    [{:db/ident :grouped/key :db/valueType :db.type/string :db/unique :db.unique/identity}
     {:db/ident :grouped/state :db/valueType :db.type/term}]))

(defn- check-registers [policy stream link group]
  (a/check (and (a/label? stream) (not= link group)
                (= :register (get-in policy [:policies link]))
                (= :register (get-in policy [:policies group]))
                (a/valid-plan? policy)) :invalid-join))

(defn plan [policy stream link group]
  (check-registers policy stream link group)
  {:policy policy :stream stream :link link :group group
   :id (a/digest ["grouped.v1" stream (:version policy) link group])})

(defn product-plan
  "Count every visible left/right pair sharing a register value.
   Use stable subject IDs and repair overlapping sources before reading."
  [policy stream left right]
  (check-registers policy stream left right)
  {:policy policy :stream stream :left left :right right :kind :product
   :id (a/digest ["grouped.product.v1" stream (:version policy) left right])})

(defn- product-patches [q batches]
  ;; A page may move many subjects through one value. Retain the two
  ;; net signed counts for that value, with no list of subject pairs.
  (let [step (fn [m [sign [_ attr] value]]
               (let [side (cond (= attr (:left q)) 0 (= attr (:right q)) 1)]
                 (if (nil? side) m
                   (let [pair (update (get m value [0 0]) side + sign)]
                     (if (= pair [0 0]) (dissoc m value) (assoc m value pair))))))]
    (transduce (mapcat :delta) (completing step) {} batches)))

(defn- matches [[l r]]
  (a/check (and (int? l) (int? r) (<= 0 l) (<= 0 r)) :negative-support)
  (a/check (or (zero? r) (<= l (quot 9223372036854775807 r))) :count-overflow)
  (* l r))

(defn valid-plan? [q]
  (= q (if (= :product (:kind q))
         (product-plan (:policy q) (:stream q) (:left q) (:right q))
         (plan (:policy q) (:stream q) (:link q) (:group q)))))

(defn- check-plan [q]
  (a/check (valid-plan? q) :invalid-join))

(defn- key-for [q type k] (a/digest [(:id q) type k]))

(defn- state [db key fallback]
  (get (current/lookup-fields db [:grouped/key key] [:grouped/state]) :grouped/state fallback))

(defn- cursor [db q n]
  (if (zero? n)
    {:high 0 :prefix (get-in q [:policy :version])}
    (let [op (str (:stream q) "/" n)
          entry (:replica/entry (d/entity db [:replica/operation op]))]
      (a/check (and (= "grouped.v1" (:command entry)) (= n (:position entry))
                    (= (:id q) (get-in entry [:input :query]))) :wrong-query)
      (get-in entry [:input :through]))))

(defn- patches [q batches]
  ;; Group before hashing. Each touched person needs one persistent key,
  ;; even when the page reassigns hundreds of tasks to that person.
  (let [emit (fn [m [sign [subject attr] value]]
              (cond
                (= attr (:link q)) (assoc m value (conj (get m value []) [sign]))
                (= attr (:group q)) (assoc m subject (conj (get m subject []) [sign value]))
                :else m))
        ops (reduce (fn [m batch] (reduce emit m (:delta batch))) {} batches)]
    (reduce (fn [m [person changes]] (assoc m (key-for q :join person) changes)) {} ops)))

(defn- write-state [tx key value]
  (conj tx {:db/id (- -1 (count tx)) :grouped/key key :grouped/state value}))

(defn- maintain-product [db q edits]
  (let [step (fn [[tx delta] [label [dl dr]]]
               (let [key (key-for q :total label)
                     [l r :as old] (state db key [0 0])
                     pair [(+ l dl) (+ r dr)]
                     weight (- (matches pair) (matches old))]
                 [(write-state tx key pair)
                  (if (zero? weight) delta (assoc delta label weight))]))
        [tx changes] (reduce step [[] {}] edits)]
    {:tx tx :result {:changes changes :visited (count edits)}}))

(defn- step [state ops delta]
  (let [result (join/group-step state ops delta)]
    (when (map? result) (a/check false (:error result)))
    result))

(defn- maintain [db q edits]
  ;; Difference the two products at the complete page boundary. A group
  ;; move costs one join-key lookup regardless of the number of links.
  (let [[pairs changes]
        (reduce (fn [[tx delta] [key ops]]
                  (let [before (state db key [0 nil])
                        [next changes] (step before ops delta)]
                    [(if (= before next) tx (write-state tx key next)) changes]))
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
   source. Pass the current handoff token for an enrolled stream.
   Optional until is a local source cut from attributes/head. With it,
   :pending counts only edits remaining through that exact prefix."
  ([source destination q limit budget token] (advance! source destination q limit budget token nil))
  ([source destination q limit budget token until]
   (check-plan q)
   (let [stream (:stream q) db (log/committed-db! destination stream 0)
         _ (a/check (= token (:replica/fence (current/lookup-fields db [:replica/stream stream] [:replica/fence]))) :writer-fenced)
         n (log/position db stream) after (cursor db q n)
         page (a/changes! source (:policy q) after limit budget until)
         through (:through page) more (- (get-in page [:head :high]) (:high through))]
     (if (empty? (:batches page))
       {:position n :through after :pending more :visited 0}
       (let [product? (= :product (:kind q))
             edits ((if product? product-patches patches) q (:batches page))
             entry {:stream stream :position (inc n) :id (str (inc n)) :command "grouped.v1"
                    :input {:query (:id q) :after after :through through :edits edits}}
             receipt (log/apply! destination entry
                       (fn [prior _ input]
                         (a/check (= after (cursor prior q n)) :diverged)
                         ((if product? maintain-product maintain) prior q (:edits input))) token)]
         {:position (:position receipt) :through through :pending more
          :visited (get-in receipt [:result :visited])})))))

(defn read!
  "Read selected counts from one synced destination basis. The floor is
   the minimum source position in this local history. Apply disclosure
   separately before sharing private counts or group names."
  [destination q groups floor]
  (check-plan q)
  (a/check (and (int? floor) (<= 0 floor) (vector? groups) (every? string? groups)) :bad-read)
  (let [db (log/committed-db! destination (:stream q) 0)
        n (log/position db (:stream q)) through (cursor db q n)
        read-group (fn [g]
                     (let [key (key-for q :total g)]
                       [g (if (= :product (:kind q))
                            (matches (state db key [0 0])) (state db key 0))]))]
    (a/check (<= floor (:high through)) :behind)
    {:position n :through through
     :counts (into {} (map read-group) groups)}))

(defn candidate!
  "Tag a committed private answer with its query for another worker."
  [destination q groups]
  (assoc (read! destination q groups 0) :query (:id q)))

(defn at-cut?
  "Can this trusted worker answer stand in for a local read at this exact
   source head? A worker's output position is local to its batching.
   This checks coverage only. Verify totals and authority before disclosure."
  [q groups cut answer]
  (check-plan q)
  (let [counts (:counts answer)]
    (and (map? cut) (int? (:high cut)) (<= 0 (:high cut))
         (string? (:prefix cut)) (= 64 (count (:prefix cut)))
         (= (:id q) (:query answer)) (= cut (:through answer))
         (vector? groups) (every? string? groups) (map? counts)
         (= (set groups) (set (keys counts)))
         (every? #(and (int? %) (<= 0 %)) (vals counts)))))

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
