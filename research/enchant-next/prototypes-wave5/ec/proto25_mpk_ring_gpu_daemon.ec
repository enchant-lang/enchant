(ns research.prototypes-wave5.proto25-mpk-ring-gpu-daemon
  (:require [ec.actor     :as actor]
            [ec.mesh      :as mesh]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 25 Prototype (100% Pure Enchant — 0 lines of Rust!):
;;   Multi-Tenant Pin-Once, Seal-Forever Hardware-MPK Zero-Copy Ring Pool
;;   Embedded Inside a Persistent `io_uring` HTTP GPU Sidecar Daemon!
;; ============================================================================

(let [info (ec.gpu/info)]
  (when (:available info)
    (let [r-alpha (ec.gpu/alloc-mpk-ring 1024)
          r-beta  (ec.gpu/alloc-mpk-ring 1024)
          tenants {"alpha" {:id (:id r-alpha) :pkey (:pkey r-alpha) :hw-mpk (:hw-mpk r-alpha) :realm 201}
                   "beta"  {:id (:id r-beta)  :pkey (:pkey r-beta)  :hw-mpk (:hw-mpk r-beta)  :realm 202}}
          daemon-actor
          (actor/start-server
            {:tenants tenants :requests 0}
            {:call (fn [req st]
                     (let [tname (first req)
                           seed  (double (second req))
                           tinfo (get (:tenants st) tname)]
                       (if (nil? tinfo)
                         [{:ok false :status 404} st]
                         (let [_   (mesh/touch-realm-lru! (:realm tinfo))
                               vec-in (mapv (fn [i] (+ seed (double (rem i 16)))) (range 1024))
                               rep (ec.gpu/write-mpk-ring! (:id tinfo) vec-in)]
                           [{:ok          true
                             :status      200
                             :tenant      tname
                             :pkey        (:pkey tinfo)
                             :hw-mpk      (:hw-mpk tinfo)
                             :dma-us      (:dma-us rep)
                             :exact-match (:exact-match rep)}
                            (assoc st :requests (+ (:requests st) 1))]))))})
          srv
          (ec.http/serve!
            "127.0.0.1" 0
            (fn [conn]
              (if (and (= (:method conn) "POST") (= (:path conn) "/tenant/dma"))
                (let [body (ec.json/decode (:body conn))
                      rep  (actor/call daemon-actor [(get body "tenant") (get body "seed")] 2000)]
                  {:status (:status rep) :resp-body (ec.json/encode rep)})
                {:status 404 :resp-body "not found"})))
          base (str "http://127.0.0.1:" (:port srv))]
      (try
        (wb/assert-eq! "distinct tenant hardware pkeys" (not= (:pkey r-alpha) (:pkey r-beta)) true)
        (let [t0 (ec.time/monotonic :nanosecond)
              tot-dma
              (loop [k 0 acc 0.0]
                (if (>= k 10)
                  acc
                  (let [ra (ec.http/request {:method "POST" :url (str base "/tenant/dma")
                                             :body   (ec.json/encode {:tenant "alpha" :seed (+ 1.0 (double k))})})
                        rb (ec.http/request {:method "POST" :url (str base "/tenant/dma")
                                             :body   (ec.json/encode {:tenant "beta"  :seed (+ 10.0 (double k))})})
                        ba (ec.json/decode (:body ra))
                        bb (ec.json/decode (:body rb))]
                    (wb/assert-eq! "alpha HTTP 200 & exact" [(:status ra) (get ba "exact-match")] [200 true])
                    (wb/assert-eq! "beta HTTP 200 & exact"  [(:status rb) (get bb "exact-match")] [200 true])
                    (recur (+ k 1) (+ acc (get ba "dma-us") (get bb "dma-us"))))))
              wall-ms (/ (- (ec.time/monotonic :nanosecond) t0) 1000000.0)
              avg-dma (/ tot-dma 20.0)]
          (println (str "[proto25_mpk_ring_gpu_daemon] PASS | LIVE GPU=" (first (:gpus info))
                        " | 2 hardware-MPK tenant rings (pkeys=" (:pkey r-alpha) "/" (:pkey r-beta)
                        ", hw-mpk=" (:hw-mpk r-alpha) ") served 20 io_uring HTTP requests in " wall-ms " ms"
                        " | avg sealed zero-copy GPU DMA=" avg-dma " us/req!")))
        (finally
          (ec.http/stop! (:id srv))
          (actor/stop! daemon-actor)
          (ec.gpu/free-mpk-ring! (:id r-alpha))
          (ec.gpu/free-mpk-ring! (:id r-beta)))))))
