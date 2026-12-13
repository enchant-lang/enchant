(ns datom.dbsp.join)

(defn- replace-left [fk st lid row]
  (let [old (get-in st [:l-map lid])
        k (get old fk)
        remaining (when old (dissoc (get-in st [:l-by-k k]) lid))
        idx (cond (nil? old) (:l-by-k st)
                  (seq remaining) (assoc (:l-by-k st) k remaining)
                  :else (dissoc (:l-by-k st) k))]
    (if row
      (let [next-k (get row fk)]
        (assoc st :l-map (assoc (:l-map st) lid row)
                  :l-by-k (assoc idx next-k (assoc (get idx next-k {}) lid true))))
      (assoc st :l-map (dissoc (:l-map st) lid) :l-by-k idx))))

(defn join-step
  "Pure keyed inner join tick. Left changes by entity ID, right changes by
   unique join key. A nil row retracts. Represent a right key move as delete
   plus insert. Return signed differences against the previous complete tick."
  [jn before left right]
  (let [indexed (reduce (fn [s [lid row]] (replace-left (:left-fk jn) s lid row))
                        before left)
        next-r (reduce (fn [m [k row]]
                         (if row (assoc m k row) (dissoc m k)))
                       (:r-by-k before) right)
        affected (reduce (fn [ids k] (into ids (keys (get-in indexed [:l-by-k k] {}))))
                         (set (keys left)) (keys right))
        [joined delta]
        (reduce (fn [[out changes] lid]
                  (let [l (get-in indexed [:l-map lid])
                        r (when l (get next-r (get l (:left-fk jn))))
                        old (get out lid)
                        pair (when r [l r])]
                    (if (= old pair) [out changes]
                      [(if pair (assoc out lid pair) (dissoc out lid))
                       (let [removed (if old (conj changes [-1 old]) changes)]
                         (if pair (conj removed [1 pair]) removed))])))
                [(:joined before) []] affected)]
    {:state (assoc indexed :r-by-k next-r :joined joined)
     :delta delta :visited (count affected)}))

(defn replica
  "Bootstrap a private derived view from a trusted snapshot of both inputs.
   The caller owns the lineage and must authenticate every subsequent batch."
  [lineage position fk left right]
  (let [initial {:l-map {} :r-by-k {} :l-by-k {} :joined {}}
        result (join-step {:left-fk fk} initial left right)]
    (assoc result :lineage lineage :position position :left-fk fk)))

(defn advance
  "Accept the next ordered batch on one lineage. Retransmission of the last
   identical batch emits nothing. A gap or fork requires recovery."
  [view batch]
  (let [p (:position view) n (:position batch)]
    (cond
      (not= (:lineage view) (:lineage batch)) {:error :wrong-lineage}
      (and (= p n) (= (:last-batch view) batch)) (assoc view :delta [] :visited 0)
      (not= (inc p) n) {:error :position-mismatch}
      (not (and (map? (:left batch)) (map? (:right batch)))) {:error :invalid-batch}
      :else
      (assoc (join-step view (:state view) (:left batch) (:right batch))
             :lineage (:lineage view) :position n :last-batch batch :left-fk (:left-fk view)))))

(defn changes [old new]
  (reduce (fn [m id]
            (if (= (get old id) (get new id)) m (assoc m id (get new id))))
          {} (into (set (keys old)) (keys new))))
