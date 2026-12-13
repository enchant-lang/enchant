(ns test.ec.reactive.live-ws-dbsp-putback-test
  (:require [ec.data.views :as dg]
            [ec.data.history :as img]
            [ec.data.views.service :as lr]
            [ec.runtime.concurrent.actor :as actor]
            [ec.dev.check.test]))

;; ============================================================================
;; Workstream D Verification:
;;   1. Algebraic DBSP fusion (`filter+filter`, `map+map`)
;;   2. Incremental `distinct` + `group-sum` + `top-k` across inserts & retracts
;;   3. Live stackless M:N `ec.data.views.service/mount-dbsp!` broadcasting O(|delta|)
;;      patches over PubSub + bidirectional `ec.data.history/putback` + time-travel `as-of`
;; ============================================================================

;; 1. Algebraic operator fusion + O(|delta|) incremental pipeline
(let [stages [{:op :filter :pred (fn [r] (> (:amt r) 0))}
              {:op :filter :pred (fn [r] (not (:void? r)))}
              {:op :map    :fn   (fn [r] (assoc r :cents (* (:amt r) 100)))}
              {:op :map    :fn   (fn [r] (assoc r :weighted (+ (:cents r) 10)))}
              {:op :distinct :key-fn :id}
              {:op :group-sum :group-fn :region :val-fn :weighted}
              {:op :top-k :k 2}]
      v0     (dg/compile-view stages)]
  ;; 2 adjacent filters fused + 2 adjacent maps fused = 2 algebraic fusions!
  (ec.dev.check.test/assert-eq! "algebraic fusion merged 2 pairs" (:fusions v0) 2)
  (ec.dev.check.test/assert-eq! "plan reduced from 7 -> 5 stages" (count (:plan v0)) 5)

  ;; Filtered-out row produces zero patches
  (let [[v1 p1] (dg/step-pipeline v0 {:id 1 :region :eu :amt 50 :void? true} 1)]
    (ec.dev.check.test/assert-eq! "voided row filtered cleanly" p1 [])
    ;; Valid inserts + duplicate distinct suppression
    (let [[v2 p2] (dg/step-pipeline v1 {:id 2 :region :eu :amt 10 :void? false} 1)
          [v3 p3] (dg/step-pipeline v2 {:id 2 :region :eu :amt 10 :void? false} 1) ; duplicate id 2 -> suppressed by distinct!
          [v4 p4] (dg/step-pipeline v3 {:id 3 :region :us :amt 25 :void? false} 1)]
      (ec.dev.check.test/assert-eq! "eu total after id 2 (10*100+10=1010)" (get (:group-totals v2) :eu) 1010)
      (ec.dev.check.test/assert-eq! "duplicate id 2 suppressed by distinct" p3 [])
      (ec.dev.check.test/assert-eq! "us total after id 3 (25*100+10=2510)" (get (:group-totals v4) :us) 2510)
      ;; Top-K leader is [:us 2510] then [:eu 1010]
      (let [topk (nth p4 (- (count p4) 1))]
        (ec.dev.check.test/assert-eq! "top-k patch emitted" (:op topk) :top-k-patch)
        (ec.dev.check.test/assert-eq! "top-1 is :us" (first (first (:top topk))) :us))
      ;; Retract id 3 (-1) -> :us drops cleanly to 0
      (let [[v5 _] (dg/step-pipeline v4 {:id 3 :region :us :amt 25 :void? false} -1)]
        (ec.dev.check.test/assert-eq! "retract removed :us bucket" (get (:group-totals v5) :us) nil)))))

;; 2. Live reactive M:N server + PubSub patch fan-out + bidirectional putback + time-travel
(let [topic "live-dashboard-sales"
      _     (ec.pubsub/subscribe topic (ec.runtime.process/self))
      srv   (lr/mount-dbsp!
              topic
              [{:op :filter    :pred (fn [r] (> (:amount r) 0))}
               {:op :group-sum :group-fn :team :val-fn :amount}])]
  ;; Push live delta -> subscriber immediately receives minimal patch frame over PubSub!
  (lr/push-delta! srv {:id :ord-1 :team :core :amount 400} 1)
  (let [frame (receive msg msg (after 1000 :timeout))]
    (ec.dev.check.test/assert-eq! "subscriber got live patch op" (:op frame) :live/dbsp-patches)
    (ec.dev.check.test/assert-eq! "subscriber patch total = 400" (:total (first (:patches frame))) 400))

  ;; Bidirectional UI putback lens (dollars string -> cents int, validated >= 0)
  (let [proj   (img/project-editable {:db/id :cfg/pricing :price-cents 1000}
                                     :price-cents
                                     (fn [c] (/ c 100))
                                     (fn [d] (* d 100))
                                     (fn [d] (and (int? d) (>= d 0))))
        bad    (lr/apply-putback! srv proj -5)
        good   (lr/apply-putback! srv proj 25)]
    (ec.dev.check.test/assert-eq! "putback rejects invalid negative edit" (:ok bad) false)
    (ec.dev.check.test/assert-eq! "putback commits valid edit" (:op good) :live/putback-committed)
    ;; Drain broadcast frame for putback
    (let [pb-frame (receive msg msg (after 1000 :timeout))]
      (ec.dev.check.test/assert-eq! "pubsub fanned out putback tx" (:op pb-frame) :live/putback-committed))
    ;; Verify current snapshot & time-travel as-of tx 1 (before putback!)
    (let [snap (lr/snapshot srv)
          t1   (lr/as-of srv 1)]
      (ec.dev.check.test/assert-eq! "latest world has price-cents = 2500" (get-in (:world snap) [:cfg/pricing :price-cents]) 2500)
      (ec.dev.check.test/assert-eq! "time-travel as-of tx 1 predates putback" (get t1 :cfg/pricing) nil)))

  (ec.pubsub/unsubscribe topic (ec.runtime.process/self))
  (actor/stop! srv))

(println "ALL live_ws_dbsp_putback_test checks passed!")
