(ns bench.runtime-integration.common (:require [bl.json :as json]))
(defn measure [f]
 (let [t (ec.core.time/monotonic-time :microsecond)
       r (elem (ec.system/statistics :reductions) 0)
       value (f)]
  {:us (- (ec.core.time/monotonic-time :microsecond) t)
   :reductions (- (elem (ec.system/statistics :reductions) 0) r) :value value}))
(defn emit [area data] (println (str "RUNTIME_JSON " (json/encode {:area area :data data}))))
(def schedule [:baseline :candidate :candidate :baseline :baseline :candidate :candidate :baseline])
(defn need [label ok] (when-not ok (throw (ex-info label {}))) :ok)
