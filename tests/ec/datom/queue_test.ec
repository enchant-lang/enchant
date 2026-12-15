(ns ec.datom.queue-test
  (:require [proc.queue :as incumbent] [datom.queue :as common] [datom :as d]))

;; Only the SDK owns the dispatch policy. Both entry points use the same claim and settlement facts.
(let [c (d/connect incumbent/SCHEMA)
      read-job (fn [] (d/entity (d/db c) [:job/id "interop"]))]
  (try
    (d/transact! c [{:db/id -1 :job/id "interop" :job/server "orders" :job/state :queued :job/attempts 0}])
    (let [a (incumbent/claim! c (read-job) 10 5)
          live (incumbent/claim! c (read-job) 14 5)
          tx (common/claim-tx (read-job) 15 5)
          _ (d/transact! c tx)
          b (read-job)
          commit (fn [j] (common/commit-attempt! c (fn [] 16) j [[:db/add (:db/id b) :job/state :done]]))]
      (assert (and a (not live) (not= (:job/attempt-id a) (:job/attempt-id b))))
      (assert (= incumbent/SCHEMA common/schema))
      (assert (not (common/owns-attempt? b a 16)))
      (assert (common/owns-attempt? b b 16))
      (assert (= :refused (:status (commit a))))
      (assert (= :committed (:status (commit b))))
      (assert (= {:job/protocol 1 :job/state :done :job/attempts 2}
                 (select-keys (read-job) [:job/protocol :job/state :job/attempts]))))
    (finally (d/close! c))))
