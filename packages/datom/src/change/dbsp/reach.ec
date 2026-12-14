(ns datom.change.dbsp.reach
  "Nonempty transitive paths from live [from to] sets. Refresh only the
   source and its ancestors, including when a cycle or alternate path breaks.")

(defn- link [index [a b] add?]
  (let [neighbors ((if add? conj disj) (get index a #{}) b)]
    (if (empty? neighbors) (dissoc index a) (assoc index a neighbors))))

(defn- walk [edges roots]
  (loop [todo (vec roots) seen #{}]
    (if (empty? todo) seen
      (let [node (peek todo) rest (pop todo)]
        (if (contains? seen node) (recur rest seen)
          (recur (into rest (get edges node #{})) (conj seen node)))))))

(defn advance [state view]
  (when-not (and (= (:previous view) (:basis state))
                 (or (nil? state) (= (:query state) (:query view))))
    (throw (ex-info "Missing edge changes" {:reason :gap})))
  (let [changed (concat (:removed view) (:added view))
        _ (when-not (every? #(= 2 (count %)) changed)
            (throw (ex-info "Expected edge pairs" {})))
        update-links (fn [index direction]
                       (reduce (fn [m pair] (link m (direction pair) true))
                               (reduce (fn [m pair] (link m (direction pair) false))
                                       (or index {}) (:removed view)) (:added view)))
        edges (update-links (:edges state) identity)
        incoming (update-links (:incoming state) (fn [[a b]] [b a]))
        sources (set (map first changed))
        affected (into (walk (:incoming state) sources) (walk incoming sources))]
    (reduce
      (fn [out a]
        (let [old (get-in state [:paths a] #{}) new (walk edges (get edges a #{}))
              pairs (fn [xs] (mapv (fn [b] [a b]) xs))
              gone (pairs (remove #(contains? new %) old))
              found (pairs (remove #(contains? old %) new))]
          (-> out
              (update :paths #(if (seq new) (assoc % a new) (dissoc % a)))
              (update :rows #(into (reduce disj % gone) found))
              (update :added into found) (update :removed into gone))))
      {:paths (or (:paths state) {}) :rows (or (:rows state) #{})
       :query (:query view) :basis (:basis view) :previous (:previous view)
       :added #{} :removed #{} :visited (count affected) :edges edges :incoming incoming}
      affected)))
