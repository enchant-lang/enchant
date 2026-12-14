(ns example.switch-cost
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.generation :as route] [datom.replica.ballot :as ballot]))

;; Six consecutive local switches with a fixed one-output history.
;; Exclude enrollment, catch-up and checks from the three timer intervals.
(def root (store/fresh-path ".cost"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def policy (a/causal-plan "desk" {:owner :register :status :register}))
(def query (g/plan policy "availability" :owner :status))
(def feed (sub/plan query "counts" ["busy" "free"]))

(defn now [] (ec.core.time/monotonic-time :microsecond))
(defn switch! [src view directory stores i]
  (let [prior (route/status! directory feed)
        old (get stores (get-in prior [:active :name]))
        name (str "store-" i)
        fresh (get stores name)
        shadow (log/handoff! fresh "counts" 0 nil name)
        cursor (sub/accept-page! fresh shadow feed (sub/page! old feed 0 1))
        t (now)
        intent (route/prepare! directory feed prior stores name shadow src view [] nil)
        u (now)
        decision (route/recover! directory feed stores intent)
        v (now)
        replay (route/recover! directory feed stores prior)
        w (now)]
    (assert (= decision replay))
    (assert (= name (get-in decision [:active :name])))
    (assert (= cursor (:floor decision)))
    (assert (= (+ 3 (* 2 i)) (:revision decision)))
    (assert (= :writer-fenced (try (sub/mirror-cursor! old (get-in prior [:active :token]) feed)
                                   (catch e (:kind (ex-data e))))))
    [(- u t) (- v u) (- w v)]))

(let [src (open "source" a/schema) view (open "view" g/schema)
      quorum (= "1" (ec.sys/env "DATOM_QUORUM"))
      members ["v1" "v2" "v3"]
      group (ballot/group "cost" members)
      paths (if quorum members ["routes"])
      disks (mapv #(open % (if quorum ballot/schema route/schema)) paths)
      by-name (zipmap paths disks)
      directory (if quorum
                  (ballot/directory group
                    (mapv (fn [name]
                            (let [c (get by-name name)]
                              (ballot/enroll! c group name)
                              (ballot/local c name))) members))
                  (first disks))
      first-out (open "origin" sub/schema)
      writer (log/handoff! first-out "counts" 0 nil "old")
      names (mapv #(str "store-" %) (range 6))
      stores (assoc (zipmap names (mapv #(open % sub/schema) names)) "origin" first-out)]
  (try
    (a/accept! src policy (a/prepare (d/db src) policy "visit" [["v" :owner :put "Ada"] ["Ada" :status :put "free"]]))
    (g/advance! src view query 8 16384 nil)
    (sub/advance! first-out writer feed src view [] nil)
    (let [start (route/start! directory feed "origin" first-out writer)
          timings (mapv #(switch! src view directory stores %) (range 6))
          last-route (route/recover! directory feed {"store-5" (get stores "store-5")} start)]
      (assert (= 13 (:revision last-route)))
      (println (if quorum "Two of three local voters." "One local directory."))
      (println "Microseconds per switch. Columns are prepare, finish and retry.")
      (doseq [row timings] (println row)))
    (finally
      (doseq [c (into (into [src view] disks) (vals stores))] (d/close! c))
      (doseq [name (into (into names paths) ["source" "view" "origin"]) ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name ext))))))
