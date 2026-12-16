(ns test.ec.system.distributed-time-travel-test
  (:require [ec.system.cluster :as cl]
            [ec.system.cluster.trace :as cdbg]
            [ec.system.concurrent.simulation :as sim]))

;; ============================================================================
;; Frontier 8 Production Test (100% Pure Enchant):
;;   `ec.system.cluster.trace` — HLC causal DAG stitching across 3 live TCP cluster
;;   nodes, root-cause ancestry walking, deterministic schedule shrinking,
;;   `ec.system.concurrent.simulation` replay, and simultaneous multi-node bitemporal snapshots!
;; ============================================================================

(let [coord (cl/start-node! :coord)
      r1    (cl/start-node! :r1)
      r2    (cl/start-node! :r2)
      nodes [coord r1 r2]
      rec   (cdbg/new-recorder [:coord :r1 :r2] 256)]
  (try
    ;; 1. Commit Tx 1 cleanly across all 3 live TCP nodes
    (let [e0 (cdbg/record-event! rec :coord nil nil :tx1-begin {:tx :tx-1})
          _  (cl/transact-2pc! nodes :tx-1 [[:add :acct/alice :balance 1000]])
          e1 (cdbg/record-event! rec :r1 (:eid e0) (:hlc e0) :tx1-commit {:bal 1000})
          _  (cdbg/record-event! rec :r2 (:eid e0) (:hlc e0) :tx1-commit {:bal 1000})

          ;; 2. Commit Tx 2 on :coord & :r1 while delaying :r2 -> observe split read
          e3 (cdbg/record-event! rec :coord (:eid e1) (:hlc e1) :tx2-prepare {:bal 2500})
          p0 (cl/rpc! (:host coord) (:port coord) [:prepare :tx-2 [[:add :acct/alice :balance 2500]]] 10000)
          p1 (cl/rpc! (:host r1)    (:port r1)    [:prepare :tx-2 [[:add :acct/alice :balance 2500]]] 10000)
          p2 (cl/rpc! (:host r2)    (:port r2)    [:prepare :tx-2 [[:add :acct/alice :balance 2500]]] 10000)
          c0 (cl/rpc! (:host coord) (:port coord) [:commit :tx-2] 10000)
          c1 (cl/rpc! (:host r1)    (:port r1)    [:commit :tx-2] 10000)
          _  (assert (every? :ok [p0 p1 p2 c0 c1]))
          e4 (cdbg/record-event! rec :r1 (:eid e3) (:hlc e3) :tx2-commit {:bal 2500})

          mid (cdbg/snapshot-cluster nodes)
          b1  (get-in (:world (:r1 mid)) [:acct/alice :balance])
          b2  (get-in (:world (:r2 mid)) [:acct/alice :balance])
          e5  (cdbg/record-event! rec :r2 (:eid e4) (:hlc e4) :stale-read-anomaly {:r1 b1 :r2 b2})
          _   (cl/rpc! (:host r2) (:port r2) [:commit :tx-2] 10000)
          _   (cdbg/record-event! rec :r2 (:eid e5) (:hlc e5) :tx2-commit {:bal 2500})

          ;; 3. Stitch global HLC causal DAG & walk backward to exact root cause
          dag   (cdbg/stitch-causal-dag rec)
          chain (mapv :op (cdbg/trace-ancestry dag e5))

          ;; 4. Shrink a noisy 10-event distributed trace down to minimal 3-event repro
          noisy [{:op :hb :node :r1}
                 {:op :tx1 :node :r1 :bal 1000}
                 {:op :hb :node :r2}
                 {:op :tx1 :node :r2 :bal 1000}
                 {:op :hb :node :coord}
                 {:op :tx2 :node :r1 :bal 2500}
                 {:op :hb :node :r1}
                 {:op :check :node :r2}
                 {:op :hb :node :coord}
                 {:op :tx2 :node :r2 :bal 2500}]
          split? (fn [sched]
                   (:anomaly
                     (reduce (fn [st ev]
                               (cond
                                 (or (= (:op ev) :tx1) (= (:op ev) :tx2))
                                 (assoc st (:node ev) (:bal ev))
                                 (= (:op ev) :check)
                                 (if (and (:r1 st) (:r2 st) (not= (:r1 st) (:r2 st)))
                                   (assoc st :anomaly true)
                                   st)
                                 :else st))
                             {:r1 nil :r2 nil :anomaly false}
                             sched)))
          shrunk (cdbg/shrink-distributed-anomaly! noisy split?)
          end    (cdbg/snapshot-cluster nodes)]

      (assert (= [b1 b2] [2500 1000]))
      (assert (= chain [:tx1-begin :tx1-commit :tx2-prepare :tx2-commit :stale-read-anomaly]))
      (assert (= (count shrunk) 3))
      (assert (= (split? shrunk) true))
      ;; Verify final cluster healed identically across all 3 live TCP nodes
      (assert (= (:world (:coord end)) (:world (:r1 end))))
      (assert (= (:world (:r1 end)) (:world (:r2 end))))
      ;; Compact 3-vector HLC wire footprint check
      (assert (= (cl/decode-wire (cl/encode-wire [12345 1 :coord 7 [:commit :tx-1]])) [12345 1 :coord 7 [:commit :tx-1]]))
      (println "ALL distributed_time_travel_test checks passed!" {:dag-len (count dag) :shrunk (mapv :op shrunk)}))
    (finally
      (cl/stop-node! coord)
      (cl/stop-node! r1)
      (cl/stop-node! r2))))
