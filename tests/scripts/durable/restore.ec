(ns durable.restore
  (:require [datom :as d] [datom.store.durable :as disk] [datom.store.file :as file]
            [datom.offline.native :as audit] [ec.data.durable :as kv]))

(let [seed? (= "seed" (ec.sys/env "PHASE"))
      st (disk/open (ec.sys/env "STORE_DIR") (if seed? {:layout :paged-ranges} {}))
      c (d/connect-with st [{:db/ident :doc/file :db/valueType :db.type/file}
                            {:db/ident :doc/n :db/valueType :db.type/long}])]
  (try
    (if seed?
      (do
        (d/transact! c [[:db/add 9101 :doc/file (file/file "snapshot")]
                        [:db/add 9101 :doc/n 1]])
        (disk/checkpoint! st)
        (d/transact! c [[:db/add 9102 :doc/file (file/file "after checkpoint")]
                        [:db/add 9101 :doc/n -37]]))
      (let [db (d/db c)]
        (kv/verify-ranges! (:handle st))
        (assert (= (d/basis-t db) (:basis (audit/check-durable! st))))
        (assert (= -37 (:doc/n (d/entity db 9101))))
        (doseq [[id expected] [[9101 "snapshot"] [9102 "after checkpoint"]]]
          (assert (= expected (d/file-bytes db (:doc/file (d/entity db id))))))
        (disk/compact-ranges! st)))
    (finally (d/close! c))))
