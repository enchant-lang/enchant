(ns test.ec.datom.retention-coverage-evidence-test
  (:require [datom :as d]
            [datom.replica.evidence :as evidence]
            [datom.store.retention :as ret]
            [dev.test]
            [integrations.sync.coverage :as cov]))

;; ── M16: Bounded retention, slow-consumer expiry, and byte admission ────────
(let [r0 (ret/make-tracker {:head-tx 100
                            :max-lag-tx 50
                            :max-idle-ms 5000
                            :max-pin-ms 2000
                            :max-bytes 1000
                            :category-budgets {:staging 600 :views 600}})
      r1 (-> r0
             (ret/pin-reader "reader-a" 95 1000 1000)
             (ret/register-subscriber "sub-fast" 98 1000)
             (ret/register-subscriber "sub-slow" 40 1000)
             (ret/admit-bytes "stage-1" :staging 500)
             (ret/admit-bytes "view-1" :views 400))]
  (dev.test/assert-eq! "safe reclaim pinned by slow subscriber at 40" (ret/safe-reclaim-tx r1) 40)

  ;; Byte budget fails closed before exceeding total (1000) or category (600)
  (let [cat-err (try (ret/admit-bytes r1 "stage-2" :staging 150) nil (catch e (ex-data e)))
        tot-err (try (ret/admit-bytes r1 "view-2" :views 150) nil (catch e (ex-data e)))]
    (dev.test/assert-eq! "staging category cap enforced" (:kind cat-err) :budget-exceeded)
    (dev.test/assert-eq! "total budget cap enforced" (:kind tot-err) :budget-exceeded))

  ;; Sweep at t=2100: reader-a expired (ttl 1000), sub-slow expired (lag 60 > 50)!
  (let [sw (ret/sweep-stalled r1 2100)
        r2 (:state sw)]
    (dev.test/assert-eq! "reader-a expired" (:expired-readers sw) ["reader-a"])
    (dev.test/assert-eq! "sub-slow expired for lag"
                         (mapv (juxt :id :reason) (:expired-subscribers sw))
                         [["sub-slow" :lag-exceeded]])
    (dev.test/assert-eq! "reclaim floor jumps from 40 to 98" (:safe-reclaim-tx sw) 98)

    ;; Stalled subscriber ack fails closed with :resnapshot-required
    (let [ack-err (try (ret/ack-subscriber r2 "sub-slow" 45 2200) nil (catch e (ex-data e)))]
      (dev.test/assert-eq! "stalled subscriber must resnapshot" (:kind ack-err) :resnapshot-required))

    ;; Resnapshot re-enrolls sub-slow cleanly at head 100, and releasing bytes restores headroom
    (let [r3 (-> r2
                 (ret/resnapshot-subscriber "sub-slow" 100 2300)
                 (ret/ack-subscriber "sub-fast" 100 2300)
                 (ret/release-bytes "stage-1")
                 (ret/admit-bytes "stage-2" :staging 550))]
      (dev.test/assert-eq! "reclaim floor reaches head 100" (ret/safe-reclaim-tx r3) 100)
      (dev.test/assert-eq! "byte accounting exact after release & reuse" (:used-bytes r3) 950))))

;; ── M17: Three-valued coverage & fail-closed CRM action authorization ───────
;; Question: "Customer paid AND has NO next appointment AND advisor available"
(let [t-now 10000
      paid-ok      (cov/observe {:observed-at 9000 :expires-at 12000 :complete? true :matches? true :value {:paid 500}} t-now)
      appt-absent  (cov/observe {:observed-at 9500 :expires-at 11000 :complete? true :matches? false} t-now)
      appt-present (cov/observe {:observed-at 9500 :expires-at 11000 :complete? true :matches? true :value {:appt "tue"}} t-now)
      appt-stale   (cov/observe {:observed-at 1000 :expires-at 5000  :complete? true :matches? false} t-now)
      appt-partial (cov/observe {:observed-at 9500 :expires-at 11000 :complete? false :matches? false} t-now)
      adv-ok       (cov/observe {:observed-at 9500 :expires-at 11000 :complete? true :matches? true :value {:advisor "Ada"}} t-now)]
  ;; Case A: Paid + COMPLETE calendar shows NO appointment + advisor available => :allow!
  (let [cond-a (cov/join-all [paid-ok (cov/negate appt-absent) adv-ok])
        act-a  (cov/authorize-action cond-a true)]
    (dev.test/assert-eq! "complete absence enables follow-up" (:decision act-a) :allow))

  ;; Case B: Paid + calendar shows existing appointment => :skip-absent!
  (let [cond-b (cov/join-all [paid-ok (cov/negate appt-present) adv-ok])
        act-b  (cov/authorize-action cond-b true)]
    (dev.test/assert-eq! "existing appointment skips follow-up" (:decision act-b) :skip-absent))

  ;; Case C: Paid + STALE calendar => not(:unknown) = :unknown => :defer-unknown (NO false reminder!)
  (let [cond-c (cov/join-all [paid-ok (cov/negate appt-stale) adv-ok])
        act-c  (cov/authorize-action cond-c true)]
    (dev.test/assert-eq! "stale calendar defers instead of false reminder" (:decision act-c) :defer-unknown)
    (dev.test/assert-eq! "stale reason preserved" (:reasons act-c) [:stale-expired]))

  ;; Case D: Paid + PARTIAL/incomplete calendar page => :defer-unknown!
  (let [cond-d (cov/join-all [paid-ok (cov/negate appt-partial) adv-ok])
        act-d  (cov/authorize-action cond-d true)]
    (dev.test/assert-eq! "incomplete pagination defers" (:decision act-d) :defer-unknown)
    (dev.test/assert-eq! "incomplete reason preserved" (:reasons act-d) [:incomplete-coverage]))

  ;; Case E: Grant revoked at delivery time => :deny-revoked even when coverage is :present!
  (let [cond-e (cov/join-all [paid-ok (cov/negate appt-absent) adv-ok])
        act-e  (cov/authorize-action cond-e false)]
    (dev.test/assert-eq! "revoked grant denies release" (:decision act-e) :deny-revoked)))

;; ── M18: Distributed trace validator + self-invalidating evidence ledger ────
;; 1. Clean trace passes all 6 laws
(let [good-trace [{:kind :fenced-write :resource "orders" :epoch 1 :owner "e1"}
                  {:kind :fenced-write :resource "orders" :epoch 2 :owner "e2"}
                  {:kind :raft-leader  :term 1 :node :n1}
                  {:kind :raft-leader  :term 2 :node :n2}
                  {:kind :raft-commit  :node :n1 :index 1 :cmd-id "c1"}
                  {:kind :raft-commit  :node :n2 :index 1 :cmd-id "c1"}
                  {:kind :dbsp-step    :view :v1 :incremental #{[1 2]} :oracle #{[1 2]}}
                  {:kind :escrow-audit :pool "seats" :issued 10 :unspent 3 :in-transit 2 :consumed 5}
                  {:kind :disclosure   :scope "cal" :at 100}
                  {:kind :grant-revoke :scope "cal" :at 200}]
      res (evidence/validate-trace good-trace)]
  (dev.test/assert-eq! "clean trace passes all 6 laws" (:ok? res) true)
  (dev.test/assert-eq! "checked all 10 events" (:checked-events res) 10))

;; 2. Seeded violations are EACH caught independently by their designated law
(let [bad-trace [{:kind :fenced-write :resource "orders" :epoch 3 :owner "e2"}
                 {:kind :fenced-write :resource "orders" :epoch 2 :owner "e1"}  ;; non-monotonic!
                 {:kind :raft-leader  :term 4 :node :n1}
                 {:kind :raft-leader  :term 4 :node :n2}                       ;; split-brain!
                 {:kind :raft-commit  :node :n1 :index 5 :cmd-id "cA"}
                 {:kind :raft-commit  :node :n2 :index 5 :cmd-id "cB"}         ;; log divergence!
                 {:kind :dbsp-step    :view :v1 :incremental #{[1]} :oracle #{[2]}} ;; oracle mismatch!
                 {:kind :escrow-audit :pool "seats" :issued 10 :unspent 6 :in-transit 2 :consumed 5} ;; inflation!
                 {:kind :grant-revoke :scope "cal" :at 200}
                 {:kind :disclosure   :scope "cal" :at 205}]                   ;; post-revocation leak!
      res (evidence/validate-trace bad-trace)
      laws (set (map :law (:violations res)))]
  (dev.test/assert-eq! "bad trace fails closed" (:ok? res) false)
  (dev.test/assert-eq! "all 6 seeded law violations caught"
                       laws
                       #{:fence-monotonicity
                         :raft-election-safety
                         :raft-state-machine-safety
                         :dbsp-oracle-equivalence
                         :escrow-conservation
                         :disclosure-after-revocation}))

;; 3. Self-invalidating Datom evidence ledger (transitive invalidation + unaffected preservation)
(let [conn (d/connect evidence/schema)]
  (try
    (evidence/record-artifact! conn {:id "test/lease" :kind :test :depends-on ["mod/datom.lease" "mod/datom.tx"] :revision "r1"})
    (evidence/record-artifact! conn {:id "test/mesh"  :kind :test :depends-on ["test/lease" "mod/rig.mesh"] :revision "r1"})
    (evidence/record-artifact! conn {:id "test/dbsp"  :kind :test :depends-on ["mod/datom.dbsp"] :revision "r1"})
    (evidence/record-artifact! conn {:id "qual/full"  :kind :matrix :depends-on ["test/mesh" "test/dbsp"] :revision "r1"})

    ;; Change mod/datom.lease -> transitively invalidates test/lease, test/mesh, qual/full;
    ;; leaves test/dbsp completely :valid!
    (let [chg (evidence/record-change! conn "mod/datom.lease" "r2")
          st (evidence/ledger-status (d/db conn))]
      (dev.test/assert-eq! "transitive invalidation set exact"
                           (:invalidated chg) ["qual/full" "test/lease" "test/mesh"])
      (dev.test/assert-eq! "unaffected test/dbsp stays valid"
                           (mapv :id (:valid st)) ["test/dbsp"])
      (dev.test/assert-eq! "stale artifacts exact"
                           (mapv :id (:stale st)) ["qual/full" "test/lease" "test/mesh"]))

    ;; Refreshing test/lease returns it to :valid and clears its stale-cause
    (evidence/record-artifact! conn {:id "test/lease" :kind :test :depends-on ["mod/datom.lease" "mod/datom.tx"] :revision "r2"})
    (let [st2 (evidence/ledger-status (d/db conn))]
      (dev.test/assert-eq! "refreshed test/lease is valid again"
                           (mapv :id (:valid st2)) ["test/dbsp" "test/lease"]))
    (finally (d/close! conn))))

(println "PASS: retention_coverage_evidence_test")
