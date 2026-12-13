(ns ec.lang.collections.map)
(defn size [m] (if (map? m) (count m) 0))
(defn has-key? [k m] (and (map? m) (contains? m k)))
(defn lookup [k m] (ec.lang/map-get m k))
