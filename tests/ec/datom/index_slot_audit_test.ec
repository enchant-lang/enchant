(ns ec.datom.index-slot-audit-test
  (:require [datom :as d] [datom.index :as index] [datom.store :as store]
            [datom.offline.native :as audit]
            [datom.store.durable :as disk] [datom.store.ec :as legacy]))

(doseq [[open check checkpoint] [[legacy/open audit/check-store-ec! legacy/checkpoint!]
                                 [disk/open audit/check-durable! disk/checkpoint!]
                                 [#(disk/open % {:layout :paged-ranges}) audit/check-durable! disk/checkpoint!]
                                 [#(disk/open % {:layout :ranges}) audit/check-durable! disk/checkpoint!]]]
  (let [p (str (ec.sys/tmp-dir) "/audit-" (ec.sys/pid) "-" (ec.sys/unique-id))
        c (d/connect-with (open p) [{:db/ident :account/amount :db/valueType :db.type/long}])
        st (:store c)]
    (try
      (d/transact! c [[:db/add 9001 :account/amount -1]])
      (let [basis (d/basis-t (d/db c))
            before (check st)
            fact [9001 :account/amount -1 basis true]
            key (index/key-for :eavt fact)]
        (assert (= basis (:basis before)))
        (assert (pos? (get-in before [:checked :eavt])))
        (assert (= fact (store/-get st key)))
        (checkpoint st)
        (assert (= before (check st)))
        ;; Recreate the old writer's zero slot with a valid WAL checksum.
        (store/put-all st [[key (assoc fact 2 0)]])
        (assert (= :offline-source-key-mismatch
                   (try (check st) nil (catch e (:kind (ex-data e))))))
        (assert (= 0 (nth (store/-get st key) 2))))
      (finally (d/close! c) (ec.io.files/rm-rf p) (ec.io.files/rm-rf (str p ".blobs"))))))
