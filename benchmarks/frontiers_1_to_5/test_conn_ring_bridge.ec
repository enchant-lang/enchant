(ns bench.test-conn-ring-bridge
  "Track C: End-to-end test of `datom.store.slab/publish-tx-report!` + `attach-conn-ring!`
   bridging live `datom.conn` commits directly into `/dev/shm` lock-free Δ-Ring."
  (:require [datom.conn :as conn]
            [datom.store.slab :as slab]))

(let [ring-path "/dev/shm/ec_conn_bridge_test.ring"
      c (conn/connect [{:db/ident :task/title :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
                       {:db/ident :task/score :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}])
      ring (slab/ring-create ring-path 256)
      obs (slab/ring-attach ring-path)
      tx (conn/transact! c [{:db/id -1 :task/title "Ship AVX2" :task/score 420}
                            {:db/id -2 :task/title "Ship Ring" :task/score 580}])
      _ (slab/publish-tx-report! ring tx #{:task/score})
      polled (slab/ring-poll! obs 0)]
  (if (= (:count polled) 2)
    (println (str "[PASS] datom.conn -> /dev/shm Δ-Ring streamed "
                  (:count polled) " live commits (cursor=" (:cursor polled) ") with 0 sockets / 0 JSON!"))
    (throw (str "Expected 2 deltas in ring, got: " polled))))
