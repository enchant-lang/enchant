(ns test.ec.datom.raft-and-escrow-test
  (:require [datom :as d]
            [datom.replica.escrow :as escrow]
            [datom.replica.raft :as raft]
            [datom.store.durable :as disk]
            [dev.test]
            [ec.system.concurrent.simulation :as sim]))

(defn- temp-dir [tag]
  (let [p (str (ec.sys/tmp-dir) "/ec-m15-" tag "-" (ec.sys/unique-id))]
    (ec.io.files/mkdir-p p)
    p))

(defn- cleanup-dir! [p]
  (when (and p (ec.io.files/exists? p))
    (ec.io.files/rm-rf p)))

;; ── Raft DST chaos simulator ────────────────────────────────────────────────

(defn- partitioned-pair? [isolated start end now a b]
  (and isolated (<= start now) (< now end)
       (or (= a isolated) (= b isolated))))

(defn- run-raft-seed [seed members opts]
  (let [part-start (or (:part-start opts) 45)
        part-end (or (:part-end opts) 140)
        oracle (atom {:leaders-by-term {} :ever-committed {} :violations []})
        init-states (reduce (fn [m id]
                              (assoc m id {:raft (raft/init-node id members)
                                           :isolated? false}))
                            {}
                            members)
        ;; Schedule elections, proposals before partition, partition of first leader,
        ;; stale proposal on isolated node, new election in majority, proposals in majority,
        ;; partition heal, and final heartbeats to converge everyone.
        leader0 (first members)
        others (vec (rest members))
        ;; Any non-isolated follower whose election timer fires can become leader,
        ;; so whichever node holds the most up-to-date log wins (Raft §5.4.1).
        elect-events (vec (concat
                            (map-indexed (fn [i m] {:at (+ 56 (* i 11)) :to m :msg {:ev :elect-if-no-leader}}) others)
                            (map-indexed (fn [i m] {:at (+ 102 (* i 13)) :to m :msg {:ev :elect-if-no-leader}}) others)))
        propose-events (vec (for [m others
                                  [t cid entry] [[125 "c3" {:op :assign :slot "s3" :who "Cam"}]
                                                 [145 "c4" {:op :assign :slot "s4" :who "Dee"}]
                                                 [175 "c5" {:op :assign :slot "s5" :who "Eve"}]]]
                              {:at t :to m :msg {:ev :propose :cmd-id cid :entry entry}}))
        hb-events (vec (for [t [135 160 190 220 250 280 310]
                             m members]
                         {:at t :to m :msg {:ev :heartbeat}}))
        base-events [{:at 5   :to leader0 :msg {:ev :elect-if-not-leader}}
                     {:at 12  :to leader0 :msg {:ev :elect-if-not-leader}}
                     {:at 20  :to leader0 :msg {:ev :propose :cmd-id "c1" :entry {:op :assign :slot "s1" :who "Ada"}}}
                     {:at 30  :to leader0 :msg {:ev :propose :cmd-id "c2" :entry {:op :assign :slot "s2" :who "Ben"}}}
                     ;; Isolate leader0 from [45, 140) and attempt a stale write on it
                     {:at part-start :to leader0 :msg {:ev :propose :cmd-id "c-stale" :entry {:op :stale}}}]
        events (into (into (into base-events elect-events) propose-events) hb-events)
        handler
        (fn [actor-id st msg ctx]
          (let [now (:now ctx)
                r0 (:raft st)
                res (case (:ev msg)
                      :elect     (raft/start-election r0)
                      :elect-if-not-leader (if (= :leader (:role r0)) {:state r0 :emit []} (raft/start-election r0))
                      :elect-if-no-leader (if (and (some? (:leader-id r0)) (not= leader0 (:leader-id r0)))
                                            {:state r0 :emit []}
                                            (raft/start-election r0))
                      :heartbeat (raft/heartbeat r0)
                      :propose   (raft/propose r0 (:cmd-id msg) (:entry msg))
                      :rpc       (if (partitioned-pair? leader0 part-start part-end now (:from msg) actor-id)
                                   {:state r0 :emit []}
                                   (raft/step r0 (:rpc msg)))
                      {:state r0 :emit []})
                r1 (:state res)
                raw-emits (or (:emit res) [])
                rpc-emits (vec (keep (fn [e]
                                       (when-not (partitioned-pair? leader0 part-start part-end now actor-id (:to e))
                                         {:to (:to e) :delay 1 :msg {:ev :rpc :from actor-id :rpc (:msg e)}}))
                                     raw-emits))]
            ;; Record global safety invariants outside the lossy network
            (when (and (= :leader (:role r1))
                       (or (not= :leader (:role r0)) (not= (:term r1) (:term r0))))
              (swap! oracle
                     (fn [o]
                       (let [trm (:term r1)
                             prev (get-in o [:leaders-by-term trm])]
                         (if (and prev (not= prev actor-id))
                           (update o :violations conj {:violation :two-leaders-same-term :term trm :a prev :b actor-id})
                           (assoc-in o [:leaders-by-term trm] actor-id))))))
            (when (> (:commit-index r1) (:commit-index r0))
              (let [ents (vec (keep #(raft/entry-at r1 %)
                                    (range (inc (:commit-index r0)) (inc (:commit-index r1)))))]
                (swap! oracle
                       (fn [o]
                         (reduce (fn [s e]
                                   (let [i (:index e)
                                         prev (get-in s [:ever-committed i])]
                                     (if (and prev (not= (:cmd-id prev) (:cmd-id e)))
                                       (update s :violations conj {:violation :committed-divergence :index i :a prev :b e})
                                       (assoc-in s [:ever-committed i] e))))
                                 o ents)))))
            {:state (assoc st :raft r1)
             :emit rpc-emits}))
        w (sim/run-world seed init-states events handler
                         {:max-steps 5000
                          :max-jitter (or (:max-jitter opts) 4)
                          :drop-mod (if (contains? opts :drop-mod) (:drop-mod opts) 7)})
        oracle-val @oracle
        raft-states (mapv #(get-in w [:states % :raft]) members)
        ever-comm (:ever-committed oracle-val)
        max-comm (if (seq ever-comm) (apply max (keys ever-comm)) 0)
        ;; Every node must have committed at least all ever-committed entries identically
        log-violations
        (vec (mapcat
               (fn [rs]
                 (concat
                   (when (< (:commit-index rs) max-comm)
                     [{:violation :node-behind-commit :node (:id rs) :commit (:commit-index rs) :expected max-comm}])
                   (keep (fn [[idx expected]]
                           (let [got (raft/entry-at rs idx)]
                             (when (or (nil? got) (not= (:cmd-id got) (:cmd-id expected)))
                               {:violation :log-mismatch :node (:id rs) :index idx :expected expected :got got})))
                         ever-comm)))
               raft-states))
        ;; Verify stale proposal c-stale NEVER committed!
        stale-committed? (some #(= "c-stale" (:cmd-id %)) (vals ever-comm))
        all-v (cond-> (into (vec (:violations oracle-val)) log-violations)
                stale-committed? (conj {:violation :stale-partitioned-leader-committed})
                (< max-comm 3) (conj {:violation :insufficient-liveness :committed max-comm}))]
    {:ok? (empty? all-v)
     :seed seed
     :steps (:steps w)
     :committed max-comm
     :terms (count (:leaders-by-term oracle-val))
     :violations all-v}))

;; 1. 15-seed 3-node Raft DST chaos test + 10-seed 5-node Raft DST chaos test
(doseq [seed (range 1 16)]
  (let [r (run-raft-seed seed [:n1 :n2 :n3] {:drop-mod 7 :max-jitter 4})]
    (when-not (:ok? r) (println "3-node FAIL:" r))
    (dev.test/assert-eq! (str "3-node Raft DST seed " seed " safe & live") (:ok? r) true)))

(doseq [seed (range 1 11)]
  (let [r (run-raft-seed seed [:n1 :n2 :n3 :n4 :n5] {:drop-mod 8 :max-jitter 4})]
    (when-not (:ok? r) (println "5-node FAIL:" r))
    (dev.test/assert-eq! (str "5-node Raft DST seed " seed " safe & live") (:ok? r) true)))

;; 2. Durable Datom Raft persistence, reopen, apply-committed!, and log compaction
(let [dir (temp-dir "raft-durable")
      sch (into (vec raft/schema)
                [{:db/ident :slot/id    :db/valueType :db.type/string :db/unique :db.unique/identity}
                 {:db/ident :slot/owner :db/valueType :db.type/string}])]
  (try
    (let [c1 (d/connect-with (disk/open dir {:layout :paged-ranges}) sch)]
      (try
        (let [s0 (raft/init-node :solo [:solo])
              s1 (:state (raft/start-election s0))
              s2 (:state (raft/propose s1 "cmd-1" {:slot "A1" :owner "Ada"}))
              s3 (:state (raft/propose s2 "cmd-2" {:slot "A2" :owner "Ben"}))
              s4 (raft/apply-committed! c1 s3
                                        (fn [_db ent]
                                          (let [e (:entry ent)]
                                            [{:db/id -2 :slot/id (:slot e) :slot/owner (:owner e)}])))
              s5 (raft/compact-log s4 1)]
          (raft/save-state! c1 s5)
          (dev.test/assert-eq! "applied 2 committed entries" (:last-applied s4) 2)
          (dev.test/assert-eq! "compacted snapshot-index=1" (:snapshot-index s5) 1)
          (dev.test/assert-eq! "compacted log length=1" (count (:log s5)) 1))
        (finally (d/close! c1))))
    ;; Reopen from disk -> term, commit-index, snapshot-index, log, and domain facts survive
    (let [c2 (d/connect-with (disk/open dir {:layout :paged-ranges}) sch)]
      (try
        (let [reloaded (raft/load-state (d/db c2) :solo [:solo])
              slots (d/q '[:find ?id ?owner :where [?e :slot/id ?id] [?e :slot/owner ?owner]] (d/db c2))]
          (dev.test/assert-eq! "reloaded term=1" (:term reloaded) 1)
          (dev.test/assert-eq! "reloaded commit-index=2" (:commit-index reloaded) 2)
          (dev.test/assert-eq! "reloaded snapshot-index=1" (:snapshot-index reloaded) 1)
          (dev.test/assert-eq! "domain facts survived reopen" slots #{["A1" "Ada"] ["A2" "Ben"]}))
        (finally (d/close! c2))))
    (finally (cleanup-dir! dir))))

;; 3. Partitioned Escrow Quotas across 3 durable edge offices with conservation law
(let [dir (temp-dir "escrow")
      d-e (str dir "/east") d-w (str dir "/west") d-n (str dir "/north")]
  (try
    (let [ce (d/connect-with (disk/open d-e {:layout :paged-ranges}) escrow/schema)
          cw (d/connect-with (disk/open d-w {:layout :paged-ranges}) escrow/schema)
          cn (d/connect-with (disk/open d-n {:layout :paged-ranges}) escrow/schema)]
      (try
        ;; Issued = 10: east=6, west=4, north=0
        (escrow/init-allocation! ce "seats" "east" 6 10)
        (escrow/init-allocation! cw "seats" "west" 4 10)
        (escrow/init-allocation! cn "seats" "north" 0 10)

        ;; Offline spends on east & west + exact retry (no double-spend!)
        (let [s1 (escrow/spend! ce "seats" "sp-e1" 2)
              s1-dup (escrow/spend! ce "seats" "sp-e1" 2)
              s2 (escrow/spend! cw "seats" "sp-w1" 3)]
          (dev.test/assert-eq! "east spend fresh" (:replayed? s1) false)
          (dev.test/assert-eq! "east retry replayed" (:replayed? s1-dup) true)
          (dev.test/assert-eq! "east unspent=4" (:unspent (:state s1-dup)) 4)
          (dev.test/assert-eq! "west unspent=1" (:unspent (:state s2)) 1))

        ;; Conflicting spend-id & over-quota spend both fail closed
        (let [conflict (try (escrow/spend! ce "seats" "sp-e1" 5) nil (catch e (ex-data e)))
              over (try (escrow/spend! cw "seats" "sp-w2" 2) nil (catch e (ex-data e)))]
          (dev.test/assert-eq! "spend conflict refused" (:kind conflict) :spend-conflict)
          (dev.test/assert-eq! "over-quota refused" (:kind over) :insufficient-quota))

        ;; Rebalance: east transfers 3 rights to north (in-flight conservation holds!)
        (let [env (escrow/begin-transfer! ce "seats" "tx-e-n-1" "north" 3)
              env-dup (escrow/begin-transfer! ce "seats" "tx-e-n-1" "north" 3)
              mid-audit (escrow/check-conservation [(d/db ce) (d/db cw) (d/db cn)] "seats" [env])]
          (dev.test/assert-eq! "transfer retry replayed" (:replayed? env-dup) true)
          (dev.test/assert-eq! "conservation holds while in-transit" (:conserved? mid-audit) true)
          (dev.test/assert-eq! "in-transit = 3" (:in-transit mid-audit) 3)
          (dev.test/assert-eq! "unspent=2 + in-transit=3 + consumed=5 == 10"
                               [(:unspent mid-audit) (:in-transit mid-audit) (:consumed mid-audit)] [2 3 5])

          ;; Tampered transfer rejected!
          (let [tampered (try (escrow/credit-transfer! cn (assoc env :amount 99)) nil (catch e (ex-data e)))]
            (dev.test/assert-eq! "tampered envelope rejected" (:kind tampered) :invalid-transfer-envelope))

          ;; Credit on north + duplicate delivery (idempotent, zero inflation!)
          (let [cr1 (escrow/credit-transfer! cn env)
                cr2 (escrow/credit-transfer! cn env)
                _ (escrow/spend! cn "seats" "sp-n1" 2)
                end-audit (escrow/check-conservation [(d/db ce) (d/db cw) (d/db cn)] "seats" [env])]
            (dev.test/assert-eq! "first credit applied" (:replayed? cr1) false)
            (dev.test/assert-eq! "duplicate credit replayed" (:replayed? cr2) true)
            (dev.test/assert-eq! "final conservation holds" (:conserved? end-audit) true)
            (dev.test/assert-eq! "final unspent=3 in-transit=0 consumed=7 == 10"
                                 [(:unspent end-audit) (:in-transit end-audit) (:consumed end-audit)] [3 0 7])))
        (finally
          (d/close! ce) (d/close! cw) (d/close! cn))))

    ;; Reopen all 3 stores from disk -> conservation still holds!
    (let [ce2 (d/connect-with (disk/open d-e {:layout :paged-ranges}) escrow/schema)
          cw2 (d/connect-with (disk/open d-w {:layout :paged-ranges}) escrow/schema)
          cn2 (d/connect-with (disk/open d-n {:layout :paged-ranges}) escrow/schema)]
      (try
        (let [reopen-audit (escrow/check-conservation [(d/db ce2) (d/db cw2) (d/db cn2)] "seats" [])]
          (dev.test/assert-eq! "post-reopen conservation holds" (:conserved? reopen-audit) true)
          (dev.test/assert-eq! "post-reopen totals exact"
                               [(:unspent reopen-audit) (:consumed reopen-audit)] [3 7]))
        (finally (d/close! ce2) (d/close! cw2) (d/close! cn2))))
    (finally (cleanup-dir! dir))))

(println "PASS: raft_and_escrow_test")
