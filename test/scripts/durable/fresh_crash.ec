(ns durable.fresh-crash
  (:require [datom :as d] [datom.store-durable :as disk] [datom.store :as store]
            [datom.conn :as conn] [datom.current :as current] [datom.attr-basis :as marks]))

(def root (ec.sys/env "STORE_DIR"))
(def s (disk/open (str root "/db") {:layout :paged-ranges}))
(def c (d/connect-with s []))
(case (ec.sys/env "PHASE")
  "append"
  (let [tx (:tx (d/load-facts! c [[:db/add 41 :db/doc "first"] [:db/add 42 :db/doc "second"]]))]
    ;; No external sync, checkpoint or graceful close before the kill.
    (assert (= tx conn/FIRST-TX))
    (ec.io.fs/write (str root "/ack") "ok")
    (ec.runtime.process/sleep 60000))
  "recover"
  (try
    (let [db (d/db c)]
      (assert (= conn/FIRST-TX (store/-get s conn/TX-COUNTER-KEY)
                 (d/basis-t db) (:db/doc (marks/committed-marks s))))
      (doseq [[e v] [[41 "first"] [42 "second"]]]
        (assert (= v (:db/doc (d/entity db e))))
        (assert (= [v] (:values (current/projected-values db e :db/doc))))
        (assert (= 1 (count (d/datoms db :aevt :db/doc e)))))
      (assert (= (inc conn/FIRST-TX)
                 (:tx (d/load-facts! c [[:db/add 43 :db/doc "third"]])))))
    (finally (d/close! c))))
