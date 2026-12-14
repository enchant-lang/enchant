(ns example.mirror
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.dbsp.grouped :as g] [datom.dbsp.subscription :as sub]
            [datom.dbsp.transfer :as transfer]))

;; Synthetic task and calendar data. The default demo uses two local
;; stores. The VM fixture runs the same operations on separate disks.
(def role (ec.sys/env "DATOM_MIRROR_DEMO"))
(def root (if role (ec.sys/env "RELAY_DIR") (store/fresh-path ".mirror")))
(defn path [name] (str root "/" name))
(defn open [name schema]
  (d/connect-with (disk/open (path name) {:layout :paged-ranges}) schema))
(def p (a/causal-plan "schedule" {:owner :register :status :register}))
(def q (g/plan p "by-status" :owner :status))
(def feed (sub/plan q "dashboard" ["free" "busy"]))

(defn publish! [out]
  (let [token (log/handoff! out "dashboard" 0 nil "publisher")
        source (open "events" a/schema) view (open "view" g/schema)
        write! (fn [id ops]
                 (a/accept! source p (a/prepare (d/db source) p id ops))
                 (g/advance! source view q 8 16384 nil)
                 (sub/advance! out token feed source view [] nil))]
    (try
      (write! "morning" [["visit" :owner :put "Ada"] ["Ada" :status :put "free"]])
      (write! "call" [["call" :owner :put "Ada"]])
      (write! "meeting" [["Ada" :status :put "busy"]])
      (finally (d/close! view) (d/close! source)))))

(defn copy! [mirror socket]
  (let [token (log/handoff! mirror "dashboard" 0 nil "mirror")
        first-page (transfer/pull-subscription! mirror token feed socket 1)
        tail (transfer/pull-subscription! mirror token feed socket 8)]
    (assert (= 1 (:position first-page)))
    (assert (= 3 (:position tail)))
    (assert (= tail (transfer/pull-subscription! mirror token feed socket 8)))
    (println "Mirror synced through output" (:position tail))
    tail))

(defn recover! [cursor]
  (let [mirror (open "mirror" sub/schema)]
    (try
      (let [call (sub/next-change! mirror feed cursor)
            meeting (sub/next-change! mirror feed (:cursor call))]
        (assert (= {"free" 1} (:changes call)))
        (assert (= {"free" -2 "busy" 2} (:changes meeting)))
        (assert (nil? (sub/next-change! mirror feed (:cursor meeting))))
        (println "Resumed after output 1. Remaining changes" (:changes call) (:changes meeting))
        (:cursor meeting))
      (finally (d/close! mirror)))))

(defn local! []
  (ec.io.fs/mkdir-p root)
  (try
    (let [out (open "publisher" sub/schema) mirror (open "mirror" sub/schema)
          socket (path "feed.sock") [status listener] (ec.io.net/listen-unix socket :line)
          [saved ack]
          (try
            (assert (= :ok status))
            (publish! out)
            (let [server (Task/async (fn []
                                       (doseq [_ (range 3)]
                                         (assert (= :sent (transfer/serve-subscription! out feed listener))))
                                       :done))
                  synced (copy! mirror socket)
                  consumer (sub/confirmed-change! out feed nil synced)]
              (assert (= {"free" 1} (:changes consumer)))
              (assert (= :done (Task/await server 15000)))
              [(:cursor consumer) synced])
            (finally (ec.io.net/close listener) (d/close! mirror) (d/close! out)))]
      (println "Publisher closed. Reopening only the mirror.")
      (assert (= ack (recover! saved))))
    (finally (ec.io.fs/rm-rf root))))

(case role
  nil (local!)
  "mirror-source"
  (let [out (open "publisher" sub/schema)]
    (publish! out)
    (let [[status listener] (ec.io.net/listen-unix (path "feed.sock") :line)
          first-page (sub/next-change! out feed nil)]
      (assert (= :ok status))
      (ec.io.fs/write (path "saved-prefix") (get-in first-page [:cursor :prefix]))
      (ec.io.fs/write (path "feed-tip") (:parent (sub/page! out feed 3 1)))
      (ec.io.fs/write (path "feed-id") (:id feed))
      (loop [] (transfer/serve-subscription! out feed listener) (recur))))
  "mirror-copy"
  (let [mirror (open "mirror" sub/schema)]
    (try
      (let [ack (copy! mirror (path "feed-in.sock"))]
        (ec.io.fs/write (path "mirror-prefix") (:prefix ack)))
      (finally (d/close! mirror))))
  "mirror-recover"
  (let [saved {:position 1 :prefix (ec.io.fs/read (path "saved-prefix"))}]
    (assert (= (ec.io.fs/read (path "mirror-prefix")) (:prefix (recover! saved))))))
