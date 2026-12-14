(ns datom.change.dbsp.publication
  "Quorum-published private count changes. Each decision holds one
   importable row. Workers append only after a majority accepts it.
   Use a dedicated voter stream and a fenced output cache per worker."
  (:require [datom.change.dbsp.subscription :as sub] [datom.change.dbsp.totals :as totals]
            [datom.replica.attributes :as a] [datom.replica.ballot :as ballot]))

(defn- cursor [directory plan state]
  (if (nil? state)
    {:position 0 :prefix (:id plan)}
    (let [page (:page state) i (:revision state)]
      (a/check (and (= :counts.v1 (:publication state))
                    (= (:ballot/group directory) (:group state))
                    (= (:id plan) (:subscription page))
                    (= i (inc (:after page))) (= 1 (count (:rows page))))
               :wrong-subscription)
      {:position i :prefix (get-in page [:rows 0 3])})))

(defn- at! [directory plan i]
  (let [state (ballot/chosen! directory (:stream plan) i)]
    (a/check state :unconfirmed)
    (cursor directory plan state)
    state))

(defn- snapshot [state]
  (let [page (:page state)]
    {:subscription (:subscription page) :position (:revision state)
     :parent (:parent page) :row (first (:rows page))}))

(defn- read! [directory plan out token after limit]
  (let [tip (sub/mirror-cursor! out token plan) n (:position tip)
        state (when (pos? n) (at! directory plan n))]
    (a/check (= tip (cursor directory plan state)) :diverged)
    [state (sub/confirmed-changes! out plan after tip limit)]))

(defn seed!
  "Seed a fresh state cache from the latest majority decision. Replace
   consumer totals and cursor together. Never skip required events."
  [directory plan out token limit]
  (let [state (ballot/latest! directory (:stream plan) nil)
        _ (a/check state :unconfirmed)
        tip (cursor directory plan state)
        row (snapshot state)]
    (sub/seed! out token plan tip row limit)
    (sub/replacement plan tip row)))

(defn changes!
  "Read a bounded private prefix through the locally applied decision.
   Check disclosure separately. This can lag newer decisions."
  [directory plan out token after limit]
  (second (read! directory plan out token after limit)))

(defn- edits [rows]
  ;; A count can reach 6.4 billion. Pack each signed difference into
  ;; small lanes so the CPU can still process it when Vulkan cannot.
  (reduce
    (fn [acc {:keys [cursor changes]}]
      (reduce
        (fn [v [k amount]]
          (a/check (and (int? amount) (<= -6400000000 amount 6400000000)) :invalid-row)
          (loop [xs v n amount]
            (if (zero? n) xs
              (let [part (max -2147483647 (min 2147483647 n))]
                (recur (conj xs [(:position cursor) k part]) (- n part))))))
        acc changes))
    [] rows))

(defn materialize!
  "Apply up to limit private changes on a trusted CPU or GPU. Pass nil
   at zero, or a prior result or seed! replacement. Verify the complete
   result against the chosen end row. Caller still controls disclosure."
  [directory plan out token prior limit target]
  (a/check (contains? #{:cpu :gpu :auto} target) :invalid-target)
  (let [start (:cursor prior)
        groups (:groups plan)
        base (totals/start groups)
        initial (if (nil? prior)
                  base
                  (let [snapshot (sub/snapshot! out plan (:position start))
                        trusted (sub/replacement plan start snapshot)]
                    (a/check (= (:counts trusted) (:counts prior)) :diverged)
                    (assoc base :totals (mapv (:counts trusted) groups))))
        [head rows] (read! directory plan out token start limit)]
    (if (empty? rows)
      (when prior (select-keys prior [:cursor :counts]))
      (let [end (:cursor (peek rows))
            state (if (= (:revision head) (:position end)) head (at! directory plan (:position end)))
            expected (sub/replacement plan end (snapshot state))
            work (totals/split initial
                   {:query (:id plan) :view [(:ballot/group directory) (:stream plan)]
                    :basis (:position end) :added (edits rows) :removed []} 1)
            result (totals/execute work target)]
        (a/check (= (:counts expected) (totals/values result)) :incorrect-result)
        (assoc expected :target (:target result))))))

(defn follow!
  "Replay at most limit chosen rows through a sampled head. Each
   group of up to eight outputs commits atomically. Retry from the local cursor."
  [directory plan out token limit]
  (let [tip (sub/mirror-cursor! out token plan)
        {:keys [head entries]} (ballot/history! directory (:stream plan) (:position tip) limit)
        target (cursor directory plan head)
        end (reduce (fn [prior batch]
                      (let [pages (mapv (fn [state offset]
                                          (let [next (cursor directory plan state)]
                                            (a/check (= (:position next) (+ (:position prior) 1 offset))
                                                     :directory-regressed)
                                            (:page state))) batch (range (count batch)))]
                        (sub/accept-chosen! out token plan (:position prior) pages)))
                    tip (partition-all 8 entries))]
    (when (= (:position end) (:position target)) (a/check (= end target) :diverged))
    {:cursor end :pending (- (:position target) (:position end))}))

(defn publish!
  "Propose the next private count output. On :not-caught-up or
   :route-changed follow the chosen history and recompute. After any
   unknown outcome use follow! before publishing again."
  [directory plan out token source view floor via]
  (let [build (fn [prior]
                (let [tip (cursor directory plan prior)]
                  (when-let [page (sub/proposal! out token plan tip source view floor via)]
                    (let [state {:publication :counts.v1 :group (:ballot/group directory)
                                 :revision (inc (:position tip)) :page page}]
                      (a/check (<= (ec.data.bytes/size (ec.data.bytes/term-encode state)) 8192)
                               :output-too-large)
                      state))))
        [prior decision] (ballot/advance! directory (:stream plan) build)]
    (if decision
      (sub/accept-page! out token plan (:page decision))
      (cursor directory plan prior))))
