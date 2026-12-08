(ns test.ec.reactive.unified-image-dbsp-lens-test
  (:require [ec.dbsp      :as dbsp]
            [ec.dbsp-graph :as dg]
            [ec.image     :as img]
            [ec.lens      :as lens]
            [ec.workbench :as wb]))

;; ============================================================================
;; Phase 2 Verification:
;;   1. `ec.image` O(1) current-head + durable `ec.store` persistence across reopen
;;      + exact `as-of` time-travel + binary ETF `encode-deltas-since` / `apply-encoded-deltas`
;;   2. Unified `ec.dbsp` algebraic fusion + `:join` + `:count` + `:group-sum` + `:top-k`
;;      (plus 100% backwards compat with `ec.dbsp-graph`)
;;   3. Unified `ec.lens` UI putback + Cambria bidirectional schema migration verification
;; ============================================================================

;; 1. Persistent `ec.store`-backed bitemporal `ec.image` across reopen!
(let [dir (str "/tmp/ec_phase2_img_" (ec.time/monotonic :nanosecond))]
  (let [i0  (img/open-store-image dir)
        t1  (img/transact i0 [[:add :ord/1 :amt 100] [:add :ord/1 :region :eu]])
        t2  (img/transact (:image t1) [[:add :ord/1 :amt 450] [:add :ord/2 :amt 300]])
        _   (img/close-image! (:image t2))
        ;; Reopen from disk WAL — full bitemporal history + O(1) current head restored!
        re  (img/open-store-image dir)
        etf (img/encode-deltas-since re 1)
        m2  (img/apply-encoded-deltas (img/new-image) etf)]
    (try
      (wb/assert-eq! "reopened latest-tx == 2" (img/latest-tx re) 2)
      (wb/assert-eq! "O(1) current-world ord/1 amt == 450" (get-in (img/current-world re) [:ord/1 :amt]) 450)
      (wb/assert-eq! "as-of tx 1 ord/1 amt == 100" (get-in (img/as-of re 1) [:ord/1 :amt]) 100)
      (wb/assert-eq! "as-of tx 1 ord/2 absent" (get (img/as-of re 1) :ord/2) nil)
      (wb/assert-eq! "ETF delta sync transferred tx 2 ord/2" (get-in (img/current-world (:image m2)) [:ord/2 :amt]) 300)
      (finally
        (img/close-image! re)))))

;; 2. Unified `ec.dbsp` with algebraic fusion + `:join` + `:group-sum` + `:top-k`!
(let [v0 (-> (dbsp/compile-view
               [{:op :filter :pred (fn [r] (> (:amt r) 0))}
                {:op :filter :pred (fn [r] (not (:void? r)))}
                {:op :join   :key-fn :cust :merge-fn (fn [r reg] (assoc r :region reg))}
                {:op :group-sum :group-fn :region :val-fn :amt}
                {:op :top-k :k 2}])
             (dbsp/set-join-right :c1 :eu)
             (dbsp/set-join-right :c2 :us))
      [v1 _] (dbsp/step-batch v0 [[{:cust :c1 :amt 500 :void? false} 1]
                                  [{:cust :c2 :amt 900 :void? false} 1]
                                  [{:cust :c1 :amt 200 :void? true}  1]
                                  [{:cust :c2 :amt 300 :void? false} -1]])]
  (wb/assert-eq! "adjacent filters fused" (:fusions v0) 1)
  (wb/assert-eq! "DBSP joined EU total == 500" (get (:group-totals v1) :eu) 500)
  (wb/assert-eq! "DBSP joined US total after retraction == 600" (get (:group-totals v1) :us) 600)
  ;; Backwards compat via `ec.dbsp-graph`
  (let [gv0 (dg/compile-view [{:op :group-sum :group-fn :region :val-fn :amt}])
        [gv1 _] (dg/step-delta gv0 {:region :apac :amt 77} 1)]
    (wb/assert-eq! "ec.dbsp-graph facade works" (get (:group-totals gv1) :apac) 77)))

;; 3. Unified `ec.lens` (editable putback + Cambria migration round-trip law!)
(let [spec {:entity :cfg/tax :attr :bps :default 500 :valid? (fn [v] (and (>= v 0) (<= v 5000)))}
      bad  (lens/apply-lens-spec spec {} 99999)
      good (lens/apply-lens-spec spec {} 750)
      mig  (lens/make-migration-lens
             (fn [s] {:price-cents (* (:price-eur s) 100) :currency :eur})
             (fn [s] {:price-eur (quot (:price-cents s) 100)})
             (fn [s] (and (>= (:price-cents s) 0) (= (:currency s) :eur))))
      chk  (lens/verify-roundtrip mig [{:price-eur 0} {:price-eur 15} {:price-eur 240}])]
  (wb/assert-eq! "lens rejects invalid edit" (:ok bad) false)
  (wb/assert-eq! "lens commits valid edit" (:tx good) [[:add :cfg/tax :bps 750]])
  (wb/assert-eq! "Cambria migration round-trip law holds" (:ok chk) true)
  (wb/assert-eq! "Cambria checked 3 samples" (:passed chk) 3))

(println "[unified_image_dbsp_lens_test] ALL PHASE 2 CHECKS PASSED!")
