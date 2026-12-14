(ns ec.core.collections.map)
(defn size [m] (if (map? m) (count m) 0))
(defn has-key? [k m] (and (map? m) (contains? m k)))
(defn lookup [k m] (ec.core/map-get m k))
