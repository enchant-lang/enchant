(ns test.ec.runtime.self-healing-immune-test
  (:require [ec.runtime.cluster          :as cl]
            [ec.runtime.cluster.trace    :as cdbg]
            [ec.compute.gpu.mirror        :as gi]
            [ec.runtime.cluster.recovery           :as imm]
            [ec.dev.live.workspace :as lw]
            [ec.dev.check.verify.rules     :as rules]))

;; ============================================================================
;; Frontier 15 Production Test (100% Pure Enchant):
;;   `ec.runtime.cluster.recovery` — Closed-Loop Self-Healing Autonomous Distributed Cluster:
;;     1) HLC causal DAG + deterministic schedule shrink (`diagnose-and-shrink`)
;;     2) Hardware-MPK sandboxed speculative repair filtering (`verify-candidates-mpk!`)
;;     3) Live GPU speculative policy rollout (`select-policy-on-gpu!`)
;;     4) Resumable human-in-the-loop HTTP approval -> atomic 3-node 2PC hot-patch!
;; ============================================================================

(let [coord (cl/start-node! :coord)
      r1    (cl/start-node! :r1)
      r2    (cl/start-node! :r2)
      nodes [coord r1 r2]
      rec   (cdbg/new-recorder [:coord :r1 :r2] 128)
      ws    (lw/start-workspace! {:restart-allow {"approve-patch" :approve-patch
                                                  "abort-patch"   :abort-patch}})
      gpu-m (gi/create-mirror! (mapv (fn [i] (double (+ 10 (rem i 32)))) (range 256)) 1.0 0.0)]
  (try
    (cl/transact-2pc! nodes :tx-v1 [[:add :code/fee :src "(ns prod.fee)\n(defn safe-fee [a d] (/ a d))\n"]
                                    [:add :cfg/fee  :scale 1.0]])
    (let [e0   (cdbg/record-event! rec :coord nil nil :deploy-v1 {:ver 1})
          e1   (cdbg/record-event! rec :r1 (:eid e0) (:hlc e0) :div0-alert {:fn "safe-fee"})
          diag (imm/diagnose-and-shrink
                 rec e1
                 [{:op :hb} {:op :deploy-v1} {:op :hb} {:op :req-zero} {:op :hb} {:op :div0-alert}]
                 (fn [s] (and (some (fn [x] (= (:op x) :req-zero)) s)
                              (some (fn [x] (= (:op x) :div0-alert)) s))))
          mpk  (imm/verify-candidates-mpk!
                 [{:id :bad-syn :src "(ns prod.fee)\n(defn safe-fee [a d] (/ a"}
                  {:id :bad-div :src "(ns prod.fee)\n(defn safe-fee [a d] (+ 1 (/ a d)))"}
                  {:id :good-v2 :src "(ns prod.fee)\n(defn safe-fee [a d] (if (> d 0) (/ a d) 0))"}]
                 [(rules/require-pure-prefix "safe-")
                  (rules/require-zero-witnesses)])
          gpu  (imm/select-policy-on-gpu!
                 gpu-m
                 [{:id :p1 :scale 1.0 :bias 0.0}
                  {:id :p2 :scale 3.0 :bias 0.0}
                  {:id :p3 :scale 5.0 :bias 0.0}]
                 0 1
                 (fn [vals]
                   (let [d (- (first vals) 30.0)]
                     (if (< d 0.0) (- 0.0 d) d))))
          done (atom nil)
          _    (ec.runtime.process/spawn
                 (fn []
                   (reset! done
                           (imm/propose-human-gated-patch!
                             ws nodes "immune-1" :tx-v2
                             [[:add :code/fee :src (:src (first (:winners mpk)))]
                              [:add :cfg/fee  :scale (:scale (:winner gpu))]]
                             2000))))]

      ;; Wait for pending card & approve via live HTTP POST /restart
      (loop [i 0]
        (when (and (nil? (get @(:pending ws) "immune-1")) (< i 200))
          (ec.runtime.process/sleep 2)
          (recur (+ i 1))))
      (let [resp (ec.http/request {:method "POST"
                                   :url    (str (:url ws) "/restart")
                                   :body   (ec.data.codec.json/encode {:id "immune-1" :choice "approve-patch"})})]
        (loop [i 0]
          (when (and (nil? @done) (< i 200))
            (ec.runtime.process/sleep 2)
            (recur (+ i 1))))
        (let [snaps (cdbg/snapshot-cluster nodes)]
          (assert (= (:ancestry diag) [:deploy-v1 :div0-alert]))
          (assert (= (count (:shrunk diag)) 2))
          (assert (= (count (:winners mpk)) 1))
          (assert (= (:scale (:winner gpu)) 3.0))
          (assert (= (:status resp) 200))
          (assert (= (:status @done) :committed))
          (assert (= (get-in (:world (:coord snaps)) [:cfg/fee :scale]) 3.0))
          (assert (= (get-in (:world (:r2 snaps))    [:cfg/fee :scale]) 3.0))
          (println "ALL self_healing_immune_test checks passed!"
                   {:gpu (first (:gpus gpu-m)) :scale (:scale (:winner gpu))}))))
    (finally
      (gi/destroy-mirror! gpu-m)
      (lw/stop-workspace! ws)
      (cl/stop-node! coord)
      (cl/stop-node! r1)
      (cl/stop-node! r2))))
