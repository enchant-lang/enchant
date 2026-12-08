(ns ec.gpu-daemon
  (:require [ec.actor         :as actor]
            [ec.cluster       :as cl]
            [ec.cluster-debug :as cdbg]
            [ec.gpu-image     :as gi]
            [ec.mesh          :as mesh]))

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


;; ============================================================================
;; Frontier 25: Multi-Tenant Pin-Once, Seal-Forever Hardware-MPK Ring Pool
;; Inside a Persistent `io_uring` HTTP GPU Sidecar Daemon!
;; ============================================================================

(defn start-mpk-gpu-daemon!
  "Start a persistent `io_uring` HTTP GPU sidecar daemon owning an isolated
   Pin-Once, Seal-Forever hardware-MPK zero-copy GPU ring per tenant in
   `tenant-specs` (vector of `{:name str :realm int :cap int}`)."
  [tenant-specs]
  (let [info    (ec.gpu/info)
        gpu?    (:available info)
        tenants (reduce (fn [acc spec]
                          (let [tname (:name spec)
                                cap   (or (:cap spec) 1024)
                                ring  (when gpu? (ec.gpu/alloc-mpk-ring cap))]
                            (assoc acc tname
                                   {:name   tname
                                    :realm  (or (:realm spec) 100)
                                    :cap    cap
                                    :id     (when ring (:id ring))
                                    :pkey   (if ring (:pkey ring) 0)
                                    :hw-mpk (if ring (:hw-mpk ring) false)})))
                        {}
                        tenant-specs)
        d-actor (actor/start-server
                  {:tenants tenants :requests 0}
                  {:call (fn [req st]
                           (let [tname (first req)
                                 seed  (double (second req))
                                 tinfo (get (:tenants st) tname)]
                             (if (nil? tinfo)
                               [{:ok false :status 404} st]
                               (let [_   (mesh/touch-realm-lru! (:realm tinfo))
                                     rep (if gpu?
                                           (let [v (mapv (fn [i] (+ seed (double (rem i 16)))) (range (:cap tinfo)))]
                                             (ec.gpu/write-mpk-ring! (:id tinfo) v))
                                           {:dma-us 0.0 :exact-match true})]
                                 [{:ok          true
                                   :status      200
                                   :tenant      tname
                                   :pkey        (:pkey tinfo)
                                   :hw-mpk      (:hw-mpk tinfo)
                                   :dma-us      (:dma-us rep)
                                   :exact-match (:exact-match rep)}
                                  (assoc st :requests (+ (:requests st) 1))]))))})
        srv     (ec.http/serve!
                  "127.0.0.1" 0
                  (fn [conn]
                    (if (and (= (:method conn) "POST") (= (:path conn) "/tenant/dma"))
                      (let [body (ec.json/decode (:body conn))
                            rep  (actor/call d-actor [(get body "tenant") (get body "seed")] 2000)]
                        {:status (:status rep) :resp-body (ec.json/encode rep)})
                      {:status 404 :resp-body "not found"})))]
    {:server  srv
     :actor   d-actor
     :tenants tenants
     :gpu?    gpu?
     :gpus    (:gpus info)
     :reactor (:reactor srv)
     :url     (str "http://127.0.0.1:" (:port srv))}))

(defn tenant-dma!
  "Submit an isolated zero-copy hardware-MPK GPU DMA request for `tenant-name`."
  [daemon tenant-name seed]
  (let [resp (ec.http/request {:method "POST"
                               :url    (str (:url daemon) "/tenant/dma")
                               :body   (ec.json/encode {:tenant tenant-name :seed (double seed)})})
        body (ec.json/decode (:body resp))]
    {:status      (:status resp)
     :ok          (get body "ok")
     :tenant      (get body "tenant")
     :pkey        (get body "pkey")
     :hw-mpk      (get body "hw-mpk")
     :dma-us      (get body "dma-us")
     :exact-match (get body "exact-match")}))

(defn stop-mpk-gpu-daemon!
  "Stop the multi-tenant MPK GPU daemon and release all pinned hardware MPK rings."
  [daemon]
  (ec.http/stop! (:id (:server daemon)))
  (actor/stop! (:actor daemon))
  (when (:gpu? daemon)
    (doseq [pair (vec (:tenants daemon))]
      (let [tinfo (second pair)]
        (when (:id tinfo)
          (ec.gpu/free-mpk-ring! (:id tinfo))))))
  :stopped)
