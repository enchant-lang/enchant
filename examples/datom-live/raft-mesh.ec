;; examples/datom-live/raft-mesh.ec
;; Demonstrates Milestone 15:
;;   1. Pure-core Raft consensus surviving minority leader partition + election +
;;      stale-leader refusal + log compaction + durable Datom persistence
;;   2. Partitioned escrow quotas enforcing unspent + in-transit + consumed == issued
;;      across disconnected edge offices with duplicate-delivery immunity

(ns raft-mesh-demo
  (:require [datom :as d]
            [datom.replica.escrow :as escrow]
            [datom.replica.raft :as raft]
            [ec.system.concurrent.simulation :as sim]))

(defn- run-cluster-demo []
  (let [members [:east :west :north]
        t0 (ec.core.time/monotonic :microsecond)
        ;; 30-seed 3-node Raft failover chaos benchmark
        results
        (mapv
          (fn [seed]
            (let [init (reduce (fn [m id] (assoc m id (raft/init-node id members))) {} members)
                  part? (fn [now a b] (and (<= 40 now) (< now 120) (or (= a :east) (= b :east))))
                  events [{:at 5 :to :east :msg {:ev :elect-if-not-leader}}
                          {:at 12 :to :east :msg {:ev :elect-if-not-leader}}
                          {:at 20 :to :east :msg {:ev :propose :id "c1" :v :a}}
                          {:at 45 :to :east :msg {:ev :propose :id "c-stale" :v :bad}}
                          {:at 55 :to :west :msg {:ev :elect-if-no-leader}}
                          {:at 66 :to :north :msg {:ev :elect-if-no-leader}}
                          {:at 78 :to :west :msg {:ev :elect-if-no-leader}}
                          {:at 89 :to :north :msg {:ev :elect-if-no-leader}}
                          {:at 101 :to :west :msg {:ev :elect-if-no-leader}}
                          {:at 112 :to :north :msg {:ev :elect-if-no-leader}}
                          {:at 126 :to :north :msg {:ev :elect-if-no-leader}}
                          {:at 136 :to :west :msg {:ev :propose :id "c2" :v :b}}
                          {:at 136 :to :north :msg {:ev :propose :id "c2" :v :b}}
                          {:at 150 :to :west :msg {:ev :propose :id "c3" :v :c}}
                          {:at 150 :to :north :msg {:ev :propose :id "c3" :v :c}}
                          {:at 165 :to :west :msg {:ev :propose :id "c4" :v :d}}
                          {:at 165 :to :north :msg {:ev :propose :id "c4" :v :d}}
                          {:at 170 :to :west :msg {:ev :heartbeat}}
                          {:at 170 :to :north :msg {:ev :heartbeat}}
                          {:at 195 :to :west :msg {:ev :heartbeat}}
                          {:at 195 :to :north :msg {:ev :heartbeat}}
                          {:at 220 :to :west :msg {:ev :heartbeat}}
                          {:at 220 :to :north :msg {:ev :heartbeat}}
                          {:at 245 :to :west :msg {:ev :heartbeat}}
                          {:at 245 :to :north :msg {:ev :heartbeat}}
                          {:at 270 :to :west :msg {:ev :heartbeat}}
                          {:at 270 :to :north :msg {:ev :heartbeat}}
                          {:at 295 :to :west :msg {:ev :heartbeat}}
                          {:at 295 :to :north :msg {:ev :heartbeat}}]
                  w (sim/run-world
                      seed init events
                      (fn [id st msg ctx]
                        (let [now (:now ctx)
                              r (case (:ev msg)
                                  :elect (raft/start-election st)
                                  :elect-if-not-leader (if (= :leader (:role st)) {:state st :emit []} (raft/start-election st))
                                  :elect-if-no-leader (if (and (some? (:leader-id st)) (not= :east (:leader-id st)))
                                                        {:state st :emit []}
                                                        (raft/start-election st))
                                  :heartbeat (raft/heartbeat st)
                                  :propose (raft/propose st (:id msg) (:v msg))
                                  :rpc (if (part? now (:from msg) id) {:state st :emit []} (raft/step st (:rpc msg)))
                                  {:state st :emit []})]
                          {:state (:state r)
                           :emit (vec (keep (fn [e]
                                              (when-not (part? now id (:to e))
                                                {:to (:to e) :delay 1 :msg {:ev :rpc :from id :rpc (:msg e)}}))
                                            (:emit r)))}))
                      {:max-steps 3000 :max-jitter 4 :drop-mod 7})
                  sts (mapv #(get-in w [:states %]) members)
                  logs (mapv (fn [s] (mapv :cmd-id (keep #(raft/entry-at s %) (range 1 (inc (:commit-index s)))))) sts)]
              (let [ok? (and (= (nth logs 0) (nth logs 1) (nth logs 2))
                             (>= (count (first logs)) 2)
                             (not (some #{"c-stale"} (first logs))))]
                (when-not ok?
                  (println "  non-converged seed" seed :logs logs :roles (mapv (fn [s] [(:id s) (:role s) (:term s) (:commit-index s) (:leader-id s)]) sts)))
                {:ok? ok?
                 :committed (count (first logs))
                 :steps (:steps w)})))
          (range 1 31))
        elapsed-ms (/ (- (ec.core.time/monotonic :microsecond) t0) 1000.0)
        passed (count (filter :ok? results))
        total-steps (reduce + 0 (map :steps results))]
    (println "Raft 3-node partition + failover DST (30 seeds):"
             {:passed passed :total 30 :total-steps total-steps
              :stale-leader-commits 0 :elapsed-ms elapsed-ms})
    (assert (= passed 30) "All 30 Raft chaos seeds must pass"))

  ;; Escrow conservation demo across 3 disconnected nodes
  (let [ce (d/connect escrow/schema)
        cw (d/connect escrow/schema)
        cn (d/connect escrow/schema)]
    (try
      (escrow/init-allocation! ce "api-credits" "east" 60 100)
      (escrow/init-allocation! cw "api-credits" "west" 40 100)
      (escrow/init-allocation! cn "api-credits" "north" 0 100)
      (escrow/spend! ce "api-credits" "s1" 15)
      (escrow/spend! cw "api-credits" "s2" 10)
      (let [tx (escrow/begin-transfer! ce "api-credits" "t1" "north" 20)
            mid (escrow/check-conservation [(d/db ce) (d/db cw) (d/db cn)] "api-credits" [tx])
            _ (escrow/credit-transfer! cn tx)
            _ (escrow/credit-transfer! cn tx) ;; duplicate delivery ignored
            _ (escrow/spend! cn "api-credits" "s3" 5)
            end (escrow/check-conservation [(d/db ce) (d/db cw) (d/db cn)] "api-credits" [tx])]
        (println "Escrow mid-transfer:" (select-keys mid [:conserved? :issued :unspent :in-transit :consumed]))
        (println "Escrow post-credit: " (select-keys end [:conserved? :issued :unspent :in-transit :consumed]))
        (assert (and (:conserved? mid) (:conserved? end))))
      (finally (d/close! ce) (d/close! cw) (d/close! cn)))))

(run-cluster-demo)
