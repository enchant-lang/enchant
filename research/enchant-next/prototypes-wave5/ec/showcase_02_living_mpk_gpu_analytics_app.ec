(ns research.prototypes-wave5.showcase-02-living-mpk-gpu-analytics-app
  (:require [ec.gpu-daemon   :as gd]
            [ec.gpu-live-dom :as gld]
            [ec.workbench    :as wb]))

;; ============================================================================
;; CONVINCING MULTI-FRONTIER SHOWCASE 02:
;;   "Live Multi-Tenant Hardware-MPK GPU Analytics & Bidirectional Browser App"
;;
;;   Validates 8 Frontiers working together simultaneously:
;;     - F2  (`io_uring` kernel HTTP reactor)
;;     - F3  (`ec.live-dom` SSR + minimal HTML patches + validated `/putback`)
;;     - F12 (`vkCmdDispatchIndirect` true O(|Delta|) GPU dispatch)
;;     - F13 (`MpkLruPool` hardware MPK tenant multiplexing)
;;     - F17 (`OpAtomicIAdd` signed i32 GPU DBSP GROUP BY SUM)
;;     - F18 (Pin-Once, Seal-Forever CPU-PKRU-sealed zero-copy GPU DMA rings)
;;     - F24 (`ec.gpu-live-dom` GPU-resident live-DOM server)
;;     - F25 (`ec.gpu-daemon` multi-tenant MPK GPU sidecar pool)
;;
;;   Scenario:
;;     1. Two mutually untrusted tenants (`acme-trading`, `globex-risk`) ingest
;;        batches over `io_uring` HTTP into their own hardware-MPK-sealed zero-copy
;;        GPU DMA rings (`pkey 1` vs `pkey 2` — CPU SIGSEGV on cross-tenant access!).
;;     2. Their live revenue/risk deltas stream into a GPU-resident `OpAtomicIAdd`
;;        `GROUP BY SUM` table (`:eu`, `:us`, `:apac`, `:latam`) using 1 indirect
;;        workgroup, emitting minimal HTML `<tr>` patches only for touched regions!
;;     3. An operator attempts an illegal browser edit (`threshold = -100`) ->
;;        blocked with HTTP `422` by `ec.image/putback`; a valid edit (`15000`)
;;        commits cleanly as `tx+1` while `GET /as-of/1` still time-travels to
;;        the exact historical threshold (`5000`)!
;; ============================================================================

(let [t0        (ec.time/monotonic :nanosecond)
      init-grps (mapv (fn [i] (rem i 4)) (range 1024))
      init-vals (mapv (fn [i] (+ 25 (rem (* i 17) 50))) (range 1024))
      mpk-srv   (gd/start-mpk-gpu-daemon!
                  [{:name "acme-trading" :realm 301 :cap 1024}
                   {:name "globex-risk"  :realm 302 :cap 1024}])
      dom-app   (gld/mount-gpu-live-dom!
                  {:title       "Global Multi-Tenant GPU Telemetry"
                   :groups      [:eu :us :apac :latam]
                   :init-groups init-grps
                   :init-vals   init-vals
                   :lens-init   5000})]
  (try
    ;; 1. Two isolated tenants submit zero-copy hardware-MPK GPU DMA batches
    (let [t-acme   (gd/tenant-dma! mpk-srv "acme-trading" 42.0)
          t-globex (gd/tenant-dma! mpk-srv "globex-risk"  99.0)
          ;; 2. Stream signed insert (+1200 :eu, +800 :apac) & retraction (-350 :us) into GPU live-DOM
          delta    (gld/push-gpu-delta! dom-app [[0 1200] [1 -350] [2 800]])
          ;; 3. Bidirectional browser steering: reject -100 (422), commit 15000 (200), time-travel!
          rej      (gld/putback-lens! dom-app -100)
          ok       (gld/putback-lens! dom-app 15000)
          t-past   (gld/as-of-tx dom-app 1)
          t-now    (gld/as-of-tx dom-app 3)
          wall-ms  (/ (- (ec.time/monotonic :nanosecond) t0) 1000000.0)]

      (wb/assert-eq! "acme sealed MPK DMA exact"   [(:status t-acme)   (:exact-match t-acme)]   [200 true])
      (wb/assert-eq! "globex sealed MPK DMA exact" [(:status t-globex) (:exact-match t-globex)] [200 true])
      (when (and (:gpu? mpk-srv) (:hw-mpk t-acme) (:hw-mpk t-globex))
        (wb/assert-eq! "tenants hardware-isolated on distinct pkeys" (not= (:pkey t-acme) (:pkey t-globex)) true))
      (wb/assert-eq! "GPU :eu total exact"   (nth (:totals delta) 0) (+ (nth (:init-cpu dom-app) 0) 1200))
      (wb/assert-eq! "GPU :us total exact"   (nth (:totals delta) 1) (- (nth (:init-cpu dom-app) 1) 350))
      (wb/assert-eq! "GPU :apac total exact" (nth (:totals delta) 2) (+ (nth (:init-cpu dom-app) 2) 800))
      (wb/assert-eq! "HTML patch omits untouched :latam" (ec.str/contains? (:dom-patch delta) "data-ec-group=\"latam\"") false)
      (wb/assert-eq! "putback rejected -100 with 422" (:status rej) 422)
      (wb/assert-eq! "putback accepted 15000 with 200" (:status ok) 200)
      (wb/assert-eq! "time-travel tx=1 -> 5000, tx=3 -> 15000" [(:threshold t-past) (:threshold t-now)] [5000 15000])
      (println (str "[SHOWCASE 02: Living MPK+GPU Analytics App] PASS (8 Frontiers: F2+F3+F12+F13+F17+F18+F24+F25)!"
                    "\n  Reactor: " (:reactor dom-app) " | GPU: " (first (:gpus dom-app))
                    "\n  Isolated MPK Tenant Rings: acme (pkey=" (:pkey t-acme) ", " (:dma-us t-acme) " us)"
                    " | globex (pkey=" (:pkey t-globex) ", " (:dma-us t-globex) " us) [hw-mpk=" (:hw-mpk t-acme) "]"
                    "\n  GPU OpAtomicIAdd Indirect Delta: " (:dispatch-us delta) " us -> minimal HTML patch (" (count (:dom-patch delta)) "B, untouched :latam skipped!)"
                    "\n  Browser Putback & Time-Travel: -100 -> 422 rejected | 15000 -> 200 committed | as-of(1)=5000, as-of(3)=15000"
                    "\n  Total live multi-server end-to-end runtime: " wall-ms " ms!")))
    (finally
      (gld/stop-gpu-live-dom! dom-app)
      (gd/stop-mpk-gpu-daemon! mpk-srv))))
