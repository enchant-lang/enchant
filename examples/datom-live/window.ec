(ns example.window
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub] [datom.change.dbsp.generation :as route]))

;; Keep at most two new answers per publisher store in this tiny demo.
;; Rotate while reads continue. A disconnected dashboard can replace
;; its counts. A consumer that needs every event must keep the old log.
(def root (store/fresh-path ".window"))
(defn open [suffix schema]
  (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) schema))
(def policy (a/causal-plan "desk" {:owner :register :status :register}))
(def query (g/plan policy "availability" :owner :status))
(def feed (sub/plan query "counts" ["busy" "free"]))
(defn refused [f] (try (f) (catch e (:kind (ex-data e)))))

(let [source (open "events" a/schema) view (open "view" g/schema)
      old (open "old" sub/schema) mirror (open "mirror" sub/schema)
      fresh (open "fresh" sub/schema)
      directory (open "directory" route/schema) stores {"old" old "fresh" fresh}
      owner (log/handoff! old "counts" 0 nil "first")
      copy (log/handoff! mirror "counts" 0 nil "copy")
      shadow (log/handoff! fresh "counts" 0 nil "shadow")
      edit! (fn [id ops]
              (a/accept! source policy (a/prepare (d/db source) policy id ops))
              (g/advance! source view query 8 16384 nil))
      publish! (fn [out token] (sub/advance! out token feed source view [] nil))]
  (try
    (sub/seed! old owner feed nil nil 2)
    (route/start! directory feed "old" old owner)
    (edit! "morning" [["visit" :owner :put "Ada"] ["Ada" :status :put "free"]])
    (publish! old owner)
    (let [saved (sub/accept-page! mirror copy feed (sub/page! old feed 0 1))]
      (edit! "afternoon" [["call" :owner :put "Ada"]])
      (publish! old owner)
      (let [ack (sub/accept-page! mirror copy feed (sub/page! old feed 1 1))
            snapshot (sub/snapshot! old feed 2)]
        (edit! "calendar" [["Ada" :status :put "busy"]])
        (assert (= :window-full (refused #(publish! old owner))))
        (println "Full at output 2. The calendar update is safe in the source.")
        (sub/seed! fresh shadow feed ack snapshot 2)
        (assert (= {"free" 1} (:changes (sub/confirmed-change! old feed saved ack))))
        (assert (= :resnapshot-required (refused #(sub/next-change! fresh feed saved))))
        ;; Recovery finishes the durable intent even if this host stops.
        (let [prior (route/status! directory feed)
              intent (route/prepare! directory feed prior stores "fresh" shadow source view [] nil)
              decision (route/recover! directory feed stores intent)
              _ (assert (= "fresh" (get-in decision [:active :name])))
              active (get-in decision [:active :token])
              _ (assert (= 3 (publish! fresh active)))
              tip (sub/accept-page! mirror copy feed (sub/page! fresh feed 2 1))
              reset (sub/replacement feed ack (sub/snapshot! fresh feed 2))
              change (route/read! directory feed stores decision
                       #(sub/confirmed-change! % feed (:cursor reset) tip))
              result (merge-with + (:counts reset) (:changes change))]
          (assert (= :writer-fenced (refused #(publish! old owner))))
          (println "Replace the old answer with" (:counts reset) "at output 2.")
          (println "Apply" (:changes change) "at output 3. Result" result)
          (assert (= {"busy" 2 "free" 0} result (:counts (g/read! view query (:groups feed) 3))))
          (assert (= change (sub/next-change! mirror feed ack))))))
    (finally
      (doseq [c [source view old mirror fresh directory]] (d/close! c))
      (doseq [suffix ["events" "view" "old" "mirror" "fresh" "directory"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root suffix ext))))))
