(ns test.ec.workspace.resumable-and-tx-test
  (:require [dev.source.transaction] [ec.core.conditions] [ec.data.views] [dev.test]))

;; ============================================================================
;; Living Lisp-Machine Workbench:
;;   1. Resumable Conditions & Restarts (in-place recovery without stack unwind)
;;   2. Atomic Multi-File Change Transactions (Stage -> Verify -> Commit -> Rollback)
;;   3. Reactive DBSP Minimal DOM Patch Frames
;; ============================================================================

;; 1. Resumable Conditions & Restarts:
;; Process a stream of raw records; when an invalid value arrives, signal a
;; condition offering `:use-value`, `:clamp`, and `:skip` restarts.
;; Outer policy chooses how to recover WITHOUT discarding already-processed items!
(defn parse-record [x]
  (ec.core.conditions/with-restarts
    {:use-value (fn [v] v)
     :clamp     (fn [lo hi] (if (< x lo) lo hi))
     :skip      (fn [] nil)}
    (fn []
      (if (and (int? x) (>= x 0) (<= x 100))
        x
        (ec.core.conditions/signal-condition {:type :out-of-range :value x})))))

(defn process-batch [xs]
  (reduce (fn [acc x]
            (let [v (parse-record x)]
              (if (nil? v) acc (conj acc v))))
          []
          xs))

;; Policy A: clamp out-of-range values to [0, 100] and continue processing the batch
(let [clamped (ec.core.conditions/with-condition-handler
                (fn [cond _restarts]
                  (when (= (:type cond) :out-of-range)
                    [:invoke :clamp 0 100]))
                (fn [] (process-batch [10 -5 42 250 99])))]
  (dev.test/assert-eq! "resumable clamp policy" clamped [10 0 42 100 99]))

;; Policy B: skip invalid entries without aborting the batch
(let [skipped (ec.core.conditions/with-condition-handler
                (fn [cond _restarts]
                  (when (= (:type cond) :out-of-range)
                    [:invoke :skip]))
                (fn [] (process-batch [10 -5 42 250 99])))]
  (dev.test/assert-eq! "resumable skip policy" skipped [10 42 99]))

;; Policy C: substitute default value via :use-value
(let [patched (ec.core.conditions/with-condition-handler
                (fn [cond _restarts]
                  (when (= (:type cond) :out-of-range)
                    [:invoke :use-value 50]))
                (fn [] (process-batch [10 -5 42])))]
  (dev.test/assert-eq! "resumable use-value policy" patched [10 50 42]))

;; 2. Atomic Multi-File Change Transaction with Verification & Instant Rollback
(let [dir (str (ec.sys/tmp-dir) "/ec_wb_tx_" (ec.sys/unique-id))
      f1  (str dir "/a.ec")
      f2  (str dir "/b.ec")]
  (ec.io.files/mkdir-p dir)
  (ec.io.files/write f1 "(def version 1)")
  (let [tx0 (-> (dev.source.transaction/begin-tx "upgrade-v2")
                (assoc :root dir)
                (dev.source.transaction/stage-write f1 "(def version 2)")
                (dev.source.transaction/stage-write f2 "(def added true)"))
        chk (dev.source.transaction/verify-tx tx0 (fn [e] (> (count (:content e)) 5)))]
    (dev.test/assert-eq! "tx pre-commit verify ok" (:ok chk) true)
    (dev.test/assert-eq! "tx checked count" (:checked chk) 2)
    ;; Disk untouched before commit
    (dev.test/assert-eq! "f1 unchanged before commit" (ec.io.files/read f1) "(def version 1)")
    (dev.test/assert-eq! "f2 absent before commit" (ec.io.files/exists? f2) false)
    ;; Commit atomically
    (let [tx1 (dev.source.transaction/commit-tx! tx0)]
      (dev.test/assert-eq! "tx status committed" (:status tx1) :committed)
      (dev.test/assert-eq! "f1 updated after commit" (ec.io.files/read f1) "(def version 2)")
      (dev.test/assert-eq! "f2 created after commit" (ec.io.files/read f2) "(def added true)")
      ;; One-call rollback restores f1 and removes newly created f2!
      (let [tx2 (dev.source.transaction/rollback-tx! tx1)]
        (dev.test/assert-eq! "tx status rolled-back" (:status tx2) :rolled-back)
        (dev.test/assert-eq! "f1 restored on rollback" (ec.io.files/read f1) "(def version 1)")
        (dev.test/assert-eq! "f2 removed on rollback" (ec.io.files/exists? f2) false))))
  (ec.io.files/rm-rf dir))

;; 3. DBSP Live Patch Frame Helper
(let [v     (ec.data.views/new)
      _     (ec.data.views/set-group! v 10 1)
      delta (ec.data.views/delta! v 1001 10 250 1)
      frame (ec.data.views/dbsp-patch :revenue-by-region delta {:source :orders :tx 99})]
  (dev.test/assert-eq! "dbsp patch op" (:op frame) :dbsp/patch)
  (dev.test/assert-eq! "dbsp patch group" (:group frame) 1)
  (dev.test/assert-eq! "dbsp patch total" (:total frame) 250)
  (dev.test/assert-eq! "dbsp patch provenance" (:tx (:provenance frame)) 99)
  (ec.data.views/drop! v))

(println "ALL resumable_and_tx_test checks passed!")
