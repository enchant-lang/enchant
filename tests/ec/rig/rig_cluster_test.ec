;; tests/ec/rig/rig_cluster_test.ec — Real multi-node TCP distributed `rig` tests
;; (node & role placement, dynamic zero-code-change join-node!/leave-node!,
;; Biscuit-verified remote refs & :view caps, choreography 2PC atomic
;; cluster-sync! commit & veto-abort, cluster signals, and node-loss partition).

(ns ec.rig.rig-cluster-test
  (:require [auth.biscuit.crypto :as bc]
            [rig :as r]
            [rig.cluster :as cluster]))

(defn- assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(r/defsignal :test.cluster/drain {:order :reverse})

(let [db-starts (atom 0)
      api-reloads (atom 0)
      mk-cluster-cfg
      (fn [api-banner worker-batch]
        {:db {:rig/node :data-1
              :rig/start (fn [_]
                           (swap! db-starts inc)
                           {:mode :read-write :rows (atom {"k1" "v1"})})
              :rig/view (fn [inst cap-spec _]
                          (case cap-spec
                            :read-only (assoc inst :mode :read-only)
                            :forbidden :denied
                            inst))
              :rig/rpc {:read (fn [inst args _ctx]
                                (get @(:rows inst) (:key args)))
                        :write (fn [inst args _ctx]
                                 (if (= :read-only (:mode inst))
                                   (throw "read-only capability cannot write")
                                   (do
                                     (swap! (:rows inst) assoc (:key args) (:val args))
                                     :written)))}
              :rig/health (fn [_] :healthy)
              :rig/signals {:test.cluster/drain (fn [_ _ _] :data-drained)}}

         :api {:rig/node :api-1
               :banner api-banner
               :db (r/cap :db :read-only)
               :worker (r/ref :worker)
               :rig/start (fn [{:keys [banner db worker]}]
                            {:banner banner :db db :worker worker})
               :rig/reload (fn [inst new-c _old-c]
                             (swap! api-reloads inc)
                             (assoc inst :banner (:banner new-c)))
               :rig/health (fn [_] :healthy)
               :rig/signals {:test.cluster/drain (fn [_ _ _] :api-drained)}}

         ;; Role-placed component: any node joining with {:role :worker} runs it automatically!
         :worker {:rig/role :worker
                  :rig/schema {:batch :int :db :any}
                  :batch worker-batch
                  :db (r/ref :db)
                  :rig/start (fn [{:keys [batch db]}]
                               {:batch batch :db db})
                  :rig/rpc {:ping-worker (fn [inst _args ctx]
                                           {:node (:node ctx) :batch (:batch inst)})
                            :fetch-via-db (fn [inst args ctx]
                                            (let [v (:ok (r/call-remote! (:db inst) :read {:key (:key args)}))]
                                              {:worker-node (:node ctx) :value v}))}
                  :rig/health (fn [_] :healthy)
                  :rig/signals {:test.cluster/drain (fn [_ _ _] :worker-drained)}}})
      cl (r/start-cluster! (mk-cluster-cfg "v1" 10)
                           {:nodes {:data-1 {:role :data}
                                    :api-1 {:role :api}
                                    :worker-1 {:role :worker}}})]
  (try
    ;; 1. Verify 3 distinct TCP nodes booted with live peers
    (assert-eq! "3 cluster nodes started"
                (set (keys (cluster/cluster-nodes cl)))
                #{:data-1 :api-1 :worker-1})
    (let [h (r/status cl)]
      (assert-eq! "all 3 nodes healthy over TCP" (:healthy? h) true))

    ;; 2. Cross-node RPC + Ed25519 Biscuit + :read-only capability enforcement!
    (let [api-inst (r/instance cl :api-1 :api)
          wrk-inst (r/instance cl :worker-1 :worker)
          api-db (:db api-inst)
          wrk-db (:db wrk-inst)]
      (assert-eq! "api received remote proxy" (:rig/remote? api-db) true)
      (assert-eq! "api remote read succeeds"
                  (:ok (r/call-remote! api-db :read {:key "k1"}))
                  "v1")
      ;; :api-1 holds :read-only cap -> remote :write rejected on :data-1!
      (let [denied-w (r/call-remote! api-db :write {:key "k2" :val "hack"})]
        (assert-eq! "api read-only cap blocks remote write" (:error denied-w) :rpc-exception))
      ;; :worker-1 holds full ref -> remote :write succeeds and :api-1 reads the new value!
      (assert-eq! "worker remote write succeeds"
                  (:ok (r/call-remote! wrk-db :write {:key "k2" :val "v2"}))
                  :written)
      (assert-eq! "api reads value written by worker across nodes"
                  (:ok (r/call-remote! api-db :read {:key "k2"}))
                  "v2")

      ;; Forged Biscuit signed by attacker key is rejected cryptographically!
      (let [attacker-kp (bc/keypair)
            forged-proxy (cluster/make-remote-proxy
                          (get (cluster/cluster-peers cl) :data-1)
                          {:node :data-1 :key :db :consumer :evil :root-priv (:private attacker-kp)})
            res (r/call-remote! forged-proxy :read {:key "k1"})]
        (assert-eq! "forged Biscuit rejected over TCP" (:error res) :unauthorized)
        (assert-eq! "forged Biscuit reason" (:reason res) :invalid-signature)))

    ;; 3. Dynamic zero-code-change scale-out: join :worker-2 with {:role :worker}!
    ;;    Existing :api-1 immediately discovers & routes to BOTH :worker-1 and :worker-2!
    (let [api-wrk (:worker (cluster/node-instance cl :api-1 :api))]
      (assert-eq! "initially 1 worker target" (cluster/proxy-targets api-wrk) [:worker-1])
      (r/join-node! cl :worker-2 {:role :worker})
      (assert-eq! "4 live nodes after dynamic join"
                  (set (keys (cluster/cluster-nodes cl)))
                  #{:data-1 :api-1 :worker-1 :worker-2})
      ;; Existing :api-1 proxy sees :worker-2 immediately with ZERO restarts or code changes!
      (assert-eq! "api proxy sees both workers dynamically"
                  (cluster/proxy-targets api-wrk)
                  [:worker-1 :worker-2])
      ;; Round-robin hits both :worker-1 and :worker-2 over live TCP!
      (let [r1 (r/call-remote! api-wrk :ping-worker {})
            r2 (r/call-remote! api-wrk :ping-worker {})]
        (assert-eq! "round-robin hit both workers"
                    (set [(:node (:ok r1)) (:node (:ok r2))])
                    #{:worker-1 :worker-2}))
      ;; Broadcast reaches every worker replica
      (let [bcast (cluster/broadcast-remote! api-wrk :ping-worker {})]
        (assert-eq! "broadcast reached both workers" (set (keys bcast)) #{:worker-1 :worker-2}))
      ;; Dynamically joined :worker-2 also has working cross-node proxy to :data-1!
      (let [w2-db (:db (r/instance cl :worker-2 :worker))]
        (assert-eq! "worker-2 reads from data-1" (:ok (r/call-remote! w2-db :read {:key "k2"})) "v2"))

      ;; Multi-hop cross-node HLC causal tracing: :api-1 -> :worker-N -> :data-1 -> :worker-N -> :api-1!
      (let [api-wrk (:worker (r/instance cl :api-1 :api))
            hop (r/call-remote! api-wrk :fetch-via-db {:key "k2"})
            worker-node (get-in hop [:ok :worker-node])
            chain (r/explain cl (:trace-eid hop))
            nodes-in-chain (set (map :node chain))
            hlc-keys (mapv (fn [e] (+ (* (nth (:hlc e) 0) 100000) (nth (:hlc e) 1))) chain)]
        (assert-eq! "3-hop RPC returned value from :data-1" (get-in hop [:ok :value]) "v2")
        (assert-eq! "causal ancestry spans all 3 cluster nodes!"
                    nodes-in-chain
                    #{:api-1 worker-node :data-1})
        (assert-eq! "HLCs strictly non-decreasing along cross-node chain"
                    hlc-keys
                    (vec (sort hlc-keys))))

      ;; Remote component freeze & thaw over TCP: frozen :db rejects incoming RPCs with {:error :frozen}!
      (let [api-db (:db (r/instance cl :api-1 :api))
            fr (r/freeze! cl :data-1 :db {:reason :maintenance})
            blocked (r/call-remote! api-db :read {:key "k2"})
            th (r/thaw! cl :data-1 :db)
            resumed (r/call-remote! api-db :read {:key "k2"})]
        (assert-eq! "remote freeze! ok" (:ok fr) true)
        (assert-eq! "incoming RPC rejected while remote component frozen" (:error blocked) :frozen)
        (assert-eq! "remote thaw! ok" (:ok th) true)
        (assert-eq! "RPC succeeds again after remote thaw!" (:ok resumed) "v2")))

    ;; 4. Atomic 2PC cluster-sync! across ALL 4 nodes (including dynamically joined :worker-2!)
    (let [sync1 (r/sync! cl (mk-cluster-cfg "v2" 25))]
      (assert-eq! "2PC valid sync committed across 4 nodes" (:status sync1) :committed)
      (assert-eq! ":db never restarted during cluster sync" @db-starts 1)
      (assert-eq! ":api hot-reloaded in place" @api-reloads 1)
      (assert-eq! ":api updated to v2" (:banner (r/instance cl :api-1 :api)) "v2")
      (assert-eq! ":worker-1 updated to batch 25" (:batch (r/instance cl :worker-1 :worker)) 25)
      (assert-eq! "dynamically joined :worker-2 updated to batch 25"
                  (:batch (r/instance cl :worker-2 :worker)) 25))

    ;; 5. Dynamic scale-in: leave-node! :worker-2 cleanly removes it from live routing!
    (r/leave-node! cl :worker-2)
    (let [api-wrk (:worker (r/instance cl :api-1 :api))]
      (assert-eq! "api proxy routes only to :worker-1 after leave"
                  (cluster/proxy-targets api-wrk)
                  [:worker-1]))

    ;; 6. Atomic 2PC veto & abort: schema violation on :worker-1 aborts ALL nodes (zero split-brain!)
    (let [sync-bad (r/sync! cl (mk-cluster-cfg "v3-should-abort" "NOT-AN-INT"))]
      (assert-eq! "2PC invalid sync aborted" (:status sync-bad) :aborted)
      (assert-eq! ":api remained at v2 after 2PC abort"
                  (:banner (r/instance cl :api-1 :api))
                  "v2"))

    ;; 7. Cluster-wide custom signal broadcast over TCP
    (let [dr (r/signal! cl :test.cluster/drain)]
      (assert-eq! "cluster drain ok" (:ok dr) true)
      (assert-eq! "data-1 drained" (get-in dr [:nodes :data-1 :results :db]) :data-drained)
      (assert-eq! "api-1 drained" (get-in dr [:nodes :api-1 :results :api]) :api-drained)
      (assert-eq! "worker-1 drained" (get-in dr [:nodes :worker-1 :results :worker]) :worker-drained))

    ;; 8. Node loss / partition: stop :data-1 -> health detects, RPC fails closed, 2PC aborts!
    (cluster/stop-node! (get (cluster/cluster-nodes cl) :data-1))
    (let [h2 (cluster/cluster-health cl 300)
          api-db (:db (r/instance cl :api-1 :api))
          rpc-down (r/call-remote! api-db :read {:key "k1"} 300)
          sync-down (r/sync! cl (mk-cluster-cfg "v4-during-partition" 30) {:timeout-ms 300})]
      (assert-eq! "cluster unhealthy when :data-1 down" (:healthy? h2) false)
      (assert-eq! ":data-1 marked unreachable" (get-in h2 [:nodes :data-1 :reachable?]) false)
      (assert-eq! ":api-1 still reachable" (get-in h2 [:nodes :api-1 :reachable?]) true)
      (assert-eq! "remote RPC fails closed when node down" (:error rpc-down) :node-unreachable)
      (assert-eq! "2PC aborts cleanly during partition" (:status sync-down) :aborted)
      (assert-eq! ":api-1 unchanged after partitioned 2PC abort"
                  (:banner (r/instance cl :api-1 :api))
                  "v2"))
    (finally
      (r/stop! cl))))

(println "ALL rig.cluster (multi-node TCP, dynamic join/leave, Biscuit RPC, HLC trace, remote freeze, 2PC sync, partition) tests passed!")
:ok
