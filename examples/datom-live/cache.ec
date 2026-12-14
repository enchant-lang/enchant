(ns example.cache (:require [datom :as d] [datom.query.live :as live]))
(def c (d/connect [{:db/ident :amount :db/valueType :db.type/long}
                   {:db/ident :note :db/valueType :db.type/string}]))
(def q '[:find ?e ?amount :where [?e :amount ?amount] [(> ?amount 10)]])
(try
  (let [read (live/reader c 2)]
    (d/transact! c [{:db/id 5 :amount 12}])
    (let [first-view (read q 0) floor (:basis first-view)]
      (println "On demand" first-view)
      (assert (try (read q (inc floor)) false (catch e (= :lagging (:reason (ex-data e))))))
      (d/transact! c [{:db/id 5 :note "irrelevant"}])
      (let [warm (read q floor)]
        (assert (= :reuse (:method warm)))
        (println "Unrelated edit" warm))
      (d/transact! c [{:db/id 5 :amount 6}])
      (let [changed (read q floor)]
        (assert (= #{} (:rows changed)))
        (assert (= :delta (:method changed)))
        (println "Below threshold" changed))))
  (finally (d/close! c)))
