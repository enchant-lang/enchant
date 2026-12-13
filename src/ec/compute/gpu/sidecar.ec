(ns ^:native ec.compute.gpu.sidecar
  (:require [ec.runtime.concurrent.actor      :as actor]
            [ec.compute.gpu.mirror :as gm]
            [ec.runtime.cluster.routing       :as mesh]))

;; ============================================================================
;; ec.compute.gpu.sidecar — Persistent Zero-Cold-Start GPU Sidecar & Multi-Tenant MPK
;;
;; Clean single-node GPU daemon namespace (Frontiers 19 & 25):
;;   1. `start-sidecar!` / `dirty!` / `stop-sidecar!`
;;      Warm `io_uring` HTTP daemon holding a resident `ec.compute.gpu.mirror` VRAM actor.
;;   2. `start-mpk-daemon!` / `tenant-dma!` / `stop-mpk-daemon!`
;;      Multi-tenant Pin-Once, Seal-Forever hardware-MPK zero-copy GPU ring pool.
;; ============================================================================

(defn start-sidecar!
  "Start a persistent `io_uring` HTTP GPU sidecar daemon backed by a warm
   `ec.compute.gpu.mirror` VRAM mirror and serialized stackless actor."
  [init-vec init-scale init-bias]
  (let [t0        (ec.lang.time/monotonic :nanosecond)
        mirror    (gm/create-mirror! init-vec init-scale init-bias)
        _         (gm/run-pass! mirror 0 (min 8 (count init-vec)))
        boot-ms   (/ (- (ec.lang.time/monotonic :nanosecond) t0) 1000000.0)
        gpu-actor (actor/start-server
                    {:mirror mirror :scale init-scale :bias init-bias}
                    {:call (fn [req st]
                             (let [op (first req)
                                   m  (:mirror st)]
                               (cond
                                 (= op :dirty)
                                 (let [pairs     (second req)
                                       rep       (gm/patch-dirty-indirect! m pairs)
                                       first-idx (first (first pairs))
                                       first-val (second (first pairs))
                                       out       (if (:gpu? m)
                                                   (first (ec.compute.gpu/read-ssbo (:out (:ssbos m)) first-idx 1))
                                                   (+ (* first-val (:scale st)) (:bias st)))]
                                   [(assoc rep :val out) st])

                                 (= op :stats)
                                 [(gm/stats m) st]

                                 :else
                                 [{:error :unknown-op} st])))})
        srv       (ec.http/serve!
                    "127.0.0.1" 0
                    (fn [conn]
                      (cond
                        (and (= (:method conn) "POST") (= (:path conn) "/gpu/dirty"))
                        (let [body (ec.data.codec.json/decode (:body conn))
                              idx  (get body "idx")
                              val  (double (get body "val"))
                              rep  (actor/call gpu-actor [:dirty [[idx val]]] 2000)]
                          {:status 200
                           :resp-body (ec.data.codec.json/encode
                                        {:tx          (:tx rep)
                                         :groups      (:groups rep)
                                         :dispatch_us (:dispatch-us rep)
                                         :val         (:val rep)})})

                        (and (= (:method conn) "GET") (= (:path conn) "/gpu/stats"))
                        (let [st (actor/call gpu-actor [:stats] 2000)]
                          {:status 200 :resp-body (ec.data.codec.json/encode st)})

                        :else
                        {:status 404 :resp-body "not found"})))]
    {:mirror  mirror
     :actor   gpu-actor
     :server  srv
     :url     (str "http://127.0.0.1:" (:port srv))
     :boot-ms boot-ms
     :gpu?    (:gpu? mirror)
     :gpus    (:gpus mirror)}))

(defn dirty!
  "Send a warm O(|Delta|) scattered update `(idx, val)` to a running GPU sidecar."
  [sidecar idx val]
  (let [resp (ec.http/request {:method "POST"
                               :url    (str (:url sidecar) "/gpu/dirty")
                               :body   (ec.data.codec.json/encode {:idx idx :val (double val)})})
        body (ec.data.codec.json/decode (:body resp))]
    {:status      (:status resp)
     :tx          (get body "tx")
     :groups      (get body "groups")
     :dispatch-us (get body "dispatch_us")
     :val         (get body "val")}))

(defn stop-sidecar!
  "Gracefully stop the GPU sidecar HTTP server, actor, and Vulkan VRAM mirror."
  [sidecar]
  (ec.http/stop! (:id (:server sidecar)))
  (actor/stop! (:actor sidecar))
  (gm/destroy-mirror! (:mirror sidecar))
  :stopped)

(defn start-mpk-daemon!
  "Start a persistent `io_uring` HTTP GPU sidecar daemon owning an isolated
   Pin-Once, Seal-Forever hardware-MPK zero-copy GPU ring per tenant in
   `tenant-specs` (vector of `{:name str :realm int :cap int}`)."
  [tenant-specs]
  (let [info    (ec.compute.gpu/info)
        gpu?    (:mpk-dma? info)
        tenants (reduce (fn [acc spec]
                          (let [tname (:name spec)
                                cap   (or (:cap spec) 1024)
                                ring  (when gpu? (ec.compute.gpu/alloc-mpk-ring cap))]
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
                                             (ec.compute.gpu/write-mpk-ring! (:id tinfo) v))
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
                      (let [body (ec.data.codec.json/decode (:body conn))
                            rep  (actor/call d-actor [(get body "tenant") (get body "seed")] 2000)]
                        {:status (:status rep) :resp-body (ec.data.codec.json/encode rep)})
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
                               :body   (ec.data.codec.json/encode {:tenant tenant-name :seed (double seed)})})
        body (ec.data.codec.json/decode (:body resp))]
    {:status      (:status resp)
     :ok          (get body "ok")
     :tenant      (get body "tenant")
     :pkey        (get body "pkey")
     :hw-mpk      (get body "hw-mpk")
     :dma-us      (get body "dma-us")
     :exact-match (get body "exact-match")}))

(defn stop-mpk-daemon!
  "Stop the multi-tenant MPK GPU daemon and release all pinned hardware MPK rings."
  [daemon]
  (ec.http/stop! (:id (:server daemon)))
  (actor/stop! (:actor daemon))
  (when (:gpu? daemon)
    (doseq [pair (vec (:tenants daemon))]
      (let [tinfo (second pair)]
        (when (:id tinfo)
          (ec.compute.gpu/free-mpk-ring! (:id tinfo))))))
  :stopped)

;; ============================================================================
;; Frontier 33: Persistent Keep-Alive Binary `term-encode` TCP GPU Sidecar RPC
;; (Eliminates HTTP framing, JSON parsing, and per-request TCP handshake!)
;; ============================================================================

(defn- bin-encode [term]
  (str (ec.io.crypto/b64-encode (ec.data.bytes/term-encode term)) "\n"))

(defn- bin-decode [line]
  (ec.data.bytes/term-decode (ec.io.crypto/b64-decode (ec.str/trim line))))

(defn start-binary-sidecar!
  "Start a persistent keep-alive binary `term-encode` TCP GPU sidecar holding a
   warm `ec.compute.gpu.mirror` VRAM mirror. Returns a handle with a pre-connected client
   socket so hot RPC calls pay zero TCP connect, zero HTTP, and zero JSON!"
  [init-vec init-scale init-bias]
  (let [mirror  (gm/create-mirror! init-vec init-scale init-bias)
        _       (gm/run-pass! mirror 0 (min 8 (count init-vec)))
        running (atom true)
        lr      (ec.io.net/listen-tcp "127.0.0.1" 0 :line)
        lsock   (second lr)
        port    (second (ec.io.net/port lsock))
        srv-pid (ec.runtime.process/spawn
                  (fn []
                    (loop []
                      (when @running
                        (let [ar (ec.io.net/accept lsock 50)]
                          (when (= (first ar) :ok)
                            (let [csock (second ar)]
                              (loop []
                                (when @running
                                  (let [rr (ec.io.net/recv csock 0 200)]
                                    (if (= (first rr) :ok)
                                      (let [msg (bin-decode (second rr))
                                            op  (first msg)]
                                        (if (= op :stop)
                                          (ec.io.net/send csock (bin-encode {:ok true}))
                                          (let [pairs (second msg)
                                                rep   (gm/patch-dirty-indirect! mirror pairs)
                                                fidx  (first (first pairs))
                                                fval  (second (first pairs))
                                                out   (if (:gpu? mirror)
                                                        (first (ec.compute.gpu/read-ssbo (:out (:ssbos mirror)) fidx 1))
                                                        (+ (* fval init-scale) init-bias))]
                                            (ec.io.net/send csock (bin-encode {:ok true :tx (:tx rep)
                                                                            :dispatch-us (:dispatch-us rep)
                                                                            :val out}))
                                            (recur))))
                                      (when (= (second rr) :timeout)
                                        (recur))))))
                              (ec.io.net/close csock))))
                        (recur)))))
        cr      (ec.io.net/connect-tcp "127.0.0.1" port :line)
        csock   (second cr)]
    {:mirror  mirror
     :running running
     :lsock   lsock
     :csock   csock
     :port    port
     :srv-pid srv-pid
     :gpu?    (:gpu? mirror)}))

(defn binary-dirty!
  "Send a zero-HTTP/zero-JSON binary `term-encode` dirty-indirect GPU update
   over the keep-alive TCP socket."
  [sidecar idx val]
  (ec.io.net/send (:csock sidecar) (bin-encode [:dirty [[idx (double val)]]]))
  (let [rr (ec.io.net/recv (:csock sidecar) 0 2000)]
    (if (= (first rr) :ok)
      (bin-decode (second rr))
      {:ok false :error (second rr)})))

(defn stop-binary-sidecar!
  "Gracefully shut down the keep-alive binary TCP GPU sidecar & VRAM mirror."
  [sidecar]
  (reset! (:running sidecar) false)
  (try (ec.io.net/send (:csock sidecar) (bin-encode [:stop])) (catch _ nil))
  (try (ec.io.net/close (:csock sidecar)) (catch _ nil))
  (try (ec.io.net/close (:lsock sidecar)) (catch _ nil))
  (gm/destroy-mirror! (:mirror sidecar))
  :stopped)

;; ============================================================================
;; Frontier 39: Native `io_uring` Keep-Alive Binary-Framed GPU Sidecar RPC
;;   Zero HTTP, zero JSON, zero base64, zero fiber poll sleep, TCP_NODELAY!
;; ============================================================================

(defn start-uring-binary-sidecar!
  "Start a native `io_uring` binary-framed (`ec.rpc/serve-bin!`) GPU sidecar
   holding a warm `ec.compute.gpu.mirror` VRAM mirror + pre-connected `TCP_NODELAY` client."
  [init-vec init-scale init-bias]
  (let [mirror (gm/create-mirror! init-vec init-scale init-bias)
        _      (gm/run-pass! mirror 0 (min 8 (count init-vec)))
        srv    (ec.rpc/serve-bin!
                 "127.0.0.1" 0
                 (fn [req-bytes]
                   (let [msg   (ec.data.bytes/term-decode req-bytes)
                         op    (first msg)
                         pairs (second msg)
                         rep   (gm/patch-dirty-indirect! mirror pairs)
                         fidx  (first (first pairs))
                         fval  (second (first pairs))
                         outs  (if (= op :batch-dirty)
                                 (if (:gpu? mirror)
                                   (mapv (fn [pr] (first (ec.compute.gpu/read-ssbo (:out (:ssbos mirror)) (first pr) 1))) pairs)
                                   (mapv (fn [pr] (+ (* (second pr) init-scale) init-bias)) pairs))
                                 nil)
                         out   (if (= op :batch-dirty)
                                 (first outs)
                                 (if (:gpu? mirror)
                                   (first (ec.compute.gpu/read-ssbo (:out (:ssbos mirror)) fidx 1))
                                   (+ (* fval init-scale) init-bias)))]
                     (ec.data.bytes/term-encode (cond-> {:ok true :tx (:tx rep)
                                                    :dispatch-us (:dispatch-us rep) :val out}
                                             outs (assoc :vals outs))))))
        cid    (ec.rpc/connect-bin "127.0.0.1" (:port srv))]
    {:mirror  mirror
     :server  srv
     :client  cid
     :reactor (:reactor srv)
     :gpu?    (:gpu? mirror)}))

(defn uring-dirty!
  "Execute a native `io_uring` keep-alive binary-framed dirty-indirect GPU update."
  [sidecar idx val]
  (let [resp-b (ec.rpc/call-bin! (:client sidecar)
                                 (ec.data.bytes/term-encode [:dirty [[idx (double val)]]]))]
    (ec.data.bytes/term-decode resp-b)))

(defn stop-uring-binary-sidecar!
  "Gracefully shut down the `io_uring` binary GPU sidecar & VRAM mirror."
  [sidecar]
  (ec.rpc/close-bin! (:client sidecar))
  (ec.rpc/stop-bin! (:id (:server sidecar)))
  (gm/destroy-mirror! (:mirror sidecar))
  :stopped)

(defn uring-batch-dirty!
  "Execute a batched native `io_uring` keep-alive binary-framed GPU dirty-indirect
   update across multiple `[idx val]` pairs in a SINGLE RPC round-trip + SINGLE dispatch!"
  [sidecar pairs]
  (let [resp-b (ec.rpc/call-bin! (:client sidecar)
                                 (ec.data.bytes/term-encode [:batch-dirty (vec pairs)]))]
    (ec.data.bytes/term-decode resp-b)))
