(ns example.separate-hosts
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.generation :as route] [datom.replica.ballot :as ballot] [ec.system.cluster :as wire]))

;; Each stage opens only one host's data. Only a private page and
;; directory votes cross hosts. The fixture transports the page.
(def phase (ec.sys/env "DATOM_HOST_PHASE"))
(def root (if phase (str (ec.sys/env "RELAY_DIR") "/hosts-") (store/fresh-path ".hosts")))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def policy (a/causal-plan "desk" {:owner :register :status :register}))
(def query (g/plan policy "availability" :owner :status))
(def feed (sub/plan query "counts" ["busy" "free"]))


(def group (ballot/group "move" ["old" "new" "witness"]))
(defn witness! []
  (let [c (open "witness" ballot/schema)
        [status listener] (ec.io.net/listen-unix (str root "voter.sock") :line)]
    (assert (= :ok status))
    (ballot/enroll! c group "witness")
    (ec.io.files/write (str root "id") (ballot/endpoint group "witness" "counts"))
    (loop [] (ballot/serve! c group "witness" "counts" listener) (recur))))

(defn on-host! [name stage]
  (let [vote (open (str name "-vote") ballot/schema)
        other (when-not phase (open "witness" ballot/schema))
        src (open (str name "-events") a/schema)
        view (open (str name "-view") g/schema)
        out (open (str name "-out") sub/schema)]
    (try
      (when (contains? #{"offer" "reserve"} stage)
        (ballot/enroll! vote group name))
      (when (and other (= stage "offer")) (ballot/enroll! other group "witness"))
      (let [peer (if other (ballot/local other "witness")
                     (ballot/remote group "witness" "counts" (str root "peer.sock")))
            dir (ballot/directory group [(ballot/local vote name) peer])
            edit! (fn [id ops]
                    (a/accept! src policy (a/prepare (d/db src) policy id ops))
                    (g/advance! src view query 8 16384 nil))
            page (str root "page")]
        ;; Both hosts have independently ingested the same mock edits.
        (when (contains? #{"offer" "reserve"} stage)
          (edit! "one" [["v" :owner :put "Ada"] ["Ada" :status :put "free"]]))
        (case stage
          "offer"
          (let [token (log/handoff! out "counts" 0 nil "writer")
                start (route/start! dir feed name out token)]
            (sub/advance! out token feed src view [] nil)
            (route/offer! dir feed start out "new")
            (ec.io.files/write page (wire/encode-wire (sub/page! out feed 0 1)))
            (println "Old host offered the first output and closed its store."))

          "reserve"
          (let [token (log/handoff! out "counts" 0 nil "import")
                offer (route/status! dir feed)]
            (sub/accept-page! out token feed (wire/decode-wire (ec.io.files/read page)))
            (edit! "two" [["Ada" :status :put "busy"]])
            (let [pending (route/reserve! dir feed offer name out token src view [] nil)
                  rows (route/reserved-changes! dir feed pending out nil 4)]
              (assert (= [{"free" 1}] (mapv :changes rows)))
              (println "New host can read confirmed output 1. Publication waits.")))

          "retire"
          (let [reservation (route/status! dir feed)
                writer (get-in reservation [:active :token])
                decision (route/retire! dir feed reservation out)]
            (assert (= "new" (get-in decision [:active :name])))
            (assert (= :writer-fenced (try (sub/mirror-cursor! out writer feed)
                                           (catch e (:kind (ex-data e))))))
            (println "Old host is fenced. Its disk can go offline."))

          "finish"
          (let [decision (route/recover! dir feed {name out})
                token (get-in decision [:active :token])]
            (assert (= 4 (:revision decision)))
            (assert (= 2 (sub/advance! out token feed src view [] nil)))
            (let [delta (:changes (sub/next-change! out feed (:floor decision)))]
              (assert (= {"free" -1 "busy" 1} delta))
              (println "New host published output 2" delta)))))
      (finally
        (when other (d/close! other))
        (doseq [c [vote src view out]] (d/close! c))))))

(cond
  (= phase "witness") (witness!)
  phase (on-host! (if (contains? #{"offer" "retire"} phase) "old" "new") phase)
  :else
  (try
    (on-host! "old" "offer")
    (on-host! "new" "reserve")
    (on-host! "old" "retire")
    (on-host! "new" "finish")
    (finally
      (doseq [name ["old-" "new-"] suffix ["vote" "events" "view" "out"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name suffix ext)))
      (doseq [suffix ["page" "witness" "witness.blobs"]] (ec.io.files/rm-rf (str root suffix))))))
