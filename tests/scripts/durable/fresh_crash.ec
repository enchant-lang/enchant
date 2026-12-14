(ns durable.fresh-crash
  (:require [datom :as d] [datom.store.durable :as disk] [datom.store :as store]
            [datom.conn :as conn] [datom.change.current :as current] [datom.schema.basis :as marks]))

(def root (ec.sys/env "STORE_DIR"))
(def s (disk/open (str root "/db") {:layout :paged-ranges}))
(def c (d/connect-with s []))
(defn check-and-append! [tx rows next-id value]
  (try
    (let [db (d/db c)]
      (assert (= tx (store/-get s conn/TX-COUNTER-KEY)
                 (d/basis-t db) (:db/doc (marks/committed-marks s))))
      (doseq [[e v] rows]
        (assert (= v (:db/doc (d/entity db e))))
        (assert (= [v] (:values (current/projected-values db e :db/doc))))
        (assert (= 1 (count (d/datoms db :aevt :db/doc e)))))
      (assert (= (inc tx) (:tx (d/load-facts! c [[:db/add next-id :db/doc value]]))))
      (store/sync! s))
    (finally (d/close! c))))

(def rows [[41 "first"] [42 "second"]])
(case (ec.sys/env "PHASE")
  "append"
  (let [tx (:tx (d/load-facts! c [[:db/add 41 :db/doc "first"] [:db/add 42 :db/doc "second"]]))]
    ;; No external sync, checkpoint or graceful close before the kill.
    (assert (= tx conn/FIRST-TX))
    (ec.io.files/write (str root "/ack") "ok")
    (ec.system.process/sleep 60000))
  "recover" (check-and-append! conn/FIRST-TX rows 43 "third")
  "resume" (check-and-append! (inc conn/FIRST-TX) (conj rows [43 "third"]) 44 "fourth"))
