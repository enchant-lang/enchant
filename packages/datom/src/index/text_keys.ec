(ns datom.index.text-keys
  (:require [datom.index :as index] [datom.codec :as codec]))
(declare cached-ops)
(def prefix (ec.data.bytes/from-iolist (to-list [0 120])))
(defn payload [d opts]
  (if (:compact? opts) [(get d 0) :p "" (get d 3) (get d 4)] d))
(defn- floor-ops [ds opts]
  (mapv (fn [d] [:put (ec.data.bytes/from-iolist (list prefix (index/key-for :avet d))) (payload d opts)]) ds))
(defn- chunk-ops [ds opts]
  (if (:force-floor? opts) (floor-ops ds opts) (cached-ops ds opts)))
(defn ops [datoms opts]
  (let [n (min 256 (max 1 (or (:chunk-size opts) 256)))]
    (loop [remaining (seq datoms) out []]
      (if (empty? remaining) out
        (recur (drop n remaining) (into out (chunk-ops (into [] (take n remaining)) opts)))))))
(defn cached-ops
  ([datoms] (cached-ops datoms {}))
  ([datoms opts]
    (let [yes (codec/encode-value true) no (codec/encode-value false)]
      (:ops
        (reduce (fn [acc d]
                  (let [[e a term tx added] d k [a term]
                        p (or (get (:prefixes acc) k) (ec.data.bytes/from-iolist (list prefix (index/key-prefix :avet a term))))
                        eb (or (get (:entities acc) e) (codec/encode-value e))
                        tb (or (get (:transactions acc) tx) (codec/encode-value tx))]
                    {:prefixes (assoc (:prefixes acc) k p)
                     :entities (assoc (:entities acc) e eb)
                     :transactions (assoc (:transactions acc) tx tb)
                     :ops (conj (:ops acc) [:put (ec.data.bytes/from-iolist (list p eb tb (if added yes no))) (payload d opts)])}))
                {:prefixes {} :entities {} :transactions {} :ops []} datoms)))))
