(ns gaming.examples.sunforge-valley
  "Launch SUNFORGE VALLEY — Pure-Enchant HD-2D Hand-Painted Normal-Mapped Vertical Slice.

   Usage:
     ./bin/ec run packages/gaming/examples/sunforge_valley.ec -- --host 0.0.0.0 --port 4088"
  (:require [gaming.hd2d.web :as hd2d-web]))

(defn- parse-args [args]
  (loop [xs args opts {:host "0.0.0.0" :port 4088 :preset :showcase :block? true}]
    (if (empty? xs)
      opts
      (let [[k v & more] xs]
        (case k
          "--host"   (recur more (assoc opts :host v))
          "--port"   (recur more (assoc opts :port (parse-long v)))
          "--preset" (recur more (assoc opts :preset (keyword v)))
          (recur (rest xs) opts))))))

(hd2d-web/serve! (parse-args *command-line-args*))
