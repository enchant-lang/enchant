;; examples/rig/cluster.ec — Dynamic distributed Rig cluster walkthrough:
;; role-based placement, Ed25519 Biscuit-verified remote :read-only RPC,
;; zero-code-change runtime scale-out (`join-node!`), atomic 2PC `cluster-sync!`,
;; and graceful scale-in (`leave-node!`).
;;
;; Run: ./bin/ec run examples/rig/cluster.ec

(ns examples.rig.cluster
  (:require [rig :as r]
            [rig.cluster :as cluster]))

(let [mk-cfg
      (fn [banner batch]
        {:db {:rig/node :data-1
              :rig/start (fn [_] {:mode :rw :rows (atom {"greeting" "hello from data-1"})})
              :rig/view  (fn [db cap _] (if (= cap :read-only) (assoc db :mode :ro) db))
              :rig/rpc   {:read  (fn [db {:keys [k]} _] (get @(:rows db) k))
                          :write (fn [db {:keys [k v]} _]
                                   (if (= :ro (:mode db))
                                     (throw "read-only capability cannot write")
                                     (do (swap! (:rows db) assoc k v) :written)))}}
         :api {:rig/node :api-1
               :banner banner
               :db (r/cap :db :read-only)
               :worker (r/ref :worker)
               :rig/start (fn [c] c)
               :rig/reload (fn [inst new-c _] (assoc inst :banner (:banner new-c)))}
         :worker {:rig/role :worker
                  :rig/schema {:batch :int :db :any}
                  :batch batch
                  :db (r/ref :db)
                  :rig/start (fn [c] c)
                  :rig/rpc {:work (fn [inst args ctx]
                                    (let [g (:ok (r/call-remote! (:db inst) :read {:k "greeting"}))]
                                      {:handled-by (:node ctx) :batch (:batch inst) :job (:job args) :greeting g}))}}})
      cl (r/start-cluster! (mk-cfg "v1" 16)
                           {:nodes {:data-1 {:role :data}
                                    :api-1 {:role :api}
                                    :worker-1 {:role :worker}}})]
  (try
    (println "1. Cluster health:" (:healthy? (r/status cl)) "| nodes:" (vec (keys (cluster/cluster-nodes cl))))

    (let [api (r/instance cl :api-1 :api)]
      (println "2. Cross-node read via :read-only Biscuit cap:" (select-keys (r/call-remote! (:db api) :read {:k "greeting"}) [:ok :node]))
      (println "   Cross-node write rejected by :read-only cap:" (:error (r/call-remote! (:db api) :write {:k "x" :v "y"})))

      ;; Dynamically scale out a second worker with ZERO code changes or restarts!
      (r/join-node! cl :worker-2 {:role :worker})
      (println "3. Scaled out :worker-2! Live worker pool:" (cluster/proxy-targets (:worker api)))
      (let [j1 (r/call-remote! (:worker api) :work {:job :j1})
            j2 (r/call-remote! (:worker api) :work {:job :j2})]
        (println "   Round-robin job 1:" (:ok j1))
        (println "   Round-robin job 2:" (:ok j2))
        (println "   3-hop HLC causal trace:" (mapv (fn [e] [(:node e) (:op e)]) (r/explain cl (:trace-eid j1)))))

      ;; Remote component freeze & thaw!
      (r/freeze! cl :data-1 :db {:reason :snapshot})
      (println "4. Frozen :data-1 :db rejects RPC:" (:error (r/call-remote! (:db api) :read {:k "greeting"})))
      (r/thaw! cl :data-1 :db)

      ;; Atomic 2PC rollout across all 4 nodes (including dynamically joined :worker-2)
      (println "5. Atomic 2PC sync!:" (:status (r/sync! cl (mk-cfg "v2" 32))))
      (println "   worker-2 batch after 2PC:" (:batch (r/instance cl :worker-2 :worker)))

      ;; Invalid rollout vetoes and aborts cleanly across all nodes
      (println "6. Invalid 2PC rollout:" (:status (r/sync! cl (mk-cfg "v3-bad" "not-an-int"))))
      (println "   api banner preserved:" (:banner (r/instance cl :api-1 :api)))

      ;; Graceful scale-in
      (r/leave-node! cl :worker-2)
      (println "7. Scaled in :worker-2! Remaining pool:" (cluster/proxy-targets (:worker api))))
    (finally
      (r/stop! cl))))
