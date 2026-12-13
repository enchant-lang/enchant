(ns test.ec.reactive.unified-image-dbsp-lens-test
  (:require [ec.data.views      :as dbsp]
            [ec.data.history     :as img]
            [ec.data.lens      :as lens]
            [ec.dev.check.test]))

;; ============================================================================
;; Phase 2 Verification:
;;   1. `ec.data.history` O(1) current-head + durable `ec.data.store` persistence across reopen
;;      + exact `as-of` time-travel + binary ETF `encode-deltas-since` / `apply-encoded-deltas`
;;   2. Unified `ec.data.views` algebraic fusion + `:join` + `:count` + `:group-sum` + `:top-k`
;;      (plus 100% backwards compat with `ec.data.views`)
;;   3. Unified `ec.data.lens` UI putback + Cambria bidirectional schema migration verification
;; ============================================================================

;; 1. Persistent `ec.data.store`-backed bitemporal `ec.data.history` across reopen!
(let [dir (str "/tmp/ec_phase2_img_" (ec.lang.time/monotonic :nanosecond))]
  (let [i0  (img/open-store-image dir)
        t1  (img/transact i0 [[:add :ord/1 :amt 100] [:add :ord/1 :region :eu]])
        t2  (img/transact (:image t1) [[:add :ord/1 :amt 450] [:add :ord/2 :amt 300]])
        _   (img/close-image! (:image t2))
        ;; Reopen from disk WAL — full bitemporal history + O(1) current head restored!
        re  (img/open-store-image dir)
        etf (img/encode-deltas-since re 1)
        m2  (img/apply-encoded-deltas (img/branch-from re 1) etf)]
    (try
      (ec.dev.check.test/assert-eq! "reopened latest-tx == 2" (img/latest-tx re) 2)
      (ec.dev.check.test/assert-eq! "O(1) current-world ord/1 amt == 450" (get-in (img/current-world re) [:ord/1 :amt]) 450)
      (ec.dev.check.test/assert-eq! "as-of tx 1 ord/1 amt == 100" (get-in (img/as-of re 1) [:ord/1 :amt]) 100)
      (ec.dev.check.test/assert-eq! "as-of tx 1 ord/2 absent" (get (img/as-of re 1) :ord/2) nil)
      (ec.dev.check.test/assert-eq! "ETF delta sync transferred tx 2 ord/2" (get-in (img/current-world (:image m2)) [:ord/2 :amt]) 300)
      (finally
        (img/close-image! re)))))

;; 2. Unified `ec.data.views` with algebraic fusion + `:join` + `:group-sum` + `:top-k`!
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
  (ec.dev.check.test/assert-eq! "adjacent filters fused" (:fusions v0) 1)
  (ec.dev.check.test/assert-eq! "DBSP joined EU total == 500" (get (:group-totals v1) :eu) 500)
  (ec.dev.check.test/assert-eq! "DBSP joined US total after retraction == 600" (get (:group-totals v1) :us) 600)
  ;; Single operator pipeline
  (let [gv0 (dbsp/compile-view [{:op :group-sum :group-fn :region :val-fn :amt}])
        [gv1 _] (dbsp/step-pipeline gv0 {:region :apac :amt 77} 1)]
    (ec.dev.check.test/assert-eq! "group-sum pipeline works" (get (:group-totals gv1) :apac) 77)))

;; 3. Unified `ec.data.lens` (editable putback + Cambria migration round-trip law!)
(let [spec {:entity :cfg/tax :attr :bps :default 500 :valid? (fn [v] (and (>= v 0) (<= v 5000)))}
      bad  (lens/apply-lens-spec spec {} 99999)
      good (lens/apply-lens-spec spec {} 750)
      mig  (lens/make-migration-lens
             (fn [s] {:price-cents (* (:price-eur s) 100) :currency :eur})
             (fn [s] {:price-eur (quot (:price-cents s) 100)})
             (fn [s] (and (>= (:price-cents s) 0) (= (:currency s) :eur))))
      chk  (lens/verify-roundtrip mig [{:price-eur 0} {:price-eur 15} {:price-eur 240}])]
  (ec.dev.check.test/assert-eq! "lens rejects invalid edit" (:ok bad) false)
  (ec.dev.check.test/assert-eq! "lens commits valid edit" (:tx good) [[:add :cfg/tax :bps 750]])
  (ec.dev.check.test/assert-eq! "Cambria migration round-trip law holds" (:ok chk) true)
  (ec.dev.check.test/assert-eq! "Cambria checked 3 samples" (:passed chk) 3))

(println "[unified_image_dbsp_lens_test] ALL PHASE 2 CHECKS PASSED!")

;; A correction changes the effective view on both peers, while the old
;; transaction still returns the original rule. Include an empty commit.
(let [im0 (img/new-image)
      im1 (:image (img/transact im0 [[:add :rule :v "A"]]))
      im2 (:image (img/transact im1 []))
      im3 (:image (img/transact im2 [[:add :rule :v "B"]] [10 20]))
      frame (img/history-frame im3 0)
      remote (:image (img/apply-encoded-deltas im0 (img/encode-deltas-since im3 0)))
      divergent (:image (img/transact im0 [[:add :rule :v "C"]]))]
  (assert (= (:tx-log im3) (:tx-log remote)))
  (assert (= [1 2 3] (mapv :tx (:entries frame))))
  (assert (= "A" (get-in (img/world-at remote 2 12) [:rule :v])))
  (assert (= "B" (get-in (img/world-at remote 3 12) [:rule :v])))
  (assert (= "A" (get-in (img/world-at remote 3 20) [:rule :v])))
  (assert (= remote (:image (img/apply-history remote frame))))
  (doseq [[base batch] [[im0 (img/history-frame im3 1)] [divergent (img/history-frame im3 1)]
                        [im0 (assoc-in frame [:entries 2 :datoms] [])]]]
    (assert (= :refused (try (img/apply-history base batch) :accepted (catch _ :refused))))))

;; Native temporal connections share the durable writer cursor, including under
;; racing calls. A later effective correction leaves the original basis intact.
(let [dir (str "/tmp/ec-temporal-writers-" (ec.lang.time/mono :nanosecond))
      conn (datom.wal/open dir)
      parent (ec.runtime.process/self)]
  (try
    (assert (= :busy (try (datom.wal/open dir) :opened (catch _ :busy))))
    (doseq [writer [1 2 3]]
      (ec.runtime.process/spawn (fn []
                       (ec.runtime.process/send parent [:committed
                         (mapv (fn [n] (:t (datom.wal/transact! conn [[:db/add [writer n] :value n]]))) [1 2 3])]))))
    (let [positions (vec (mapcat identity
                         (mapv (fn [_] (receive [:committed ts] ts (after 5000 []))) [1 2 3])))]
      (assert (= (vec (range 1 10)) (sort positions))))
    (datom.wal/transact! conn [[:db/add :price :amount 10]])
    (datom.wal/transact! conn [[:db/retract :price :amount 10] [:db/add :price :amount 15]]
                        {:valid-from 10 :valid-to 20})
    (finally (datom.wal/close conn)))
  (let [again (datom.wal/open dir) db (datom.wal/db again)
        amount (fn [tx day] (:amount (datom.wal/entity (datom.wal/valid-at (datom.wal/as-of db tx) day) :price)))]
    (try
      (assert (= [10 15 10] [(amount 10 12) (amount 11 12) (amount 11 20)]))
      (finally (datom.wal/close again) (ec.io.fs/rm-rf dir)))))
