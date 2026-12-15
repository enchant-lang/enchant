(ns example.recover-counts
  "Recover a private appointment count after losing the acknowledgement."
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.apply :as log] [datom.change.dbsp.movable :as m]
            [datom.change.dbsp.counts :as counts] [datom.change.dbsp.transfer :as transfer]
            [datom.change.dbsp.generation :as route] [datom.replica.ballot :as ballot]
            [ec.system.cluster :as wire]))

(defn open-store [root name]
  (d/connect-with (disk/open (str root "/" name) {:layout :paged-ranges}) log/schema))

;; The controller gives the worker a private directory. The pages contain
;; synthetic tasks and slots. A real transport must authenticate both peers.
(defn prepare! [root]
  (let [db (open-store root "east")]
    (try
      (let [token (log/handoff! db "appointments" 0 nil "east")
            source (counts/resume! db token [1] 1 nil)
            pins (mapv (fn [i]
                         (let [slots (case i 1 [[1 8 1] [1 9 1]] 11 [[1 8 -1]] [])
                               b (m/batch (:join ((:view source))) [[1 i 1]] slots)]
                           ((:commit! source) b :cpu)))
                       (range 1 13))
            head (last pins)]
        (ec.io.files/write (str root "/route") (transfer/count-page-stream head))
        (ec.io.files/write (str root "/pins")
                           (wire/encode-wire {:confirmed (nth pins 8) :head head})))
      (finally (d/close! db)))))

(defn serve! [root {:keys [confirmed head]}]
  (let [db (open-store root "east")
        token (log/handoff! db "appointments" 0 nil "east")
        source (counts/resume! db token [1] 2 head)
        image (counts/checkpoint! db [1] confirmed)
        [ok snapshots] (ec.io.net/listen-unix (str root "/checkpoint.sock") :line)
        _ (assert (= :ok ok))
        _ (ec.io.files/write (str root "/expected") (wire/encode-wire (:expected image)))
        _ (ec.io.files/write (str root "/checkpoint-route")
            (transfer/count-checkpoint-stream (:expected image)))
        _ (ec.system.process/spawn
            (fn []
              (loop []
                (assert (= :sent (transfer/serve-count-checkpoint! image snapshots)))
                (recur))))
        [status listener] (ec.io.net/listen-unix (str root "/source.sock") :line)]
    (assert (= head ((:pin source))))
    (assert (= :ok status))
    (try
      (loop []
        (assert (= :sent (transfer/serve-count-page! db [1] head listener)))
        (recur))
      (finally (ec.io.net/close listener) (ec.io.net/close snapshots) (d/close! db)))))

(defn pull! [root copy head n]
  (transfer/pull-count-page! copy head (str root "/pull.sock") n :auto))

(defn worker! [root {:keys [confirmed head]}]
  (let [db (open-store root "west")
        token (log/handoff! db "appointments" 0 nil "west")
        copy (counts/resume! db token [1] 1 nil)
        sync store/sync!]
    (assert (= 8 (:position (pull! root copy head 8))))
    (assert (= confirmed (pull! root copy head 1)))
    (with-redefs [store/sync!
                  (fn [s]
                    (sync s)
                    (ec.io.files/write (str root "/synced") "ready")
                    (ec.system.process/sleep 120000)
                    (throw (ex-info "Expected process loss" {})))]
      (pull! root copy head 1))))

(defn offline! [root {:keys [confirmed head]}]
  (let [db (open-store root "west")]
    (try
      (let [old (log/handoff! db "appointments" 0 nil "west")
            copy (counts/resume! db old [1] 3 confirmed)
            before ((:pin copy))]
        (assert (= 10 (:position before)))
        (assert (= :relay-unavailable
                   (try (pull! root copy head 8) (catch e (:kind (ex-data e))))))
        (assert (= before ((:pin copy))))
        (println "Source unavailable. Retained batch 10."))
      (finally (d/close! db)))))

(defn recover! [root {:keys [confirmed head]}]
  (let [db (open-store root "west")]
    (try
      ;; Retry the original enrollment to recover its exact local fence.
      (let [old (log/handoff! db "appointments" 0 nil "west")
            restored (counts/resume! db old [1] 3 confirmed)
            pin ((:pin restored))
            next (log/handoff! db "appointments" (:position pin) old "replacement")
            live (counts/resume! db next [1] 3 pin)]
        (assert (= 10 (:position pin)))
        (assert (= [20] (get-in ((:view live)) [:totals :totals])))
        (println "Recovered 20 matches on three workers. Last acknowledgement was batch 9.")
        (assert (= head (pull! root live head 8)))
        (assert (= [12] (get-in ((:view live)) [:totals :totals])))
        (println "Pulled only 11 and 12, removed one slot, caught up to 12 tasks and 12 matches."))
      (finally (d/close! db)))))

;; The trusted host provisions the checkpoint descriptor separately.
;; A fresh store retains only the base receipt and three later batches.
(defn replace! [root {:keys [confirmed head]}]
  (let [db (d/connect-with (disk/open (str root "/fresh") {:layout :paged-ranges}) counts/schema)
        token (log/handoff! db "appointments" 0 nil "fresh")
        expected (wire/decode-wire (ec.io.files/read (str root "/expected")))]
    (try
      (assert (= confirmed (:head expected)))
      (assert (= confirmed (transfer/pull-count-checkpoint! db token [1] expected
                             (str root "/restore.sock") 4)))
      (let [copy (counts/resume! db token [1] 2 confirmed)]
        (assert (= head (pull! root copy head 8)))
        (assert (= [12] (get-in ((:view copy)) [:totals :totals])))
        (assert (nil? (d/entity (d/db db) [:replica/operation "appointments/8"])))
        (println "Fresh store restored checkpoint 9 and applied batches 10 through 12."))
      (finally (d/close! db)))))

(def dir (ec.sys/env "DATOM_QUERY_DIR"))
(defn pins [] (wire/decode-wire (ec.io.files/read (str dir "/pins"))))
(def voters (ballot/group "windows" ["east" "fresh" "witness"]))
(def plan (counts/plan "appointments" [1]))
(defn link [name]
  (str (or (ec.sys/env "DATOM_WINDOW_DIR") dir) "/window-" name))

(defn voter [name provision?]
  (let [db (d/connect-with (disk/open (link name) {:layout :paged-ranges}) ballot/schema)]
    (when provision? (ballot/enroll! db voters name))
    db))

(defn witness! []
  (let [db (voter "witness" true)
        [ok listener] (ec.io.net/listen-unix (link "voter.sock") :line)]
    (assert (= :ok ok))
    (ec.io.files/write (link "id") (ballot/endpoint voters "witness" "appointments"))
    (loop []
      (ballot/serve! db voters "witness" "appointments" listener)
      (recur))))

(defn rotate! [phase]
  (let [name (if (contains? #{"reserve" "pending" "finish"} phase) "fresh" "east")
        vote (voter name (contains? #{"offer" "reserve"} phase))
        directory (ballot/directory voters [(ballot/local vote name)
                    (ballot/remote voters "witness" "appointments" (link "peer.sock"))])
        out (d/connect-with (disk/open (str dir "/" name) {:layout :paged-ranges}) counts/schema)
        head (:head (pins))
        state (route/status! directory plan)
        old (get-in state [:active :token])]
    (try
      (case phase
        "offer"
        (let [writer (log/handoff! out "appointments" 0 nil name)
              start (route/start! directory plan name out writer)]
          (assert (= head (:floor start)))
          (route/offer! directory plan start out "fresh"))
        "reserve"
        (let [importer (log/handoff! out "appointments" 0 nil name)]
          (route/reserve! directory plan state name out importer)
          (assert (= :writer-fenced (try (counts/current-pin! out importer plan)
                                         (catch e (:kind (ex-data e)))))))
        "cut"
        (let [handoff log/handoff!]
          (with-redefs [log/handoff!
                        (fn [db stream n previous owner]
                          (let [token (handoff db stream n previous owner)]
                            (when (= previous old)
                              (ec.io.files/write (link "retired") "synced")
                              (ec.system.process/sleep 180000))
                            token))]
            (route/retire! directory plan state out)))
        "pending"
        (do
          (assert (= head (get-in state [:pending :cut])))
          (assert (= {:pin head :groups [1] :totals [12]}
                     (route/reserved-counts! directory plan state out)))
          (println "Served 12 confirmed matches while East was offline.")
          (assert (= :handoff-pending (try (route/recover! directory plan {name out})
                                           (catch e (:kind (ex-data e))))))
          (println "Destination refused promotion without a retirement decision."))
        "retry"
        (do
          (assert (= :writer-fenced (try (counts/current-pin! out old plan)
                                         (catch e (:kind (ex-data e))))))
          (assert (= "fresh" (get-in (route/retire! directory plan state out) [:active :name])))
          (println "Recovered retirement. East remains fenced."))
        "finish"
        (let [chosen (route/recover! directory plan {name out})
              _ (assert (= [4 head] [(:revision chosen) (:floor chosen)]))
              live (counts/resume! out (get-in chosen [:active :token]) [1] 3 head)
              batch (m/batch (:join ((:view live))) [[1 13 1]] [])
              commit #((:commit! live) batch :cpu)]
          (assert (= 13 (:position (commit))))
          (assert (= 13 (:position (commit))))
          (assert (= [13] (get-in ((:view live)) [:totals :totals])))
          (println "Replacement published batch 13 once with East offline.")))
      (finally (d/close! out) (d/close! vote)))))

(case (ec.sys/env "DATOM_QUERY_PHASE")
  "window-witness" (witness!)
  "window-offer" (rotate! "offer")
  "window-reserve" (rotate! "reserve")
  "window-cut" (rotate! "cut")
  "window-pending" (rotate! "pending")
  "window-retry" (rotate! "retry")
  "window-finish" (rotate! "finish")
  "seed-counts" (prepare! dir)
  "serve-counts" (serve! dir (pins))
  "replace-counts" (replace! dir (pins))
  "copy-counts" (worker! dir (pins))
  "offline-counts" (offline! dir (pins))
  "recover-counts" (recover! dir (pins))
  (let [root (str (ec.sys/tmp-dir) "/counts-" (ec.sys/pid) "-" (ec.sys/unique-id))]
    (try
      (prepare! root)
      (let [[output code] (ec.sys/cmd "python3" ["-B" "examples/datom-live/count_crash.py" root])]
        (println output)
        (assert (zero? code)))
      (finally (ec.io.files/rm-rf root)))))
