(ns test.ec.runtime.gpu-live-dom-and-mpk-daemon-test
  (:require [ec.compute.gpu.daemon   :as gd]
            [ui.render.web.gpu :as gld]
            [ec.dev.check.test]))

;; ============================================================================
;; Production Tests — Frontiers 24 & 25:
;;   1. Frontier 24: `ui.render.web.gpu` — GPU-resident `OpAtomicIAdd` GROUP BY SUM
;;      streaming minimal HTML patches over `io_uring` HTTP + validated `/putback`
;;      + bitemporal `/as-of/:tx` time-travel!
;;   2. Frontier 25: `ec.compute.gpu.daemon/start-mpk-gpu-daemon!` — Multi-tenant
;;      Pin-Once, Seal-Forever hardware-MPK zero-copy GPU ring pool inside
;;      a persistent `io_uring` HTTP sidecar!
;; ============================================================================

;; ----------------------------------------------------------------------------
;; 1. Frontier 24: GPU DBSP -> Live DOM + Putback + Time-Travel
;; ----------------------------------------------------------------------------
(let [init-grps (mapv (fn [i] (rem i 4)) (range 512))
      init-vals (mapv (fn [i] (+ 10 (rem (* i 11) 30))) (range 512))
      app       (gld/mount-gpu-live-dom!
                  {:title       "Live GPU Revenue Board"
                   :groups      [:eu :us :apac :latam]
                   :init-groups init-grps
                   :init-vals   init-vals
                   :lens-init   5000})]
  (try
    (let [ssr  (ec.http/request {:method "GET" :url (str (:url app) "/")})
          d1   (gld/push-gpu-delta! app [[0 500] [1 -200]])
          bad  (gld/putback-lens! app -50)
          good (gld/putback-lens! app 12000)
          t1   (gld/as-of-tx app 1)
          t3   (gld/as-of-tx app 3)]
      (ec.dev.check.test/assert-eq! "SSR 200 with lens"
                     [(:status ssr) (ec.str/contains? (:body ssr) "data-ec-lens=\"alert-threshold\"")]
                     [200 true])
      (ec.dev.check.test/assert-eq! "GPU delta HTTP 200" (:status d1) 200)
      (ec.dev.check.test/assert-eq! "GPU :eu total exact" (nth (:totals d1) 0) (+ (nth (:init-cpu app) 0) 500))
      (ec.dev.check.test/assert-eq! "GPU :us total exact" (nth (:totals d1) 1) (- (nth (:init-cpu app) 1) 200))
      (ec.dev.check.test/assert-eq! "HTML patch includes eu" (ec.str/contains? (:dom-patch d1) "data-ec-group=\"eu\"") true)
      (ec.dev.check.test/assert-eq! "HTML patch omits untouched apac" (ec.str/contains? (:dom-patch d1) "data-ec-group=\"apac\"") false)
      (ec.dev.check.test/assert-eq! "invalid putback rejected 422" (:status bad) 422)
      (ec.dev.check.test/assert-eq! "valid putback committed 200"  (:status good) 200)
      (ec.dev.check.test/assert-eq! "as-of tx=1 had 5000"  (:threshold t1) 5000)
      (ec.dev.check.test/assert-eq! "as-of tx=3 has 12000" (:threshold t3) 12000)
      (println (str "[gpu_live_dom_and_mpk_daemon_test] F24 PASS | gpu?=" (:gpu? app)
                    " | reactor=" (:reactor app)
                    " | OpAtomicIAdd dispatch=" (:dispatch-us d1) " us"
                    " | HTML patch=" (count (:dom-patch d1)) "B")))
    (finally
      (gld/stop-gpu-live-dom! app))))

;; ----------------------------------------------------------------------------
;; 2. Frontier 25: Multi-Tenant Pin-Once MPK Ring Pool Inside GPU Sidecar
;; ----------------------------------------------------------------------------
(let [daemon (gd/start-mpk-gpu-daemon!
               [{:name "alpha" :realm 211 :cap 1024}
                {:name "beta"  :realm 212 :cap 1024}])]
  (try
    (when (:gpu? daemon)
      (let [pa (:pkey (get (:tenants daemon) "alpha"))
            pb (:pkey (get (:tenants daemon) "beta"))]
        (when (and (:hw-mpk (get (:tenants daemon) "alpha"))
                   (:hw-mpk (get (:tenants daemon) "beta")))
          (ec.dev.check.test/assert-eq! "distinct hardware pkeys per tenant" (not= pa pb) true))))
    (let [ra (gd/tenant-dma! daemon "alpha" 3.0)
          rb (gd/tenant-dma! daemon "beta"  9.0)
          rc (gd/tenant-dma! daemon "ghost" 1.0)]
      (ec.dev.check.test/assert-eq! "alpha DMA 200 & exact" [(:status ra) (:exact-match ra)] [200 true])
      (ec.dev.check.test/assert-eq! "beta DMA 200 & exact"  [(:status rb) (:exact-match rb)] [200 true])
      (ec.dev.check.test/assert-eq! "unknown tenant 404"    (:status rc) 404)
      (println (str "[gpu_live_dom_and_mpk_daemon_test] F25 PASS | gpu?=" (:gpu? daemon)
                    " | pkeys=" (:pkey ra) "/" (:pkey rb)
                    " | hw-mpk=" (:hw-mpk ra)
                    " | sealed zero-copy DMA=" (:dma-us ra) " / " (:dma-us rb) " us")))
    (finally
      (gd/stop-mpk-gpu-daemon! daemon))))
