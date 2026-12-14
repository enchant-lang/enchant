(ns test.ec.system.distributed-cluster-test
  (:require [ec.system.cluster :as cl]))

;; ============================================================================
;; Frontier 4 Production Test (100% Pure Enchant):
;;   Multi-node live TCP cluster + projected 2PC (both atomic commit AND
;;   validator-veto abort rollback) + 100-seed `ec.system.concurrent.simulation` partition chaos fuzzing
;; ============================================================================

;; 1. Verify deadlock-free Endpoint Projection for 3-node 2PC
(let [proj (cl/two-pc-projection :coord [:r1 :r2])]
  (assert (= (count proj) 3))
  (assert (= (:tag (first (:coord proj))) :prepare))
  (assert (= (:tag (first (:r1 proj))) :prepare))
  (assert (= (:tag (first (:r2 proj))) :prepare)))

;; 2. Boot 3 live TCP cluster nodes; :r2 enforces non-negative balance invariant
(let [non-neg? (fn [datoms _world]
                 (reduce (fn [ok d]
                           (and ok (or (not= (nth d 2) :balance)
                                       (>= (nth d 3) 0))))
                         true
                         datoms))
      coord (cl/start-node! :coord)
      r1    (cl/start-node! :r1)
      r2    (cl/start-node! :r2 {:validate-fn non-neg?})
      nodes [coord r1 r2]]
  (try
    ;; 3. Valid 2PC transaction commits atomically across all 3 live TCP nodes
    (let [r-ok (cl/transact-2pc!
                 nodes
                 :tx-1
                 [[:add :acct/alice :balance 1000]
                  [:add :acct/bob   :balance 500]])
          s0 (cl/snapshot! coord)
          s1 (cl/snapshot! r1)
          s2 (cl/snapshot! r2)]
      (assert (= (:status r-ok) :committed))
      (assert (= (:world s0) (:world s1)))
      (assert (= (:world s1) (:world s2)))
      (assert (= (get-in (:world s2) [:acct/alice :balance]) 1000))
      (assert (= (:prepared s0) 0)))

    ;; 4. Invalid 2PC transaction vetoed by :r2 rolls back cleanly on ALL 3 nodes
    (let [r-no (cl/transact-2pc!
                 nodes
                 :tx-2
                 [[:add :acct/alice :balance -999]])
          s0 (cl/snapshot! coord)
          s1 (cl/snapshot! r1)
          s2 (cl/snapshot! r2)]
      (assert (= (:status r-no) :aborted) "vetoed 2PC must abort cluster-wide")
      (assert (= (:prepared s0) 0) "coord prepared staging buffer must be rolled back")
      (assert (= (:prepared s1) 0) "r1 prepared staging buffer must be rolled back")
      (assert (= (get-in (:world s0) [:acct/alice :balance]) 1000) "world must remain untouched")
      (assert (= (:world s0) (:world s2))))

    ;; 5. Deterministic 100-seed adversarial 25%-drop + jitter + reload partition fuzzing
    (let [fuzz (cl/simulate-partition 100)]
      (assert (= (:ok fuzz) true) "100/100 adversarial partition seeds must converge"))

    (println "ALL distributed_cluster_test checks passed!")
    (finally
      (cl/stop-node! coord)
      (cl/stop-node! r1)
      (cl/stop-node! r2))))

(let [node (cl/start-node! :worker)
      call (fn [msg] (:ok (cl/rpc! (:port node) msg)))
      edits [[:add :acct :balance 7]]]
  (try
    (assert (= [:vote-yes :worker :t] (call [:prepare :t edits])))
    (assert (= :uncertain (:status (cl/transact-2pc! [node] :t [[:add :acct :balance 99]]))))
    (assert (= 1 (:prepared (cl/snapshot! node))))
    (let [ack (call [:commit :t])
          current (cl/snapshot! node)]
      (assert (= :committed (first ack)))
      (assert (= ack (call [:commit :t]) (call [:abort :t])))
      (assert (= :uncertain (:status (cl/transact-2pc! [node] :t edits))))
      (assert (= current (cl/snapshot! node))))
    (finally (cl/stop-node! node))))
