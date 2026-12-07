(ns research.prototypes-next.proto02-uring-ws-slabs
  (:require [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 2 Prototype (Pure Enchant):
;;   1,000 Concurrent Stackless WebSocket Session Fibers + PubSub Fan-Out
;;   + Live Linux `io_uring` 32-SQE Batch + Modal Slab O(1) Reclamation
;; ============================================================================

;; 1. Spawn 1,000 concurrent stackless WebSocket session fibers in an isolated realm
(let [t0   (ec.time/monotonic :nanosecond)
      meta (ec.realm/run-isolated
             {:return-meta? true}
             (fn []
               (let [collector (ec.proc/self)
                     topic     "ws:room:btc-usd"
                     ws-pids   (loop [i 0 acc []]
                                 (if (< i 1000)
                                   (let [pid (ec.proc/spawn-actor
                                               {:conn-id i :frames-sent 0 :last-price 0}
                                               (fn [msg st]
                                                 (if (and (vector? msg) (= (first msg) :ws/tick))
                                                   (let [price (second msg)
                                                         n     (+ (:frames-sent st) 1)
                                                         st2   (assoc st :frames-sent n :last-price price)]
                                                     (ec.proc/send collector [:ws/acked (:conn-id st) price])
                                                     [:continue st2])
                                                   [:continue st])))]
                                     (ec.pubsub/subscribe topic pid)
                                     (recur (+ i 1) (conj acc pid)))
                                   acc))
                     t-spawn-ms (/ (- (ec.time/monotonic :nanosecond) t0) 1000000.0)
                     t-b0       (ec.time/monotonic :nanosecond)
                     delivered  (ec.pubsub/broadcast topic [:ws/tick 98500])
                     ;; Collect all 1,000 acks proving every single stackless WS fiber processed the tick!
                     acked      (loop [got 0]
                                  (if (< got 1000)
                                    (receive
                                      [:ws/acked _ p] (if (= p 98500) (recur (+ got 1)) (throw "bad price"))
                                      (after 3000 (throw (str "timeout at " got))))
                                    got))
                     t-fan-ms   (/ (- (ec.time/monotonic :nanosecond) t-b0) 1000000.0)
                     st         (ec.proc/sched-stats)]
                 {:ws-count   (count ws-pids)
                  :delivered  delivered
                  :acked      acked
                  :workers    (:workers st)
                  :spawn-ms   t-spawn-ms
                  :fanout-ms  t-fan-ms})))
      res  (:result meta)
      reaped (ec.proc/reap-realm (:realm-id meta))]
  (wb/assert-eq! "1,000 WS fibers spawned" (:ws-count res) 1000)
  (wb/assert-eq! "PubSub delivered to all 1,000 WS fibers" (:delivered res) 1000)
  (wb/assert-eq! "all 1,000 WS fibers acked live tick" (:acked res) 1000)
  (wb/assert-eq! "Ward reaped all 1,000 WS fibers in 1 call" (>= reaped 1000) true)

  ;; 2. Live Linux io_uring 32-SQE batch + RegionArena O(1) slab burst
  (let [u    (ec.sys/io-uring-batch 32)
        slab (ec.mem/slab-burst 4096 262144)]
    (wb/assert-eq! "io_uring 32-SQE batch succeeded" (:ok u) true)
    (wb/assert-eq! "slab burst allocated 4,096 objs" (:allocated slab) 4096)
    (wb/assert-eq! "slab burst reclaimed 2 slabs in O(1)" (:slabs-reclaimed slab) 2)
    (println (str "[proto02_uring_ws_slabs] PASS | 1,000 WS fibers spawned in " (:spawn-ms res)
                  " ms | 1,000-fiber fan-out+ack in " (:fanout-ms res)
                  " ms on " (:workers res) " workers | Ward reaped=" reaped
                  " | io_uring 32-SQE ok | 4096 slab objs O(1) drop!"))))
