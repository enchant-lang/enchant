(ns ecwm.protocol
  "One JSON line per connection. Only the provider interprets action IDs.")

(def version "ecwm.desktop/1")
(def max-frame 4194304)
(def timeout-ms 2000)

(defn snapshot [rev] {:protocol version :op "snapshot" :rev rev})
(defn action [rev id] {:protocol version :op "action" :rev rev :action id})

(defn- controls? [xs]
  (and (vector? xs) (every? #(and (map? %) (string? (get % "action"))
                                  (string? (get % "label"))) xs)))

(defn- row? [r]
  (and (map? r)
       (every? #(or (nil? (get r %)) (string? (get r %)))
               ["label" "title" "age" "sub" "who" "hint" "action"])
       (case (get r "k")
         "hdr" (string? (get r "label"))
         "item" (and (string? (get r "title")) (string? (get r "action")))
         "fold" (and (string? (get r "label")) (string? (get r "action")))
         false)))

(defn decode [line rev]
  (try
    (let [m (ec.data.json/decode line)]
      (when (and (= version (get m "protocol")) (true? (get m "ok"))
                 (string? (get m "rev"))
                 (if (get m "same")
                   (= rev (get m "rev"))
                   (and (controls? (get m "nav" [])) (controls? (get m "controls" []))
                        (vector? (get m "rows")) (every? row? (get m "rows")))))
        m))
    (catch _ nil)))
