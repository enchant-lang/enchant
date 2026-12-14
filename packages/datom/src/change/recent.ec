(ns datom.change.recent
  "Optional bounded hints for recovering missed changes to indexed longs.
   Each slot identifies touched entities. Only AVET supplies signed facts."
  (:require [datom.index.derived :as derived] [datom.index :as idx]
            [datom.schema :as schema] [datom.store :as store]))

(def ^:private capacity 32)

(defn- slot [a t] [:datom.recent/v1 a (mod t capacity)])

(defn- tracked? [sch a]
  (and (true? (:live/track (get sch a)))
       (= :db.type/long (schema/value-type sch a)) (schema/indexed? sch a)))

(defn record-ops [sch pairs marks a tx]
  ;; Allow one metadata pair. A missing link deliberately forces a scan.
  (let [prior (get marks a)]
    (when (and prior (<= (count pairs) (inc capacity)) (tracked? sch a))
      (let [ids (into [] (keep (fn [[e attr]] (when (= attr a) e))) (keys pairs))]
        (when (<= (count ids) capacity)
          (derived/put-ops (slot a tx) [tx prior ids]))))))

(defn erase-ops [attrs]
  (into [] (mapcat (fn [a] (mapv #(vector :delete (derived/record-key (slot a %)))
                                  (range capacity)))) attrs))

(defn- covered-links [s a basis through]
  ;; Follow attribute commits, never infer coverage from adjacent tx numbers.
  (loop [t through links [] remaining capacity]
    (cond
      (<= t basis) links
      (zero? remaining) nil
      :else
      (let [link (derived/get-record s (slot a t))]
        (when (and (vector? link) (= 3 (count link)))
          (let [[tx prior ids] link]
            (when (and (= t tx) (int? prior) (< 0 prior t)
                       (vector? ids) (<= 1 (count ids) remaining) (every? int? ids))
              (recur prior (conj links link) (- remaining (count ids))))))))))

(defn- point-keys [a v links]
  ;; Avoid encoding up to 64 unused keys when an older link has expired.
  (reduce (fn [ks [t _ ids]]
            (into ks (mapcat (fn [e] [(idx/key-for :avet [e a v t true])
                                      (idx/key-for :avet [e a v t false])])) ids))
          [] links))

(defn recover
  "Return [new-count matching-facts requested-keys] or nil for a full scan.
   Requires a retained history and the same source as the original count."
  [s sch a v basis through old]
  (when (tracked? sch a)
    (when-let [links (covered-links s a basis through)]
      (let [ks (point-keys a v links)
            facts (or (when (satisfies? store/PointBatch s) (store/-get-many s ks))
                      (mapv #(store/-get s %) ks))]
        (when (= (count ks) (count facts))
          (let [[n seen] (transduce (filter some?)
                           (completing (fn [[n seen] d]
                                         [(if (idx/-op d) (inc n) (dec n)) (inc seen)]))
                           [old 0] facts)]
            [n seen (count ks)]))))))
