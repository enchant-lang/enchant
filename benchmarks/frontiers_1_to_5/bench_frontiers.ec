(ns bench.frontiers-1-to-5
  "End-to-end executable verification & benchmark suite for Frontiers 1–5."
  (:require [live.wire-patch :as wp]
            [live.multiverse :as mv]
            [live.self-evolving :as se]))

(defn now-ms [] (/ (ec.core.time/monotonic-time :microsecond) 1000.0))
(defn now-us [] (ec.core.time/monotonic-time :microsecond))

;; Fast O(N) entity builder (warmed onto Bytecode VM + Op::ConjMove FBIP)
(defn build-entities [n]
  (loop [i 0 r3 0 r5 0 r7 0 r2 0 r20 0 acc []]
    (if (< i n)
      (let [m (-> {}
                  (assoc :id i)
                  (assoc :status (if (= r3 0) :open (if (= r3 1) :review :done)))
                  (assoc :priority r5)
                  (assoc :score (* (+ r7 1) 10))
                  (assoc :active (= r2 0))
                  (assoc :owner-id r20))]
        (recur (inc i)
               (if (= r3 2) 0 (inc r3))
               (if (= r5 4) 0 (inc r5))
               (if (= r7 6) 0 (inc r7))
               (if (= r2 1) 0 1)
               (if (= r20 19) 0 (inc r20))
               (conj acc m)))
      acc)))

(dotimes [_ 6] (build-entities 10))
(def entities-50k (build-entities 50000))
(def entities-100k (build-entities 100000))

;; ============================================================================
;; FRONTIER 1: Wire-Compiled Binary/Slot Patching (Bypass HTML + VDOM)
;; ============================================================================
(println "=== FRONTIER 1: Wire-Compiled Slot Patching ===")
(let [tpl (wp/compile-wire-template
            {:id "tasks-table-row"
             :tag :tr
             :holes [{:attr :title :class "t-title"}
                     {:attr :status :class "t-status"}
                     {:attr :priority :class "t-prio"}
                     {:attr :score :class "t-score"}]})
      single-delta [[42 :status :done true]]
      batch-100 (loop [i 0 acc []]
                  (if (>= i 100)
                    acc
                    (recur (+ i 1) (conj acc [i :score (* (+ i 1) 10) true]))))
      irrel-delta [[42 :internal/audit-ts 1796820000 true]]
      _ (dotimes [_ 6] (wp/encode-slot-patches tpl single-delta))
      r1 (wp/encode-slot-patches-batch tpl single-delta)
      r-irrel (wp/encode-slot-patches-batch tpl irrel-delta)
      t0 (now-us)
      _ (dotimes [_ 1000] (wp/encode-slot-patches tpl single-delta))
      t-1k-us (- (now-us) t0)
      t1 (now-us)
      r100 (wp/encode-slot-patches-batch tpl batch-100)
      t-100-us (- (now-us) t1)]
  (println (str "  Skeleton sent ONCE:    " (count (:skeleton-html tpl)) " bytes | JS runtime: " (count wp/browser-runtime-js) " bytes"))
  (println (str "  1-cell live patch:     " (:bytes r1) " bytes (" (subs (:frame r1) 0 (- (count (:frame r1)) 1)) ") | " (/ t-1k-us 1000.0) " us/update"))
  (println (str "  100-row live patch:    " (:bytes r100) " bytes | " (/ t-100-us 1000.0) " ms"))
  (println (str "  Irrelevant attr patch: " (:bytes r-irrel) " bytes (zero-work short-circuit)")))

;; ============================================================================
;; FRONTIER 2: O(Δ) Time-Travel & Zero-Copy Multiverse Branching
;; ============================================================================
(println "\n=== FRONTIER 2: O(Δ) Time-Travel & Zero-Copy Multiverse ===")
(let [world (mv/create-world entities-50k [:status :priority :score] :id)
      cid (mv/col-id world)
      base-sum (ec.col/query-sum cid :score [:status :open])

      ;; Record 50 transactions
      t-tx0 (now-ms)
      _ (dotimes [t 50]
          (mv/transact! world [[(* t 3) :score 1000 true]]))
      t-tx-ms (- (now-ms) t-tx0)
      after-tx-sum (ec.col/query-sum cid :score [:status :open])

      ;; Rewind all 50 transactions back to tx 0 in O(Δ)
      t-rw0 (now-ms)
      _ (mv/rewind-to! world 0)
      t-rw-ms (- (now-ms) t-rw0)
      rewound-sum (ec.col/query-sum cid :score [:status :open])

      ;; Fast-forward back to tx 50 in O(Δ)
      t-ff0 (now-ms)
      _ (mv/fast-forward-to! world 50)
      t-ff-ms (- (now-ms) t-ff0)
      ff-sum (ec.col/query-sum cid :score [:status :open])

      ;; Zero-copy What-If Multiverse fork over 50,000 entities
      t-fk0 (now-us)
      br (mv/fork-branch world "what-if-slip-2w")
      t-fk-us (- (now-us) t-fk0)
      _ (mv/branch-transact! br [[0 :score 7777 true] [3 :status :blocked true]])
      main-0 (:score (mv/get-entity world 0))
      br-0 (:score (mv/branch-get br 0))
      _ (mv/discard-branch! br)]
  (println (str "  50,000-entity world | 50 O(Δ) txs: " t-tx-ms " ms"))
  (println (str "  Rewind 50 txs -> tx 0: " t-rw-ms " ms (" (/ (* t-rw-ms 1000.0) 50.0) " us/tx) | exact restore?=" (= base-sum rewound-sum)))
  (println (str "  Fast-forward -> tx 50: " t-ff-ms " ms (" (/ (* t-ff-ms 1000.0) 50.0) " us/tx) | exact match?=" (= after-tx-sum ff-sum)))
  (println (str "  Zero-copy fork (50k):  " t-fk-us " us | isolated?=" (and (= main-0 1000) (= br-0 7777)))))

;; ============================================================================
;; FRONTIER 3: DBSP-to-JIT Fused x86_64 Query Compilation
;; ============================================================================
(println "\n=== FRONTIER 3: DBSP-to-JIT Fused x86_64 Query Kernel ===")
(let [col-id (ec.col/build entities-100k [:status :priority :score :active :owner-id] :id)
      preds [[:status := :open] [:priority :>= 3] [:active := true]]

      t-comp0 (now-us)
      qid (ec.col/compile-query col-id :score preds)
      t-comp-us (- (now-us) t-comp0)

      ;; Warmup
      ans (ec.col/run-compiled-query qid)
      iters 200
      t-run0 (now-ms)
      _ (dotimes [_ iters] (ec.col/run-compiled-query qid))
      t-run-ms (/ (- (now-ms) t-run0) iters)

      ;; Verify live O(Δ) reflection without recompiling the x86_64 kernel!
      ;; Row 18: status=open(0), priority=3(>=3), active=true(0), old score=50
      _ (ec.col/apply-deltas! col-id [[18 :score 99999 true]])
      ans-after-delta (ec.col/run-compiled-query qid)
      delta-diff (- ans-after-delta ans)]
  (println (str "  Compile 3-predicate query -> x86_64 RX kernel: " t-comp-us " us"))
  (println (str "  100,000 rows x 200 scans | per-scan = " t-run-ms " ms | sum = " ans))
  (println (str "  Live O(Δ) update (+99949) reflected with ZERO recompile: diff = " delta-diff " (exact?=" (= delta-diff 99949) ")")))

;; ============================================================================
;; FRONTIER 4: Zero-Copy Cross-Process mmap Columnar Slab (Export)
;; ============================================================================
(println "\n=== FRONTIER 4: Zero-Copy Cross-Process mmap Columnar Slab ===")
(let [col-id (ec.col/build entities-50k [:status :score :active] :id)
      expected-sum (ec.col/query-sum col-id :score [:status :open :active true])
      t0 (now-ms)
      exp (ec.slab/export-columnar col-id "/tmp/ec_frontier4_test.slab")
      t-exp (- (now-ms) t0)]
  (println (str "  Exported 50,000 rows -> /tmp/ec_frontier4_test.slab in " t-exp " ms (" (:bytes exp) " bytes)"))
  (println (str "  Expected Process-B sum = " expected-sum)))

;; ============================================================================
;; FRONTIER 5: Self-Aware, Self-Specializing Live Runtime
;; ============================================================================
(println "\n=== FRONTIER 5: Self-Aware ANF Graph + Auto-Specializing Runtime ===")
(let [g (se/create-graph)
      src-v1 "(ns app.pricing)\n(defn calc-total [price qty] (* price qty))\n(defn format-badge [x] (calc-total x 2))"
      src-v2-safe "(ns app.pricing)\n(defn calc-total [price qty] (+ (* price qty) 1))\n(defn format-badge [x] (calc-total x 2))"
      src-v2-drift "(ns app.pricing)\n(defn calc-total [price qty tax] (+ (* price qty) tax))\n(defn format-badge [x] (calc-total x 2 1))"
      t0 (now-us)
      reg (se/register-module! g :app/pricing src-v1)
      t-reg (- (now-us) t0)
      _ (se/register-view-deps! g :view/checkout-summary ["calc-total" "format-badge"])
      _ (se/register-view-deps! g :view/sidebar-nav ["render-nav"])

      t1 (now-us)
      prop-safe (se/propose-hot-edit g :app/pricing src-v2-safe)
      t-prop (- (now-us) t1)
      prop-drift (se/propose-hot-edit g :app/pricing src-v2-drift)

      ;; Runtime-guided auto-specialization test
      col-id (ec.col/build entities-50k [:status :score] :id)
      runner (se/create-adaptive-runner col-id 3)
      r1 (se/run-adaptive-sum runner :score [[:status := :open]])
      r2 (se/run-adaptive-sum runner :score [[:status := :open]])
      r3 (se/run-adaptive-sum runner :score [[:status := :open]])
      r4 (se/run-adaptive-sum runner :score [[:status := :open]])]
  (println (str "  In-process ANF mount:      " t-reg " us | defs=" (:defs reg) " | nodes=" (:nodes reg)))
  (println (str "  Safe hot-edit analysis:    " t-prop " us | safe?=" (:safe? prop-safe) " | affected-views=" (:affected-views prop-safe)))
  (println (str "  Arity-drift gate caught:   safe?=" (:safe? prop-drift) " | drift=" (:drift prop-drift)))
  (println (str "  Auto-specialization tiers: call1=" (:tier r1) " -> call3=" (:tier r3) " -> call4=" (:tier r4) " | val=" (:value r4))))
