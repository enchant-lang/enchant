(ns ec.datom.schema-identity-test
  (:require [datom :as d] [datom.store-ec :as disk]))

(def path (str (ec.sys/env "TMPDIR" "/tmp") "/schema-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(def base {:db/ident :sample/count :db/valueType :db.type/long})
(defn holders [c]
  (mapv d/datom-e (vec (d/datoms (d/db c) :avet :db/ident :sample/count))))

(try
  (let [c (d/connect-with (disk/open path) [base])
        before (holders c)
        basis (d/basis-t (d/db c))]
    (assert (= 1 (count before)))
    (d/close! c)
    (let [again (d/connect-with (disk/open path) [base])]
      (try
        (assert (= basis (d/basis-t (d/db again))))
        (assert (= before (holders again)))
        (d/install-schema! again [(assoc base :db/index true)])
        (assert (= before (holders again)))
        (assert (try (d/transact! again [[:db/add 987654 :db/ident :sample/count]]) false
                     (catch _ true)))
        (assert (= before (holders again)))
        (finally (d/close! again)))))
  (finally (ec.io.files/rm-rf path)))
