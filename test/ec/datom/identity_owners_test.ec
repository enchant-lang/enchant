(ns ec.datom.identity-owners-test
  (:require [datom :as d] [datom.store-durable :as disk]))

(def schema [{:db/ident :person/key :db/valueType :db.type/term :db/unique :db.unique/identity}])

(defn rejected [c ops]
  (let [prior (d/basis-t (d/db c))
        result (try (d/transact! c ops) nil
                    (catch e (get-in (ex-data e) [:problems 0 :error])))]
    (assert (= prior (d/basis-t (d/db c))))
    result))

(let [p (str (ec.sys/tmp-dir) "/identities-" (ec.sys/pid) "-" (ec.sys/unique-id))
      open (fn [] (d/connect-with (disk/open p {:layout :ranges}) schema))
      c (open) a [:db/add 9001 :person/key "same"] b [:db/add 9002 :person/key "same"]]
  (try
    (doseq [ops [[a b] [b a] [a [:db/add -1 :person/key "same"]]
                 [[:db/add 9001 :person/key [1 2]] [:db/add 9002 :person/key (list 1 2)]]]]
      (assert (= :unique-value-conflict-within-transaction (rejected c ops))))
    (d/transact! c [a a])
    (assert (= :unique-value-conflict (rejected c [b])))
    (assert (= 9001 (get (:tempids (d/transact! c [[:db/add -1 :person/key "same"]])) -1)))
    (let [previous (d/db c)]
      (d/transact! c [b [:db/retract 9001 :person/key "same"]])
      (assert (= 9001 (d/lookup-ref previous [:person/key "same"])))
      (assert (= 9002 (d/lookup-ref (d/db c) [:person/key "same"]))))
    (assert (= :unique-value-conflict (rejected c [a [:db/retract 9002 :person/key "same"] b])))
    (disk/checkpoint! (:store c))
    (d/close! c)
    (let [reopened (open)]
      (try
        (assert (= :unique-value-conflict (rejected reopened [a])))
        (assert (= 9002 (d/lookup-ref (d/db reopened) [:person/key "same"])))
        (finally (d/close! reopened))))
    (finally (d/close! c) (ec.io.fs/rm-rf p) (ec.io.fs/rm-rf (str p ".blobs")))))

;; Value uniqueness never upserts. A conflict within a batch reports all
;; distinct participants, even when one entity repeats its claim.
(let [c (d/connect [{:db/ident :code/a :db/valueType :db.type/long :db/unique :db.unique/value}
                    {:db/ident :code/b :db/valueType :db.type/long :db/unique :db.unique/value}])
      a [:db/add 9001 :code/a 10] b [:db/add 9002 :code/a 10] other [:db/add 9002 :code/b 10]]
  (try
    (let [bad (try (d/transact! c [a other a b [:db/add 9003 :code/a 10]]) nil
                   (catch e (:problems (ex-data e))))]
      (assert (= 4 (count bad)))
      (assert (= [9001 9002 9003] (:claimed-by (first bad)))))
    (d/transact! c [a a other])
    (assert (= :unique-value-conflict (rejected c [b])))
    (assert (= 9001 (d/lookup-ref (d/db c) [:code/a 10])))
    (assert (= 9002 (d/lookup-ref (d/db c) [:code/b 10])))
    (finally (d/close! c))))
