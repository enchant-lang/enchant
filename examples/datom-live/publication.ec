(ns example.publication
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.publication :as pub] [datom.replica.ballot :as ballot]))

;; Simulate a crash after a majority accepts output 1, before any
;; local output cache gets it. The second worker needs no handoff.
(def phase (ec.sys/env "DATOM_PUBLICATION_PHASE"))
(def root (if phase (str (ec.sys/env "RELAY_DIR") "/pub-") (store/fresh-path ".pub")))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def policy (a/causal-plan "desk" {:owner :register :status :register}))
(def query (g/plan policy "availability" :owner :status))
(def feed (sub/plan query "counts" ["busy" "free"]))


(def members ["old" "new" "witness"])
(def group (if (= "1" (ec.sys/env "DATOM_WINDOWED"))
             (ballot/window-group "publication" members 1)
             (ballot/group "publication" members)))
(defn witness! []
  (let [c (open "witness" ballot/schema)
        [status listener] (ec.io.net/listen-unix (str root "voter.sock") :line)]
    (assert (= :ok status))
    (ballot/enroll! c group "witness")
    (ec.io.files/write (str root "id") (ballot/endpoint group "witness" "counts"))
    (loop [] (ballot/serve! c group "witness" "counts" listener) (recur))))

(defn interrupt! [& _]
  (when phase
    (ec.io.files/write (str root "cut") "chosen")
    (ec.system.process/sleep 60000))
  (throw (ex-info "Publisher stopped" {:kind :interrupted})))

(defn run! [name]
  (let [v (open (str name "-vote") ballot/schema)
        other (when-not phase (open "witness" ballot/schema))
        src (open (str name "-events") a/schema)
        view (open (str name "-view") g/schema)
        out (open (str name "-out") sub/schema)]
    (try
      (ballot/enroll! v group name)
      (when (and other (= "old" name)) (ballot/enroll! other group "witness"))
      (let [peer (if other (ballot/local other "witness")
                     (ballot/remote group "witness" "counts" (str root "peer.sock")))
            dir (ballot/directory group [(ballot/local v name) peer])
            token (log/handoff! out "counts" 0 nil name)
            edit! (fn [id ops]
                    (a/accept! src policy (a/prepare (d/db src) policy id ops))
                    (g/advance! src view query 8 16384 nil))
            publish! #(pub/publish! dir feed out token src view [] nil)]
        ;; Independent replicas have ingested the same mock event.
        (edit! "one" [["v" :owner :put "Ada"] ["Ada" :status :put "free"]])
        (if (= name "old")
          (do
            (with-redefs [sub/accept-page! interrupt!]
              (assert (= :interrupted (try (publish!) (catch e (:kind (ex-data e)))))))
            (assert (zero? (:position (sub/mirror-cursor! out token feed))))
            (println "The first worker stopped before writing its local output."))
          (let [recovered (pub/follow! dir feed out token 1)]
            (assert (= 1 (get-in recovered [:cursor :position])))
            (edit! "two" [["Ada" :status :put "busy"]])
            (let [end (publish!)
                  rows (pub/changes! dir feed out token nil 2)]
              (assert (= 2 (:position end)))
              (assert (= end (publish!)))
              (assert (= [{"free" 1} {"free" -1 "busy" 1}] (mapv :changes rows)))
              (println "Recovered from the voters and published the next change.")
              (doseq [row rows] (println (get-in row [:cursor :position]) (:changes row)))))))
      (finally
        (when other (d/close! other))
        (doseq [c [v src view out]] (d/close! c))))))

(defn remove-host! [name]
  (doseq [suffix ["vote" "events" "view" "out"] ext ["" ".blobs"]]
    (ec.io.files/rm-rf (str root name "-" suffix ext))))

(case (or phase (when (= "1" (ec.sys/env "DATOM_CRASH")) "crash"))
  "crash" (let [[out code] (ec.sys/cmd "python3" ["examples/datom-live/publication_crash.py"])]
    (println out)
    (when-not (zero? code) (throw (ex-info "Process recovery failed" {:exit code}))))
  "witness" (witness!)
  "old" (run! "old")
  "new" (run! "new")
  nil (try
        (run! "old")
        (remove-host! "old")
        (run! "new")
        (finally
          (doseq [name ["old" "new"]] (remove-host! name))
          (doseq [ext ["" ".blobs"]] (ec.io.files/rm-rf (str root "witness" ext))))))
