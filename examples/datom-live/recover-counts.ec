(ns example.recover-counts
  "Recover a private appointment count after losing the acknowledgement."
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.apply :as log] [datom.change.dbsp.movable :as m]
            [datom.change.dbsp.counts :as counts] [ec.system.cluster :as wire]))

(defn open-store [root name]
  (d/connect-with (disk/open (str root "/" name) {:layout :paged-ranges}) log/schema))

;; The controller gives the worker a private directory. The pages contain
;; synthetic tasks and slots. A real transport must authenticate both peers.
(defn prepare! [root]
  (let [db (open-store root "east")]
    (try
      (let [token (log/handoff! db "appointments" 0 nil "east")
            source (counts/resume! db token [1] 1 nil)
            start ((:pin source))
            pins (mapv (fn [i]
                         (let [slots (case i 1 [[1 8 1] [1 9 1]] 11 [[1 8 -1]] [])
                               b (m/batch (:join ((:view source))) [[1 i 1]] slots)]
                           ((:commit! source) b :cpu)))
                       (range 1 13))
            page #(counts/page! db "appointments" [1] %1 %2)
            pages [(page start 8) (page (nth pins 7) 2)]]
        (ec.io.files/write (str root "/pages") (wire/encode-wire pages))
        {:confirmed (nth pins 8) :head (last pins)})
      (finally (d/close! db)))))

;; The sender restarts too. Resume from its durable history, including
;; the batch whose acknowledgement never arrived.
(defn resend! [root pins]
  (let [db (open-store root "east")]
    (try
      (let [token (log/handoff! db "appointments" 0 nil "east")
            source (counts/resume! db token [1] 2 (:head pins))]
        (assert (= (:head pins) ((:pin source))))
        (assoc pins :tail (counts/page! db "appointments" [1] (:confirmed pins) 8)))
      (finally (d/close! db)))))

(defn worker! [root]
  (let [db (open-store root "west")
        token (log/handoff! db "appointments" 0 nil "west")
        copy (counts/resume! db token [1] 1 nil)
        pages (wire/decode-wire (ec.io.files/read (str root "/pages")))
        sync store/sync!]
    (doseq [page pages b page]
      (if (= 10 (second b))
        (with-redefs [store/sync!
                      (fn [s]
                        (sync s)
                        (ec.io.files/write (str root "/synced") "ready")
                        (ec.system.process/sleep 120000)
                        (throw (ex-info "Expected process loss" {})))]
          ((:commit! copy) b :cpu))
        ((:commit! copy) b :cpu)))))

(defn recover! [root {:keys [confirmed tail head]}]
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
        (assert (= pin ((:commit! live) (first tail) :cpu)))
        (doseq [b (rest tail)] ((:commit! live) b :auto))
        (assert (= head ((:pin live))))
        (assert (= [12] (get-in ((:view live)) [:totals :totals])))
        (println "Retried 10 once, removed one slot, caught up to 12 tasks and 12 matches."))
      (finally (d/close! db)))))

(def dir (ec.sys/env "DATOM_QUERY_DIR"))
(case (ec.sys/env "DATOM_QUERY_PHASE")
  "seed-counts" (ec.io.files/write (str dir "/pins") (wire/encode-wire (prepare! dir)))
  "copy-counts" (worker! dir)
  "tail-counts" (let [pins (wire/decode-wire (ec.io.files/read (str dir "/pins")))]
                  (ec.io.files/write (str dir "/tail") (wire/encode-wire (resend! dir pins))))
  "recover-counts" (recover! dir (wire/decode-wire (ec.io.files/read (str dir "/tail"))))
  (let [root (str (ec.sys/tmp-dir) "/counts-" (ec.sys/pid) "-" (ec.sys/unique-id))]
    (try
      (let [source (prepare! root)
            [output code] (ec.sys/cmd "python3" ["-B" "examples/datom-live/count_crash.py" root])]
        (println output)
        (assert (zero? code))
        (recover! root (resend! root source)))
      (finally (ec.io.files/rm-rf root)))))
