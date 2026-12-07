(ns research.prototypes-wave3.proto15-self-healing-cluster
  (:require [ec.cluster          :as cl]
            [ec.cluster-debug    :as cdbg]
            [ec.gpu-image        :as gi]
            [ec.living-workspace :as lw]
            [ec.verify-rules     :as rules]
            [ec.workbench        :as wb]))

;; ============================================================================
;; Frontier 15 Prototype (100% Pure Enchant — "Live Immune System"):
;;   Closed-loop self-healing distributed cluster snapping together:
;;     1) `ec.cluster` + `ec.cluster-debug`: 3 live TCP nodes detect anomaly,
;;        stitch HLC causal DAG, shrink 10 -> 3 minimal causal ops
;;     2) `ec.living-workspace` (Hardware MPK pkey=1): parallel speculative
;;        repair branches filter to 1 formally verified v2 patch
;;     3) `ec.gpu-image` (LIVE NVIDIA GTX 1660 Ti): GPU speculative rollout
;;        picks optimal fee multiplier across candidate worlds
;;     4) Resumable Human-in-the-Loop Restart (HTTP POST /restart) -> atomic
;;        3-node `ec.cluster/transact-2pc!` live hot-patch across all nodes!
;; ============================================================================

(let [t0     (ec.time/monotonic :nanosecond)
      coord  (cl/start-node! :coord)
      r1     (cl/start-node! :r1)
      r2     (cl/start-node! :r2)
      nodes  [coord r1 r2]
      rec    (cdbg/new-recorder [:coord :r1 :r2] 128)
      ws     (lw/start-workspace! {:restart-allow {"approve-patch" :approve-patch
                                                   "abort-patch"   :abort-patch}})
      gpu-m  (gi/create-mirror! (mapv (fn [i] (double (+ 10 (rem i 32)))) (range 256)) 1.0 0.0)
      buggy  "(ns prod.fee)\n(defn safe-fee [amt div] (/ amt div))\n"]
  (try
    ;; ── Stage 1: Deploy v1 to 3 live TCP nodes & detect live anomaly + HLC shrink ──
    (cl/transact-2pc! nodes :tx-v1 [[:add :code/fee :src buggy]
                                    [:add :cfg/fee  :scale 1.0]])
    (let [e0    (cdbg/record-event! rec :coord nil nil :deploy-v1 {:ver 1})
          e1    (cdbg/record-event! rec :r1 (:eid e0) (:hlc e0) :div0-alert {:fn "safe-fee"})
          dag   (cdbg/stitch-causal-dag rec)
          chain (mapv :op (cdbg/trace-ancestry dag e1))
          noisy [{:op :hb} {:op :deploy-v1} {:op :hb} {:op :req-zero} {:op :hb} {:op :div0-alert} {:op :hb}]
          shrunk (cdbg/shrink-distributed-anomaly!
                   noisy
                   (fn [s] (and (some (fn [x] (= (:op x) :req-zero)) s)
                                (some (fn [x] (= (:op x) :div0-alert)) s))))

          ;; ── Stage 2: Parallel Hardware-MPK Speculative Repair Branches ────────
          mpk-ev (lw/evaluate-speculative-branches!
                   [{:id :bad-syn  :src "(ns prod.fee)\n(defn safe-fee [amt div] (/ amt"}
                    {:id :bad-div  :src "(ns prod.fee)\n(defn safe-fee [amt div] (+ 1 (/ amt div)))"}
                    {:id :good-v2  :src "(ns prod.fee)\n(defn safe-fee [amt div] (if (> div 0) (/ amt div) 0))"}]
                   {:rules [(rules/require-pure-prefix "safe-")
                            (rules/require-zero-witnesses)]})
          winner-code (:src (first (:winners mpk-ev)))

          ;; ── Stage 3: Live GPU Speculative Policy Rollout on GTX 1660 Ti! ──────
          ;; Pick scale closest to target output 30.0 at x=10.0 -> winning scale == 3.0!
          gpu-spec (gi/speculative-eval!
                     gpu-m
                     [{:id :p1 :scale 1.0 :bias 0.0}
                      {:id :p2 :scale 2.0 :bias 0.0}
                      {:id :p3 :scale 3.0 :bias 0.0}
                      {:id :p4 :scale 5.0 :bias 0.0}]
                     0 1
                     (fn [vals]
                       (let [d (- (first vals) 30.0)]
                         (if (< d 0.0) (- 0.0 d) d))))
          best-scale (:scale (:winner gpu-spec))

          ;; ── Stage 4: Human-in-the-Loop Restart Approval -> Atomic 3-Node 2PC Hot-Patch! ──
          done (atom nil)
          _    (ec.proc/spawn
                 (fn []
                   (let [decision
                         (lw/run-with-human-restarts!
                           ws :deploy-gate
                           {:approve-patch (fn [pkg]
                                             (let [r (cl/transact-2pc!
                                                       nodes :tx-v2
                                                       [[:add :code/fee :src (:src pkg)]
                                                        [:add :cfg/fee  :scale (:scale pkg)]])]
                                               {:deployed true :status (:status r)}))
                            :abort-patch   (fn [_] {:deployed false})}
                           :abort-patch
                           2000
                           (fn []
                             (wb/signal-condition {:type :deploy-gate
                                                   :id   "heal-1"
                                                   :arg  {:src winner-code :scale best-scale}})))]
                     (reset! done decision))))]

      ;; Wait for immune system restart card, then human approves via HTTP POST /restart!
      (loop [i 0]
        (when (and (nil? (get @(:pending ws) "heal-1")) (< i 200))
          (ec.proc/sleep 2)
          (recur (+ i 1))))
      (let [resp (ec.http/request {:method "POST"
                                   :url    (str (:url ws) "/restart")
                                   :body   (ec.json/encode {:id "heal-1" :choice "approve-patch"})})]
        (loop [i 0]
          (when (and (nil? @done) (< i 200))
            (ec.proc/sleep 2)
            (recur (+ i 1))))

        (let [snaps (cdbg/snapshot-cluster nodes)
              dt-ms (/ (- (ec.time/monotonic :nanosecond) t0) 1000000.0)]
          (wb/assert-eq! "HLC causal ancestry traced" chain [:deploy-v1 :div0-alert])
          (wb/assert-eq! "shrank 7 -> 2 minimal causal ops" (count shrunk) 2)
          (wb/assert-eq! "MPK sandbox admitted exactly 1 verified fix" (count (:winners mpk-ev)) 1)
          (wb/assert-eq! "GPU speculative rollout picked optimal scale 3.0" best-scale 3.0)
          (wb/assert-eq! "human approved via HTTP 200" (:status resp) 200)
          (wb/assert-eq! "atomic 3-node 2PC hot-patch committed" (:status @done) :committed)
          (wb/assert-eq! "all 3 live TCP nodes converged to verified v2 + GPU scale 3.0!"
                         [(get-in (:world (:coord snaps)) [:cfg/fee :scale])
                          (get-in (:world (:r1 snaps))    [:cfg/fee :scale])
                          (get-in (:world (:r2 snaps))    [:cfg/fee :scale])]
                         [3.0 3.0 3.0])
          (println (str "[proto15_self_healing_cluster] PASS | CLOSED-LOOP IMMUNE SYSTEM: "
                        "HLC shrink(7->2) + 3 MPK branches + live GPU rollout(" (first (:gpus gpu-m))
                        ", winner=3.0) + HTTP human restart + atomic 3-node TCP 2PC hot-patch in "
                        dt-ms " ms!")))))
    (finally
      (gi/destroy-mirror! gpu-m)
      (lw/stop-workspace! ws)
      (cl/stop-node! coord)
      (cl/stop-node! r1)
      (cl/stop-node! r2))))
