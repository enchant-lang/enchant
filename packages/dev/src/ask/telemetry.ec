(ns ^:native dev.ask.telemetry
  "Persistent cross-session discoverability telemetry for `dev.ask` & `enchant_ask`.
   Tracks query counts, mode distribution, low-confidence rate, and recent missed
   queries in `.enchant-cache/ask-telemetry.edn` so real agent gaps can be harvested
   into `tests/ec/code/discoverability_eval.ec`."
  (:require [ec.data.json :as json]))

(def ^:private default-path ".enchant-cache/ask-telemetry.json")

(defn- empty-state []
  {:queries 0 :low_confidence 0 :zero_hits 0 :by_mode {} :recent_low_conf []})

(defn load-state
  "Load persisted ask telemetry from disk (returns empty state if absent)."
  ([] (load-state default-path))
  ([path]
   (if (ec.io.files/exists? path)
     (try
       (let [m (json/decode (ec.io.files/read path))]
         {:queries         (or (get m "queries") 0)
          :low_confidence  (or (get m "low_confidence") 0)
          :zero_hits       (or (get m "zero_hits") 0)
          :by_mode         (or (get m "by_mode") {})
          :recent_low_conf (vec (or (get m "recent_low_conf") []))})
       (catch _ (empty-state)))
     (empty-state))))

(defn save-state!
  "Persist telemetry state atomically (best-effort; never fails a query)."
  ([st] (save-state! default-path st))
  ([path st]
   (try
     (ec.io.files/write path (json/encode st))
     (catch _ nil))))

(defn new-tracker
  "Create a telemetry atom seeded from persisted disk state."
  ([] (new-tracker default-path))
  ([path] {:path path :atom (atom (load-state path))}))

(defn record!
  "Record one ask invocation (updates in-memory atom and persists to disk)."
  [tracker mode query low-conf? zero-hits?]
  (when tracker
    (let [st (swap! (:atom tracker)
                    (fn [m]
                      (cond-> (-> m
                                  (update :queries inc)
                                  (update :low_confidence #(if low-conf? (inc %) %))
                                  (update :zero_hits #(if zero-hits? (inc %) %))
                                  (update-in [:by_mode mode] (fnil inc 0)))
                        (and low-conf? (string? query) (seq query))
                        (update :recent_low_conf
                                (fn [xs]
                                  (let [xs' (conj (vec xs) query)]
                                    (if (> (count xs') 25)
                                      (subvec xs' (- (count xs') 25))
                                      xs')))))))]
      (save-state! (:path tracker) st)
      st)))

(defn snapshot
  "Return the current telemetry snapshot map."
  [tracker]
  (when tracker @(:atom tracker)))
