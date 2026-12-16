(ns test.ec.datom.dbsp-compiler-test
  (:require [datom :as d]
            [datom.change.dbsp.compiler :as dbsp]
            [datom.lease :as lease]
            [dev.test]))

(def schema
  (into (vec lease/schema)
        [{:db/ident :opp/name    :db/valueType :db.type/string  :db/index true}
         {:db/ident :opp/contact :db/valueType :db.type/ref     :db/index true}
         {:db/ident :opp/amount  :db/valueType :db.type/long    :db/index true}
         {:db/ident :opp/closed  :db/valueType :db.type/boolean :db/index true}
         {:db/ident :contact/name :db/valueType :db.type/string :db/index true}
         {:db/ident :contact/team :db/valueType :db.type/ref    :db/index true}
         {:db/ident :contact/opted-out :db/valueType :db.type/boolean :db/index true}
         {:db/ident :team/name   :db/valueType :db.type/string  :db/index true}]))

(defn- assert-matches-oracle! [label view db query]
  (let [expected (d/q query db)]
    (dev.test/assert-eq! label (:rows view) expected)))

;; 1. 3-way join + simultaneous multi-side edits (exact telescoping cross-terms) +
;;    predicate filter + negation + universal (explain view row)
(let [conn (d/connect schema)
      q3 '[:find ?oname ?cname ?tname
           :where
           [?o :opp/name ?oname]
           [?o :opp/contact ?c]
           [?o :opp/amount ?amt]
           [(>= ?amt 100)]
           [?c :contact/name ?cname]
           [?c :contact/team ?t]
           [?t :team/name ?tname]
           [:not [?c :contact/opted-out true]]]]
  (try
    (let [r0 (d/transact! conn
                          [{:db/id -1 :team/name "North"}
                           {:db/id -2 :team/name "South"}
                           {:db/id -3 :contact/name "Ada" :contact/team -1}
                           {:db/id -4 :contact/name "Ben" :contact/team -2}
                           {:db/id -5 :opp/name "O1" :opp/contact -3 :opp/amount 200}
                           {:db/id -6 :opp/name "O2" :opp/contact -3 :opp/amount 50}
                           {:db/id -7 :opp/name "O3" :opp/contact -4 :opp/amount 300}])
          tm (:tempids r0)
          [t1 t2 c1 c2 o1 o2 o3] (mapv #(get tm %) [-1 -2 -3 -4 -5 -6 -7])
          v0 (dbsp/materialize (:db-after r0) q3)]
      (assert-matches-oracle! "initial 3-way join + filter + negation" v0 (:db-after r0) q3)
      (dev.test/assert-eq! "initial rows exact" (:rows v0) #{["O1" "Ada" "North"] ["O3" "Ben" "South"]})

      ;; Universal provenance: explain ["O1" "Ada" "North"]
      (let [ex (dbsp/explain v0 ["O1" "Ada" "North"])]
        (dev.test/assert-eq! "explain present" (:present? ex) true)
        (dev.test/assert-eq! "explain multiplicity 1" (:multiplicity ex) 1)
        (dev.test/assert-eq! "explain has 6 supporting base datoms" (count (:datoms (first (:supports ex)))) 6))

      ;; Simultaneous multi-side transaction:
      ;;   - Move O1 from Ada -> Ben
      ;;   - Rename Ada -> Ana AND move Ada to South
      ;;   - Rename Ben -> Benny
      ;;   - Raise O2 amount from 50 -> 150 (crosses filter >= 100!)
      ;;   - Rename North -> Arctic
      (let [r1 (d/transact! conn
                            [{:db/id o1 :opp/contact c2}
                             {:db/id c1 :contact/name "Ana" :contact/team t2}
                             {:db/id c2 :contact/name "Benny"}
                             {:db/id o2 :opp/amount 150}
                             {:db/id t1 :team/name "Arctic"}])
            v1 (dbsp/advance v0 r1)]
        (assert-matches-oracle! "simultaneous 3-way cross-term update" v1 (:db-after r1) q3)
        (dev.test/assert-eq! "rows after simultaneous move/rename/filter"
                             (:rows v1)
                             #{["O1" "Benny" "South"]
                               ["O2" "Ana" "South"]
                               ["O3" "Benny" "South"]})

        ;; Negation zero-crossing: opt-out Benny -> retracts O1 & O3!
        (let [r2 (d/transact! conn [{:db/id c2 :contact/opted-out true}])
              v2 (dbsp/advance v1 r2)
              ex-gone (dbsp/explain v2 ["O1" "Benny" "South"])]
          (assert-matches-oracle! "after negation opt-out" v2 (:db-after r2) q3)
          (dev.test/assert-eq! "only Ana survives opt-out" (:rows v2) #{["O2" "Ana" "South"]})
          (dev.test/assert-eq! "retracted row explained" (:present? ex-gone) false)
          (dev.test/assert-eq! "retraction cause is tx" (:kind (:cause ex-gone)) :tx)

          ;; Retract opt-out -> Benny rows automatically re-enter!
          (let [r3 (d/transact! conn [[:db/retract c2 :contact/opted-out true]])
                v3 (dbsp/advance v2 r3)]
            (assert-matches-oracle! "after retracting opt-out" v3 (:db-after r3) q3)
            (dev.test/assert-eq! "Benny rows restored"
                                 (:rows v3)
                                 #{["O1" "Benny" "South"]
                                   ["O2" "Ana" "South"]
                                   ["O3" "Benny" "South"]})))))
    (finally (d/close! conn))))

;; 2. Grouping & aggregates (count, sum, min, max) with :with + retraction of current min/max +
;;    portable checkpoint/restore across disconnected view instances
(let [conn (d/connect schema)
      q-agg '[:find ?tname (count ?o) (sum ?amt) (min ?amt) (max ?amt)
              :with ?o
              :where
              [?o :opp/contact ?c]
              [?o :opp/amount ?amt]
              [?c :contact/team ?t]
              [?t :team/name ?tname]]]
  (try
    (let [r0 (d/transact! conn
                          [{:db/id -1 :team/name "Alpha"}
                           {:db/id -2 :contact/name "Ada" :contact/team -1}
                           {:db/id -3 :opp/contact -2 :opp/amount 100}
                           {:db/id -4 :opp/contact -2 :opp/amount 300}
                           {:db/id -5 :opp/contact -2 :opp/amount 500}])
          [o1 o2 o3] (mapv #(get (:tempids r0) %) [-3 -4 -5])
          v0 (dbsp/materialize (:db-after r0) q-agg)]
      (dev.test/assert-eq! "initial aggregate row" (:rows v0) #{["Alpha" 3 900 100 500]})
      ;; Checkpoint & restore to an independent view without DB access
      (let [ckpt (read-string (pr-str (dbsp/checkpoint v0)))
            v-restored (dbsp/restore ckpt)]
        (dev.test/assert-eq! "restored rows match exactly" (:rows v-restored) (:rows v0))
        ;; Retract the minimum (100) and maximum (500) -> min & max both promote to 300!
        (let [r1 (d/transact! conn [[:db/retract o1 :opp/amount 100]
                                    [:db/retract o3 :opp/amount 500]])
              v1 (dbsp/advance v-restored r1)]
          (dev.test/assert-eq! "min/max promoted cleanly on retraction"
                               (:rows v1) #{["Alpha" 1 300 300 300]})
          ;; Retract the last remaining opportunity -> group vanishes cleanly!
          (let [r2 (d/transact! conn [[:db/retract o2 :opp/amount 300]])
                v2 (dbsp/advance v1 r2)]
            (dev.test/assert-eq! "empty group vanishes" (:rows v2) #{})))))
    (finally (d/close! conn))))

;; 3. Time-driven :db/expires-at retractions WITHOUT any Datom write!
(let [conn (d/connect schema)
      q-live '[:find ?oname ?cname
               :where
               [?o :opp/name ?oname]
               [?o :opp/contact ?c]
               [?c :contact/name ?cname]]]
  (try
    (let [r0 (d/transact! conn
                          [{:db/id -1 :contact/name "Ada" :db/expires-at 2000}
                           {:db/id -2 :contact/name "Ben" :db/expires-at 5000}
                           {:db/id -3 :opp/name "Fast" :opp/contact -1 :db/expires-at 1500}
                           {:db/id -4 :opp/name "Mid"  :opp/contact -1 :db/expires-at 3000}
                           {:db/id -5 :opp/name "Long" :opp/contact -2 :db/expires-at 6000}])
          v0 (dbsp/materialize (:db-after r0) q-live {:now 1000})]
      (dev.test/assert-eq! "all 3 live at t=1000" (:rows v0) #{["Fast" "Ada"] ["Mid" "Ada"] ["Long" "Ben"]})
      ;; t=1500 -> Fast expires (opportunity expired)
      (let [v1 (dbsp/advance-time v0 1500)]
        (dev.test/assert-eq! "Fast retracted at t=1500" (:rows v1) #{["Mid" "Ada"] ["Long" "Ben"]})
        (dev.test/assert-eq! "Fast explain shows expiry cause"
                             (:kind (:cause (dbsp/explain v1 ["Fast" "Ada"]))) :expiry)
        ;; t=2000 -> Ada expires -> Mid vanishes even though Mid expires at 3000!
        (let [v2 (dbsp/advance-time v1 2000)]
          (dev.test/assert-eq! "Mid retracted when contact Ada expires at t=2000"
                               (:rows v2) #{["Long" "Ben"]})
          (dev.test/assert-eq! "time retraction mode recorded"
                               (:mode (:stats v2)) :time-retraction))))
    (finally (d/close! conn))))

;; 4. Randomized 40-step differential fuzzing against full datom/q oracle
(let [conn (d/connect schema)
      q-fuzz '[:find ?oname ?cname ?tname
               :where
               [?o :opp/name ?oname]
               [?o :opp/contact ?c]
               [?o :opp/amount ?amt]
               [(> ?amt 50)]
               [?c :contact/name ?cname]
               [?c :contact/team ?t]
               [?t :team/name ?tname]
               [:not [?o :opp/closed true]]]]
  (try
    (let [r0 (d/transact! conn
                          [{:db/id -1 :team/name "T0"}
                           {:db/id -2 :team/name "T1"}
                           {:db/id -3 :contact/name "C0" :contact/team -1}
                           {:db/id -4 :contact/name "C1" :contact/team -2}
                           {:db/id -5 :contact/name "C2" :contact/team -1}
                           {:db/id -6 :opp/name "O0" :opp/contact -3 :opp/amount 100}
                           {:db/id -7 :opp/name "O1" :opp/contact -4 :opp/amount 20}
                           {:db/id -8 :opp/name "O2" :opp/contact -5 :opp/amount 80}
                           {:db/id -9 :opp/name "O3" :opp/contact -3 :opp/amount 200}])
          tm (:tempids r0)
          teams [(get tm -1) (get tm -2)]
          contacts [(get tm -3) (get tm -4) (get tm -5)]
          opps [(get tm -6) (get tm -7) (get tm -8) (get tm -9)]
          v-init (dbsp/materialize (:db-after r0) q-fuzz)]
      (assert-matches-oracle! "fuzz step 0" v-init (:db-after r0) q-fuzz)
      (loop [step 1 rng 4242 v v-init]
        (when (<= step 40)
          (let [r1 (rem (+ (* rng 1103515245) 12345) 2147483647)
                r2 (rem (+ (* r1 1103515245) 12345) 2147483647)
                r3 (rem (+ (* r2 1103515245) 12345) 2147483647)
                o (nth opps (rem r1 (count opps)))
                c (nth contacts (rem r2 (count contacts)))
                t (nth teams (rem r3 (count teams)))
                op-kind (rem r1 5)
                tx (case op-kind
                     0 [{:db/id o :opp/contact c :opp/amount (* 25 (inc (rem r3 5)))}]
                     1 [{:db/id c :contact/team t :contact/name (str "C-" step)}]
                     2 [{:db/id o :opp/closed true}]
                     3 (let [cur (d/pull (d/db conn) [:opp/closed] o)]
                         (if (:opp/closed cur)
                           [[:db/retract o :opp/closed true]]
                           [{:db/id o :opp/amount 120}]))
                     [{:db/id t :team/name (str "T-" step)} {:db/id o :opp/contact c}])
                rep (d/transact! conn tx)
                v-next (dbsp/advance v rep)]
            (assert-matches-oracle! (str "fuzz step " step) v-next (:db-after rep) q-fuzz)
            (recur (inc step) r3 v-next)))))
    (finally (d/close! conn))))

(println "PASS: dbsp_compiler_test")
