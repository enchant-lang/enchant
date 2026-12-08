(ns ec.gpu-daemon
  (:require [ec.actor         :as actor]
            [ec.cluster       :as cl]
            [ec.cluster-debug :as cdbg]
            [ec.gpu-image     :as gi]))

;; ============================================================================
;; ec.gpu-daemon — Zero-Cold-Start GPU Sidecar & Sharded Multi-Node GPU Cluster
;;
;; 100% pure Enchant orchestration over `ec.http` (`io_uring`), `ec.actor`,
;; `ec.cluster`, `ec.cluster-debug`, and `ec.gpu-image`:
;;   1. `start-gpu-sidecar!` / `sidecar-dirty!` / `stop-gpu-sidecar!`
;;      Persistent `io_uring` HTTP daemon holding a warm `ec.gpu-image` VRAM mirror
;;      inside a serialized stackless actor — amortizing one-time Vulkan init!
;;   2. `start-sharded-gpu-cluster!` / `transact-sharded-gpu!` / `stop-sharded-gpu-cluster!`
;;      Horizontally sharded multi-node `ec.cluster` (live TCP 2PC) where each shard
;;      owns a disjoint VRAM partition updated via O(|Delta|) `patch-dirty-indirect!`
;;      and traced in a cross-shard HLC causal DAG!
;; ============================================================================

(defn start-gpu-sidecar!
  "Start a persistent `io_uring` HTTP GPU sidecar daemon backed by a warm
   `ec.gpu-image` VRAM mirror and serialized stackless actor."
  [init-vec init-scale init-bias]
  (let [t0        (ec.time/monotonic :nanosecond)
        mirror    (gi/create-mirror! init-vec init-scale init-bias)
        _         (gi/run-pass! mirror 0 (min 8 (count init-vec)))
        boot-ms   (/ (- (ec.time/monotonic :nanosecond) t0) 1000000.0)
        gpu-actor (actor/start-server
                    {:mirror mirror :scale init-scale :bias init-bias}
                    {:call (fn [req st]
                             (let [op (first req)
                                   m  (:mirror st)]
                               (cond
                                 (= op :dirty)
                                 (let [pairs (second req)
                                       rep   (gi/patch-dirty-indirect! m pairs)
                                       first-idx (first (first pairs))
                                       first-val (second (first pairs))
                                       out   (if (:gpu? m)
                                               (first (ec.gpu/read-ssbo (:out (:ssbos m)) first-idx 1))
                                               (+ (* first-val (:scale st)) (:bias st)))]
                                   [(assoc rep :val out) st])

                                 (= op :stats)
                                 [(gi/stats m) st]

                                 :else
                                 [{:error :unknown-op} st])))})
        srv       (ec.http/serve!
                    "127.0.0.1" 0
                    (fn [conn]
                      (cond
                        (and (= (:method conn) "POST") (= (:path conn) "/gpu/dirty"))
                        (let [body (ec.json/decode (:body conn))
                              idx  (get body "idx")
                              val  (double (get body "val"))
                              rep  (actor/call gpu-actor [:dirty [[idx val]]] 2000)]
                          {:status 200
                           :resp-body (ec.json/encode
                                        {:tx          (:tx rep)
                                         :groups      (:groups rep)
                                         :dispatch_us (:dispatch-us rep)
                                         :val         (:val rep)})})

                        (and (= (:method conn) "GET") (= (:path conn) "/gpu/stats"))
                        (let [st (actor/call gpu-actor [:stats] 2000)]
                          {:status 200 :resp-body (ec.json/encode st)})

                        :else
                        {:status 404 :resp-body "not found"})))]
    {:mirror    mirror
     :actor     gpu-actor
     :server    srv
     :url       (str "http://127.0.0.1:" (:port srv))
     :boot-ms   boot-ms
     :gpu?      (:gpu? mirror)
     :gpus      (:gpus mirror)}))

(defn sidecar-dirty!
  "Send a warm O(|Delta|) scattered update `(idx, val)` to a running GPU sidecar
   over `io_uring` HTTP and return `{:status :tx :groups :dispatch-us :val}`."
  [sidecar idx val]
  (let [resp (ec.http/request {:method "POST"
                               :url    (str (:url sidecar) "/gpu/dirty")
                               :body   (ec.json/encode {:idx idx :val (double val)})})
        body (ec.json/decode (:body resp))]
    {:status      (:status resp)
     :tx          (get body "tx")
     :groups      (get body "groups")
     :dispatch-us (get body "dispatch_us")
     :val         (get body "val")}))

(defn stop-gpu-sidecar!
  "Gracefully stop the GPU sidecar HTTP server, actor, and Vulkan VRAM mirror."
  [sidecar]
  (ec.http/stop! (:id (:server sidecar)))
  (actor/stop! (:actor sidecar))
  (gi/destroy-mirror! (:mirror sidecar))
  :stopped)

(defn start-sharded-gpu-cluster!
  "Start a horizontally sharded multi-node TCP `ec.cluster` where each shard in
   `shard-ids` owns a `shard-size`-element `ec.gpu-image` VRAM partition."
  [shard-ids shard-size init-scale init-bias]
  (let [init-buf (mapv (fn [i] (double (rem i 32))) (range shard-size))
        nodes    (mapv (fn [sid] (cl/start-node! sid)) shard-ids)
        mirrors  (reduce (fn [acc sid]
                           (let [m (gi/create-mirror! init-buf init-scale init-bias)]
                             (gi/run-pass! m 0 (min 4 shard-size))
                             (assoc acc sid m)))
                         {}
                         shard-ids)
        recorder (cdbg/new-recorder shard-ids 256)]
    {:shard-ids  (vec shard-ids)
     :shard-size shard-size
     :scale      init-scale
     :bias       init-bias
     :nodes      nodes
     :mirrors    mirrors
     :recorder   recorder}))

(defn transact-sharded-gpu!
  "Execute a cross-shard 2PC transaction over global `[global-idx new-val]` pairs,
   routing each update to its owning shard's `ec.gpu-image` VRAM partition via
   O(|Delta|) `patch-dirty-indirect!` and recording the HLC causal DAG."
  [cluster tx-id global-pairs]
  (let [shard-ids  (:shard-ids cluster)
        shard-size (:shard-size cluster)
        mirrors    (:mirrors cluster)
        rec        (:recorder cluster)
        e0         (cdbg/record-event! rec (first shard-ids) nil nil :global-tx-start
                                       {:tx tx-id :count (count global-pairs)})
        datoms     (mapv (fn [pair]
                           [:add (keyword (str "ent-" (first pair))) :val (double (second pair))])
                         global-pairs)
        tx-res     (cl/transact-2pc! (:nodes cluster) tx-id datoms)
        applied    (mapv (fn [pair]
                           (let [gid   (first pair)
                                 val   (double (second pair))
                                 sidx  (rem (quot gid shard-size) (count shard-ids))
                                 local (rem gid shard-size)
                                 sid   (nth shard-ids sidx)
                                 m     (get mirrors sid)
                                 rep   (gi/patch-dirty-indirect! m [[local val]])
                                 _     (cdbg/record-event! rec sid (:eid e0) (:hlc e0)
                                                           :shard-gpu-dirty {:local local :val val})
                                 got   (if (:gpu? m)
                                         (first (ec.gpu/read-ssbo (:out (:ssbos m)) local 1))
                                         (+ (* val (:scale cluster)) (:bias cluster)))]
                             {:shard sid :global-idx gid :local-idx local
                              :val got :groups (:groups rep) :dispatch-us (:dispatch-us rep)}))
                         global-pairs)]
    {:status  (:status tx-res)
     :tx-id   tx-id
     :applied applied
     :snaps   (cdbg/snapshot-cluster (:nodes cluster))
     :dag     (cdbg/stitch-causal-dag rec)}))

(defn stop-sharded-gpu-cluster!
  "Stop all GPU VRAM mirrors and TCP cluster nodes cleanly."
  [cluster]
  (doseq [sid (:shard-ids cluster)]
    (gi/destroy-mirror! (get (:mirrors cluster) sid)))
  (doseq [n (:nodes cluster)]
    (cl/stop-node! n))
  :stopped)
