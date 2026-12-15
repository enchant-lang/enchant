(ns example.mirror
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.transfer :as transfer]))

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

;; Only the host selects the mirror identity, epoch and relay socket.
;; Serve three pulls. The consumer is allowed to see the confirmed prefix.
(defn serve! [out listener return-socket]
  (let [send! (fn [] (assert (= :sent (transfer/serve-subscription! out feed listener))))
        read! (fn [cursor] (transfer/confirmed-change! out feed cursor "mirror" 1 return-socket))]
    (send!)
    (let [first-row (read! nil) saved (:cursor first-row)]
      (assert (= {"free" 1} (:changes first-row)))
      (assert (nil? (read! saved)))
      (println "Only output 1 is confirmed. Holding back outputs 2 and 3.")
      (send!)
      (send!)
      ;; One confirmation covers both remaining outputs.
      (let [[more last-row] (transfer/confirmed-changes! out feed saved "mirror" 1 return-socket 8)]
        (assert (= {"free" 1} (:changes more)))
        (assert (= {"free" -2 "busy" 2} (:changes last-row)))
        [saved (:cursor last-row)]))))

(defn copy! [mirror socket]
  (let [token (log/handoff! mirror "dashboard" 0 nil "mirror")
        [status listener] (ec.io.net/listen-unix (path "ack.sock") :line)
        reply! (fn [] (assert (= :sent (transfer/serve-ack! mirror token feed listener))))]
    (assert (= :ok status))
    (try
      (assert (= 1 (:position (transfer/pull-subscription! mirror token feed socket 1))))
      (reply!)
      (reply!)
      (let [tail (transfer/pull-subscription! mirror token feed socket 8)]
        (assert (= 3 (:position tail)))
        (assert (= tail (transfer/pull-subscription! mirror token feed socket 8)))
        (reply!)
        (println "Mirror synced through output" (:position tail))
        tail)
      (finally (ec.io.net/close listener)))))

(defn recover! [name cursor]
  (let [mirror (open name sub/schema)]
    (try
      (let [call (sub/next-change! mirror feed cursor)
            meeting (sub/next-change! mirror feed (:cursor call))]
        (assert (= {"free" 1} (:changes call)))
        (assert (= {"free" -2 "busy" 2} (:changes meeting)))
        (assert (nil? (sub/next-change! mirror feed (:cursor meeting))))
        (println "Resumed after output 1. Remaining changes" (:changes call) (:changes meeting))
        (:cursor meeting))
      (finally (d/close! mirror)))))

;; Opt in locally with DATOM_MIRROR_BENCH=1. Compare two identical
;; replay results, alternating the order of the two strategies.
(defn benchmark! [out mirror saved]
  (let [socket (path "measure.sock")
        token (log/handoff! mirror "dashboard" 0 nil "mirror")
        now (fn [] (ec.core.time/monotonic-time :microsecond))
        read! (fn [cursor] (transfer/confirmed-change! out feed cursor "mirror" 1 socket))
        singles (fn [] (let [row (read! saved)] [row (read! (:cursor row))]))
        batch (fn [] (transfer/confirmed-changes! out feed saved "mirror" 1 socket 8))
        row (sub/next-change! out feed saved)
        expected [row (sub/next-change! out feed (:cursor row))]
        measure (fn [f] (let [start (now) rows (f) us (- (now) start)]
                          (assert (= expected rows))
                          us))
        [status listener] (ec.io.net/listen-unix socket :line)]
    (assert (= :ok status))
    (try
      (let [trials 16
            server (Task/async (fn []
                                 (doseq [_ (range (* 3 (inc trials)))]
                                   (assert (= :sent (transfer/serve-ack! mirror token feed listener))))
                                 :done))]
        (assert (= expected (batch) (singles)))
        (println "Two polls and one batch, paired microseconds")
        (doseq [i (range trials)]
          (println (if (even? i)
                     [(measure singles) (measure batch)]
                     (let [b (measure batch)] [(measure singles) b]))))
        (assert (= :done (Task/await server 15000))))
      (finally (ec.io.net/close listener)))))

(defn local! []
  (ec.io.files/mkdir-p root)
  (try
    (let [out (open "publisher" sub/schema) mirror (open "mirror" sub/schema)
          socket (path "feed.sock") [status listener] (ec.io.net/listen-unix socket :line)
          [saved ack]
          (try
            (assert (= :ok status))
            (publish! out)
            (let [server (Task/async (fn [] (serve! out listener (path "ack.sock"))))
                  synced (copy! mirror socket)
                  cursors (Task/await server 15000)]
              (assert (= synced (second cursors)))
              (when (= "1" (ec.sys/env "DATOM_MIRROR_BENCH"))
                (benchmark! out mirror (first cursors)))
              cursors)
            (finally (ec.io.net/close listener) (d/close! mirror) (d/close! out)))]
      (println "Publisher closed. Reopening only the mirror.")
      (assert (= ack (recover! "mirror" saved))))
    (finally (ec.io.files/rm-rf root))))

(case role
  nil (local!)
  "mirror-source"
  (let [out (open "publisher" sub/schema)]
    (publish! out)
    (let [[status listener] (ec.io.net/listen-unix (path "feed.sock") :line)]
      (assert (= :ok status))
      (ec.io.files/write (path "snapshot-id") (transfer/snapshot-stream feed))
      (ec.io.files/write (path "ack-id") (transfer/ack-stream feed "mirror" 1))
      (ec.io.files/write (path "feed-id") (:id feed))
      (let [[saved tip] (serve! out listener (path "ack-in.sock"))]
        (ec.io.files/write (path "saved-prefix") (:prefix saved))
        (let [[status snapshots] (ec.io.net/listen-unix (path "snap.sock") :line)]
          (assert (= :ok status))
          (ec.io.files/write (path "feed-tip") (:prefix tip))
          (try (assert (= :sent (transfer/serve-snapshot! out feed snapshots)))
               (finally (ec.io.net/close snapshots)))))
      (loop [] (transfer/serve-subscription! out feed listener) (recur))))
  "mirror-copy"
  (let [mirror (open "mirror" sub/schema)]
    (try
      (let [ack (copy! mirror (path "feed-in.sock"))]
        (ec.io.files/write (path "mirror-prefix") (:prefix ack)))
      (finally (d/close! mirror))))
  "mirror-rotate"
  (let [mirror (open "mirror" sub/schema) fresh (open "fresh" sub/schema)
        token (log/handoff! fresh "dashboard" 0 nil "new-mirror")
        base (:cursor (sub/next-change! mirror feed nil))]
    (try
      (assert (= (:prefix base) (ec.io.files/read (path "saved-prefix"))))
      (assert (= base (transfer/pull-snapshot! fresh token feed base (path "snap-in.sock") 2)))
      (let [tip (transfer/pull-subscription! fresh token feed (path "feed-in.sock") 2)]
        (assert (= (:prefix tip) (ec.io.files/read (path "mirror-prefix")))))
      (finally (d/close! fresh) (d/close! mirror))))
  "mirror-recover"
  (let [saved {:position 1 :prefix (ec.io.files/read (path "saved-prefix"))}
        tip (ec.io.files/read (path "mirror-prefix"))]
    (assert (= tip (:prefix (recover! "mirror" saved)) (:prefix (recover! "fresh" saved))))
    (let [fresh (open "fresh" sub/schema)]
      (try
        (assert (= :resnapshot-required
                   (try (sub/next-change! fresh feed nil) (catch e (:kind (ex-data e))))))
        (assert (= {"busy" 0 "free" 1}
                   (:counts (sub/replacement feed saved (sub/snapshot! fresh feed 1)))))
        (finally (d/close! fresh))))))
