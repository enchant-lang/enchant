(ns example.remember
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.routing :as route] [datom.replica.attributes :as a]
            [datom.replica.repair :as repair] [datom.replica.audit :as audit]))

;; The reader makes no writes of its own. The two offices record
;; independent hours, so their first local positions mean different things.
(def root (store/fresh-path ".remember"))
(defn open [name] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) route/schema))
(def policy (a/causal-plan "shift" {:hours :counter}))
(defn with-store [name f]
  (let [c (open name)]
    (try (f c) (finally (d/close! c)))))
(defn session [out source name epoch]
  (let [node (assoc (route/local source policy name name) :repair-source [name 1])]
    (route/client out policy "reader" (fn [] {:epoch epoch :nodes [node]}) 1)))
(defn hours [reader]
  (:value (a/inspect (:db (route/read! reader [])) policy "task" :hours)))

(defn unavailable? [reader]
  (= :unavailable (try (hours reader) (catch e (:kind (ex-data e))))))

(try
  (with-store "west"
    (fn [west]
      (with-store "east"
        (fn [east]
          (a/accept! east policy (a/prepare (d/db east) policy "e" [["task" :hours :add 3]]))
          (a/accept! west policy (a/prepare (d/db west) policy "w" [["task" :hours :add 1]]))
          (with-store "out"
            (fn [out]
              (let [reader (session out east "east" 1)]
                (route/track-reads! reader)
                (assert (= 3 (hours reader)))
                (println "East showed 3 hours. Closing the session store."))))
          (with-store "out"
            (fn [out]
              (assert (unavailable? (session out west "west" 2)))
              (println "West has only its own hour. The reopened session refuses this answer.")))
          (let [serve (repair/serve east policy "east" 1)]
            (repair/round! west policy (fn [_ _] serve) "east" 1 8 8192))
          (assert (= 4 (:value (a/inspect (a/snapshot! west policy) policy "task" :hours))))
          (println "West now shows all 4 hours. Taking East offline.")))
      ;; The reader has not yet seen West's result. Its saved observation
      ;; still names East. West has proof from repair, but a new copy does not.
      (with-store "new"
        (fn [replacement]
          (let [db (a/snapshot! west policy) cut (a/head db policy)]
            (audit/compact-copy! db policy cut replacement)
            (with-store "out"
              (fn [out]
                (let [reader (session out replacement "new" 3)]
                  (assert (unavailable? reader))
                  (repair/carry-coverage! db policy cut (:observation (route/status reader)) replacement)
                  (println "Transferred proof of the earlier read. Closing West.")))))))))
  (with-store "new"
    (fn [replacement]
      (with-store "out"
        (fn [out]
          (let [reader (session out replacement "new" 3)]
            (assert (= 4 (hours reader)))
            (println "The replacement serves all 4 hours with both old replicas offline."))))))
  (finally
    (doseq [name ["east" "west" "out" "new"] suffix ["" ".blobs"]]
      (ec.io.files/rm-rf (str root name suffix)))))
