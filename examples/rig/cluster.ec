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
                                    {:handled-by (:node ctx) :batch (:batch inst) :job (:job args)})}}})
      cl (r/start-cluster! (mk-cfg "v1" 16)
                           {:nodes {:data-1 {:role :data}
                                    :api-1 {:role :api}
                                    :worker-1 {:role :worker}}})]
  (try
    (println "1. Cluster health:" (:healthy? (r/cluster-health cl)) "| nodes:" (vec (keys (cluster/cluster-nodes cl))))

    (let [api (cluster/node-instance cl :api-1 :api)]
      (println "2. Cross-node read via :read-only Biscuit cap:" (r/call-remote! (:db api) :read {:k "greeting"}))
      (println "   Cross-node write rejected by :read-only cap:" (:error (r/call-remote! (:db api) :write {:k "x" :v "y"})))

      ;; Dynamically scale out a second worker with ZERO code changes or restarts!
      (r/join-node! cl :worker-2 {:role :worker})
      (println "3. Scaled out :worker-2! Live worker pool:" (cluster/proxy-targets (:worker api)))
      (println "   Round-robin job 1:" (:ok (r/call-remote! (:worker api) :work {:job :j1})))
      (println "   Round-robin job 2:" (:ok (r/call-remote! (:worker api) :work {:job :j2})))

      ;; Atomic 2PC rollout across all 4 nodes (including dynamically joined :worker-2)
      (println "4. Atomic 2PC cluster-sync!:" (:status (r/cluster-sync! cl (mk-cfg "v2" 32))))
      (println "   worker-2 batch after 2PC:" (:batch (cluster/node-instance cl :worker-2 :worker)))

      ;; Invalid rollout vetoes and aborts cleanly across all nodes
      (println "5. Invalid 2PC rollout:" (:status (r/cluster-sync! cl (mk-cfg "v3-bad" "not-an-int"))))
      (println "   api banner preserved:" (:banner (cluster/node-instance cl :api-1 :api)))

      ;; Graceful scale-in
      (r/leave-node! cl :worker-2)
      (println "6. Scaled in :worker-2! Remaining pool:" (cluster/proxy-targets (:worker api))))
    (finally
      (r/stop-cluster! cl))))
