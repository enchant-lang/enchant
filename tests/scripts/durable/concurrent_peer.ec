(ns durable.concurrent-peer
  (:require [datom :as d] [datom.store.durable :as disk]
            [datom.replica.concurrent :as peer] [datom.replica.exchange :as exchange]))
(def root (ec.sys/env "RELAY_DIR"))
(def phase (ec.sys/env "PHASE"))
(def k "tasks.1")
(def outgoing (str root "/out.sock"))
(def incoming (str root "/in.sock"))
(def c (d/connect-with (disk/open (str root "/multi") {:layout :paged-ranges}) peer/schema))
(defn mark! [] (ec.io.files/write (str root "/" phase) "ok"))
(defn serve! []
  (let [[status listener] (ec.io.net/listen-unix outgoing :line)]
    (assert (= status :ok))
    (try
      (mark!)
      (loop [] (exchange/serve-once! c k listener) (recur))
      (finally (ec.io.net/close listener)))))
(defn pull! [] (exchange/pull! c k incoming))
(def first-edit (peer/edit {:key k :heads []} "a" "Open"))
(def second-edit (peer/edit {:key k :heads []} "b" nil))
(defn check-conflict [v]
  (assert (= :conflict (:status v)))
  (assert (= (set (:heads v)) #{(:id first-edit) (:id second-edit)}))
  (assert (empty? (d/q '[:find ?v :where [?e :concurrent/value ?v]] (d/db c)))))
(try
  (case phase
    "multi-blue" (do (peer/accept! c k first-edit) (serve!))
    "multi-green" (do
                    (peer/accept! c k second-edit)
                    (assert (try (peer/snapshot! c k [(:id first-edit)]) false
                                 (catch e (= :behind (:kind (ex-data e))))))
                    (check-conflict (pull!))
                    (serve!))
    "multi-resolve" (let [v (pull!)]
                      (check-conflict v)
                      (assert (= v (pull!)))
                      (peer/accept! c k (peer/edit v "both" "Reviewed"))
                      (serve!))
    "multi-takeover" (do
                       (check-conflict (peer/snapshot! c k))
                       (let [v (pull!)]
                         (assert (= ["Reviewed"] (:values v)))
                         (assert (= v (pull!)))
                         (mark!)))
    "multi-alone" (let [v (peer/snapshot! c k [(:id first-edit)])]
                    (assert (= ["Reviewed"] (:values v)))
                    (peer/accept! c k first-edit)
                    (peer/accept! c k (peer/edit v "after" "Closed"))
                    (assert (= ["Closed"] (:values (peer/snapshot! c k))))
                    (mark!)))
  (finally (d/close! c)))
