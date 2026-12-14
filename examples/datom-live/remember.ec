(ns example.remember
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]
            [datom.replica.routing :as route] [datom.replica.attributes :as a]
            [datom.replica.repair :as repair]))

;; The reader makes no writes of its own. The two offices record
;; independent hours, so their first local positions mean different things.
(def root (store/fresh-path ".remember"))
(defn open [name] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) route/schema))
(def policy (a/causal-plan "shift" {:hours :counter}))
(def east (open "east"))
(def west (open "west"))
(defn session [out source name epoch]
  (let [node (assoc (route/local source policy name name) :repair-source [name 1])]
    (route/client out policy "reader" (fn [] {:epoch epoch :nodes [node]}) 1)))
(defn hours [reader]
  (:value (a/inspect (:db (route/read! reader [])) policy "task" :hours)))

(try
  (a/accept! east policy (a/prepare (d/db east) policy "e" [["task" :hours :add 3]]))
  (a/accept! west policy (a/prepare (d/db west) policy "w" [["task" :hours :add 1]]))
  (let [out (open "out") reader (session out east "east" 1)]
    (try
      (route/track-reads! reader)
      (assert (= 3 (hours reader)))
      (println "East showed 3 hours. Closing the session store.")
      (finally (d/close! out))))
  ;; Reopen without passing the last read or enabling tracking again.
  (let [out (open "out") reader (session out west "west" 2)
        serve (repair/serve east policy "east" 1)]
    (try
      (assert (= :unavailable (try (hours reader) (catch e (:kind (ex-data e))))))
      (println "West has only its own hour. The reopened session refuses this answer.")
      (repair/round! west policy (fn [_ _] serve) "east" 1 8 8192)
      (assert (= 4 (hours reader)))
      (println "West now shows all 4 hours.")
      (finally (d/close! out))))
  (finally
    (d/close! east) (d/close! west)
    (doseq [name ["east" "west" "out"] suffix ["" ".blobs"]]
      (ec.io.fs/rm-rf (str root name suffix)))))
