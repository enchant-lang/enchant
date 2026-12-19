(ns remarkable.main
  "Enchant Paper — Unified Launcher for reMarkable Tablets & Companion Atelier.

   Usage:
     ./bin/ec run apps/remarkable/src/remarkable/main.ec -- --target web --port 8788
     ./bin/ec run apps/remarkable/src/remarkable/main.ec -- --target gui
     ./bin/ec run apps/remarkable/src/remarkable/main.ec -- --target tui
     ./bin/ec run apps/remarkable/src/remarkable/main.ec -- --target tablet
     ./bin/ec run apps/remarkable/src/remarkable/main.ec -- --target emulate --port 8080"
  (:require [remarkable.app :as tablet-app]
            [remarkable.atelier :as atelier]
            [ui.render.session :as live]))

(defn- find-flag [argv flag]
  (loop [i 0]
    (when (< i (dec (count argv)))
      (if (= (nth argv i) flag)
        (nth argv (inc i))
        (recur (inc i))))))

(defn main [argv]
  (let [args (vec (or argv []))
        target (keyword (or (find-flag args "--target") "web"))
        port (when-let [p (find-flag args "--port")] (parse-long p))
        host (find-flag args "--host")
        data-dir (find-flag args "--data-dir")
        opts (cond-> {:target target}
               port     (assoc :port port)
               host     (assoc :host host)
               data-dir (assoc :data-dir data-dir))]
    (case target
      :tablet  (tablet-app/run-tablet! opts)
      :emulate (do (ec.sys/set-env! "EC_RM_HEADLESS" "1")
                   (ec.sys/set-env! "EC_RM_COLOR" "1")
                   (tablet-app/run-tablet! (merge {:port 8080} opts)))
      (atelier/start! opts))))

(when (and (not (some? (live/current-session)))
           (some #(= % "--target") (or (ec.sys/argv) [])))
  (main (ec.sys/argv)))
