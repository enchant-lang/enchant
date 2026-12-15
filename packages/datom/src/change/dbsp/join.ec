(ns datom.change.dbsp.join)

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

(defn- apply-group-change [state op]
  (cond
    (map? state) state
    (not (vector? op)) {:error :invalid-group}
    :else
    (let [[n group] state [sign value] op]
      (cond
        (not (or (= sign 1) (= sign -1))) {:error :invalid-weight}
        (= (count op) 1) (if (< (+ n sign) 0) {:error :negative-support}
                            [(+ n sign) group])
        (or (not= (count op) 2) (nil? value)) {:error :invalid-group}
        (= sign -1) (if (= value group) [n nil] {:error :wrong-retraction})
        (nil? group) [n value]
        :else {:error :duplicate-group}))))

(defn- contribute [changes group weight]
  (if (or (nil? group) (= 0 weight)) changes
    (let [v (+ weight (get changes group 0))]
      (if (= 0 v) (dissoc changes group) (assoc changes group v)))))

(defn group-step
  "Count a join at one key without enumerating its left rows.
   [sign] changes link count and [sign group] changes the right value.
   Return [next-state signed-counts] or an error for an inconsistent edit."
  [state ops delta]
  (if (and (vector? state) (= 2 (count state)) (int? (first state))
           (<= 0 (first state)) (vector? ops) (map? delta))
    (let [[n old] state result (reduce apply-group-change state ops)]
      (if (map? result) result
        (let [[m new] result]
          [result (contribute (contribute delta old (- 0 n)) new m)])))
    {:error :invalid-state}))

(defn- move-side [before changes]
  (let [bag (reduce (fn [m [v delta]]
                      (let [n (+ (get m v 0) delta)]
                        (if (= n 0) (dissoc m v) (assoc m v n))))
                    (into {} before) changes)]
    (mapv (fn [[v n]] [v n]) bag)))

(defn move-counts
  "Apply one host-prepared numeric join checkpoint and signed batch.
   This pure kernel runs in browser WASM. The host verifies the reply."
  [[token rows]]
  [token
   (mapv (fn [[k left right dl dr]]
           (let [l (move-side left dl) r (move-side right dr)
                 weight (fn [bag] (reduce (fn [n pair] (+ n (second pair))) 0 bag))]
             [k l r (* (weight l) (weight r))]))
         rows)])
