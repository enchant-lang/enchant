(ns test.ec.datom.provenance-retraction-test
  (:require [datom :as d]
            [datom.query.live :as live]
            [datom.change.dbsp.provenance :as prov]
            [logic.discover :as disc]
            [dev.test]))

;; ── 1. Counterexample assertion invalidates only dependent :quotient + transitive views ──
(let [c (d/connect prov/schema)
      vocab [[:min-124 (fn [[a b _ d]] (min a b d))]]
      obs [[[1 2 9 3] 1] [[3 5 9 1] 1] [[4 2 9 5] 2]]
      router (disc/compile-router vocab obs)
      tx0 (disc/state->tx "run-1" {:vocab vocab
                                   :observations obs
                                   :router router
                                   :strategies [{:kind :refiner :goal :min-quotient :status :verified}]})]
  (try
    (let [r0 (d/transact! c tx0)
          db0 (:db-after r0)
          q-eids (d/eids-by db0 :discover/tier :quotient)
          by-sig (into {} (map (fn [qe] [(:discover/sig (d/entity db0 qe)) qe]) q-eids))
          q-sig1 (get by-sig "[1]")
          q-sig2 (get by-sig "[2]")
          exact-live (live/materialize db0 '[:find ?sig ?ans
                                             :where [?q :discover/tier :quotient]
                                                    [?q :discover/mode :exact]
                                                    [?q :discover/sig ?sig]
                                                    [?q :discover/answer ?ans]])
          st0 (-> (prov/index-db db0)
                  (prov/register-view {:id :router-summary
                                       :depends-on [q-sig1]
                                       :live-view exact-live
                                       :compute (fn [db]
                                                  (d/q '[:find ?sig ?mode
                                                         :where [?q :discover/tier :quotient]
                                                                [?q :discover/sig ?sig]
                                                                [?q :discover/mode ?mode]]
                                                       db))})
                  (prov/register-view {:id :downstream-dashboard
                                       :depends-on [:router-summary]
                                       :compute (fn [db]
                                                  (count (d/q '[:find ?q
                                                                :where [?q :discover/tier :quotient]
                                                                       [?q :discover/mode :exact]]
                                                              db)))})
                  (prov/register-view {:id :unrelated-sig2-view
                                       :depends-on [q-sig2]
                                       :compute (fn [db] (:discover/mode (d/entity db q-sig2)))}))
          st (atom st0)]
      ;; Verify state->tx populated :discover/derived-from causal provenance links
      (dev.test/assert-eq! "sig [1] quotient has 2 supporting obs refs"
                           (count (:discover/derived-from (d/entity db0 q-sig1))) 2)
      (dev.test/assert-eq! "sig [2] quotient has 1 supporting obs ref"
                           (count (:discover/derived-from (d/entity db0 q-sig2))) 1)
      (dev.test/assert-eq! "live exact view starts with 2 exact router entries"
                           (:rows exact-live) #{["[1]" "1"] ["[2]" "2"]})

      ;; Assert counterexample for sig [1] (answer 0 contradicts compiled answer 1)
      (let [res (prov/assert-counterexample!
                  c st
                  {:run "run-1" :vocab "[:min-124]" :sig "[1]"
                   :input [1 2 0 3] :answer 0 :note :counterexample-min}
                  {:refresh? false})
            p (:provenance res)
            db1 (d/db c)
            e1 (d/entity db1 q-sig1)
            e2 (d/entity db1 q-sig2)]
        (dev.test/assert-eq! "only q-sig1 invalidated" (:invalidated-quotients p) #{q-sig1})
        (dev.test/assert-eq! "transitive views invalidated"
                             (:invalidated-views p) #{:router-summary :downstream-dashboard})
        (dev.test/assert-eq! "unrelated view stays valid"
                             (get-in @st [:views :unrelated-sig2-view :status]) :valid)
        (dev.test/assert-eq! "router-summary marked invalidated"
                             (get-in @st [:views :router-summary :status]) :invalidated)
        (dev.test/assert-eq! "downstream-dashboard transitively marked invalidated"
                             (get-in @st [:views :downstream-dashboard :status]) :invalidated)
        (dev.test/assert-eq! "q-sig1 downgraded to :fallback" (:discover/mode e1) :fallback)
        (dev.test/assert-eq! "q-sig1 marked :invalidated" (:discover/status e1) :invalidated)
        (dev.test/assert-eq! "q-sig1 stale answer retracted" (:discover/answer e1) nil)
        (dev.test/assert-eq! "q-sig2 untouched and still :exact" (:discover/mode e2) :exact)
        (dev.test/assert-eq! "q-sig2 keeps exact answer" (:discover/answer e2) "2")
        ;; Tier-3 strategy survives untouched
        (dev.test/assert-eq! "Tier-3 strategy untouched"
                             (d/q '[:find ?g :where [?e :discover/tier :strategy] [?e :discover/goal ?g]] db1)
                             #{[":min-quotient"]})
        ;; Time-travel as-of db0 still sees original :exact q-sig1
        (dev.test/assert-eq! "as-of preserves historical exact quotient"
                             (:discover/mode (d/entity (d/as-of db1 (:tx r0)) q-sig1)) :exact)
        ;; Refresh views recomputes derived values and updates live-view
        (swap! st prov/refresh-views db1)
        (dev.test/assert-eq! "router-summary refreshed to :valid"
                             (get-in @st [:views :router-summary :status]) :valid)
        (dev.test/assert-eq! "live exact view dropped invalidated sig [1]"
                             (get-in @st [:views :router-summary :live-view :rows])
                             #{["[2]" "2"]})
        (dev.test/assert-eq! "downstream-dashboard recomputed exact count = 1"
                             (get-in @st [:views :downstream-dashboard :value]) 1)))
    (finally (d/close! c))))

;; ── 2. Direct observation retraction + :retract-empty? + live attach! ──
(let [c (d/connect prov/schema)
      vocab [[:b0 (fn [[a _]] a)]]
      obs [[[0 0] :zero] [[1 0] :one]]
      router (disc/compile-router vocab obs)
      _ (d/transact! c (disc/state->tx "run-2" {:vocab vocab :observations obs :router router
                                                :strategies [{:kind :refiner :goal :keep-strat}]}))
      db0 (d/db c)
      obs0 (first (d/q '[:find ?e :where [?e :discover/tier :observation] [?e :discover/sig "[0]"]] db0))
      obs0-eid (first obs0)
      q0-eid (ffirst (d/q '[:find ?e :where [?e :discover/tier :quotient] [?e :discover/sig "[0]"]] db0))
      q1-eid (ffirst (d/q '[:find ?e :where [?e :discover/tier :quotient] [?e :discover/sig "[1]"]] db0))
      events (atom [])
      maintainer (prov/attach! c {:retract-empty? true
                                  :refresh? true
                                  :on-invalidate (fn [p _] (swap! events conj p))})]
  (try
    ((:register-view! maintainer) {:id :sig0-view
                                   :depends-on [q0-eid]
                                   :compute (fn [db] (some? (d/entity db q0-eid)))})
    ;; Ordinary Datom retraction of observation entity triggers live DBSP cascade!
    (d/transact! c [[:db/retractEntity obs0-eid]])
    ((:sync! maintainer))
    (let [db1 (d/db c)]
      (dev.test/assert-eq! "on-invalidate callback fired once" (count @events) 1)
      (dev.test/assert-eq! "empty q0 retracted via :retract-empty?" (d/entity db1 q0-eid) nil)
      (dev.test/assert-eq! "q1 remains intact and :exact" (:discover/mode (d/entity db1 q1-eid)) :exact)
      (dev.test/assert-eq! "sig0-view refreshed after retraction"
                           (get-in ((:views maintainer)) [:sig0-view :value]) false)
      (dev.test/assert-eq! "Tier-3 strategy preserved on wipe"
                           (d/q '[:find ?g :where [?e :discover/tier :strategy] [?e :discover/goal ?g]] db1)
                           #{[":keep-strat"]}))
    (finally
      ((:stop! maintainer))
      (d/close! c))))

(println "[provenance_retraction_test] PASS")
