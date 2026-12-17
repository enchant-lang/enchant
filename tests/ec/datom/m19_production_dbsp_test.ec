(ns test.ec.datom.m19-production-dbsp-test
  (:require [datom :as d]
            [datom.change.dbsp.certified :as cert]
            [datom.change.dbsp.compiler :as dbsp]
            [datom.change.dbsp.epistemic :as epistemic]
            [datom.codec.safe-edn :as safe-edn]
            [datom.store.durable :as disk]
            [dev.test]))

(defn- temp-dir [tag]
  (let [p (str (ec.sys/tmp-dir) "/ec-m19-" tag "-" (ec.sys/unique-id))]
    (ec.io.files/mkdir-p p)
    p))

;; 1. Hardened safe-edn decoder rejects reader-eval, oversized, and deep payloads
(dev.test/assert-eq! "safe-edn decodes valid nested data"
                     (safe-edn/decode "{:a [1 2 #{:x \"#=(safe inside string)\"}]}")
                     {:a [1 2 #{:x "#=(safe inside string)"}]})
(let [eval-err (try (safe-edn/decode "{:evil #=(+ 1 2)}") nil (catch e (ex-data e)))
      fn-err   (try (safe-edn/decode "#(+ % 1)") nil (catch e (ex-data e)))
      size-err (try (safe-edn/decode (apply str (repeat 200 "a")) {:max-bytes 64}) nil (catch e (ex-data e)))
      dep-err  (try (safe-edn/decode "[[[[[[[[1]]]]]]]]" {:max-depth 4}) nil (catch e (ex-data e)))]
  (dev.test/assert-eq! "reader eval #= blocked" (:kind eval-err) :edn-unsafe-reader)
  (dev.test/assert-eq! "anonymous fn #( blocked" (:kind fn-err) :edn-unsafe-reader)
  (dev.test/assert-eq! "oversized payload blocked" (:kind size-err) :edn-too-large)
  (dev.test/assert-eq! "excessive nesting blocked" (:kind dep-err) :edn-depth-exceeded))

;; 2. Per-entity AND per-tenant/scope epistemic granularity + certified valid-until
(let [sch [{:db/ident :cust/tenant    :db/valueType :db.type/keyword :db/index true}
           {:db/ident :cust/name      :db/valueType :db.type/string  :db/index true}
           {:db/ident :cust/paid      :db/valueType :db.type/boolean :db/index true}
           {:db/ident :cust/next-appt :db/valueType :db.type/boolean :db/index true}
           {:db/ident :cust/tier      :db/valueType :db.type/string}]
      conn (d/connect sch)
      q '[:find ?t ?c ?name
          :where
          [?c :cust/tenant ?t]
          [?c :cust/name ?name]
          [?c :cust/paid true]
          [:not [?c :cust/next-appt true]]]]
  (try
    (let [r0 (d/transact! conn
                          [{:db/id -1 :cust/tenant :acme :cust/name "Alice" :cust/paid true :cust/tier "gold"}
                           {:db/id -2 :cust/tenant :acme :cust/name "Bob"   :cust/paid true}
                           {:db/id -3 :cust/tenant :beta :cust/name "Cara"  :cust/paid true :cust/tier "vip"}])
          [alice bob cara] (mapv #(get (:tempids r0) %) [-1 -2 -3])
          ;; Alice's calendar expires at t=2000; Bob's at t=5000; Tenant :beta expires at t=3000
          ev0 (epistemic/materialize (:db-after r0) q
                                     {:now 1000
                                      :scope-pos 0
                                      :entity-coverages {[alice :cust/next-appt] {:complete? true :expires-at 2000}
                                                         [bob   :cust/next-appt] {:complete? true :expires-at 5000}}
                                      :scope-coverages {[:beta :cust/next-appt] {:complete? true :expires-at 3000}}})]
      (dev.test/assert-eq! "all 3 present at t=1000" (count (:present-rows ev0)) 3)
      (dev.test/assert-eq! "next-expiry is Alice at 2000" (epistemic/next-expiry ev0) 2000)

      ;; Alice's certificate valid-until=2000, Bob's valid-until=5000, Cara's valid-until=3000!
      (let [ca (cert/certify ev0 [:acme alice "Alice"] 1000)
            cb (cert/certify ev0 [:acme bob "Bob"] 1000)
            cc (cert/certify ev0 [:beta cara "Cara"] 1000)]
        (dev.test/assert-eq! "Alice cert valid-until 2000" (:valid-until ca) 2000)
        (dev.test/assert-eq! "Bob cert valid-until 5000" (:valid-until cb) 5000)
        (dev.test/assert-eq! "Cara cert valid-until 3000" (:valid-until cc) 3000))

      ;; At t=2000: ONLY Alice degrades to :unknown; Bob & Cara STAY :present!
      (let [ev1 (epistemic/advance-time ev0 2000)]
        (dev.test/assert-eq! "status partially-degraded" (:view-status ev1) :partially-degraded)
        (dev.test/assert-eq! "Bob and Cara remain :present"
                             (:present-rows ev1) #{[:acme bob "Bob"] [:beta cara "Cara"]})
        (dev.test/assert-eq! "ONLY Alice is :unknown"
                             (set (keys (:unknown-rows ev1))) #{[:acme alice "Alice"]})

        ;; At t=3000: Tenant :beta's calendar also expires -> Cara degrades, Bob STILL :present!
        (let [ev2 (epistemic/advance-time ev1 3000)]
          (dev.test/assert-eq! "Bob still :present at t=3000" (:present-rows ev2) #{[:acme bob "Bob"]})
          (dev.test/assert-eq! "Alice & Cara :unknown at t=3000"
                               (set (keys (:unknown-rows ev2))) #{[:acme alice "Alice"] [:beta cara "Cara"]}))

        ;; Extended query ergonomics: cursor pagination + get-else defaults + union views
        (let [p1 (dbsp/query-page ev0 {:order-by 2 :limit 2})
              p2 (dbsp/query-page ev0 {:order-by 2 :limit 2 :after (:next-cursor p1)})
              enriched (dbsp/project-with-defaults (d/db conn) (:rows p1) 1 [[:cust/tier "standard"]])
              u (dbsp/union-views [ev1 ev0])]
          (dev.test/assert-eq! "page 1 has Alice & Bob" (mapv #(nth % 2) (:rows p1)) ["Alice" "Bob"])
          (dev.test/assert-eq! "page 1 has more?" (:more? p1) true)
          (dev.test/assert-eq! "page 2 has Cara" (mapv #(nth % 2) (:rows p2)) ["Cara"])
          (dev.test/assert-eq! "page 2 no more?" (:more? p2) false)
          (dev.test/assert-eq! "get-else default applied to Bob"
                               (mapv #(nth % 3) enriched) ["gold" "standard"])
          (dev.test/assert-eq! "union Kleene OR promotes Alice present" (count (:present-rows u)) 3))))
    (finally (d/close! conn))))

;; 3. Persistent disk checkpoint + tamper rejection + WAL-tail resume after reopen!
(let [dir (temp-dir "dbsp-ckpt")
      db-dir (str dir "/db")
      ckpt-path (str dir "/view.ecdc")
      sch [{:db/ident :item/code  :db/valueType :db.type/string :db/unique :db.unique/identity}
           {:db/ident :item/score :db/valueType :db.type/long   :db/index true}]
      q '[:find ?code ?score :where [?e :item/code ?code] [?e :item/score ?score] [(>= ?score 10)]]]
  (try
    (let [c1 (d/connect-with (disk/open db-dir {:layout :paged-ranges}) sch)]
      (try
        (d/transact! c1 [{:db/id -1 :item/code "A" :item/score 20}
                         {:db/id -2 :item/code "B" :item/score 5}
                         {:db/id -3 :item/code "C" :item/score 30}])
        (let [v0 (dbsp/materialize (d/db c1) q)
              saved (dbsp/save-checkpoint! v0 ckpt-path)]
          (dev.test/assert-eq! "checkpoint saved with basis" (:basis saved) (d/basis-t (d/db c1)))
          ;; Commit 2 MORE transactions AFTER checkpoint was saved!
          (d/transact! c1 [{:db/id -1 :item/code "B" :item/score 50}
                           {:db/id -2 :item/code "D" :item/score 40}])
          (let [c-eid (first (d/eids-by (d/db c1) :item/code "C"))]
            (d/transact! c1 [{:db/id c-eid :item/score 2}])))
        (finally (d/close! c1))))

    ;; Reopen DB from disk & resume DBSP view from checkpoint + WAL tail ONLY!
    (let [c2 (d/connect-with (disk/open db-dir {:layout :paged-ranges}) sch)]
      (try
        (let [v-resumed (dbsp/resume-from-checkpoint! (d/db c2) ckpt-path)
              expected (d/q q (d/db c2))]
          (dev.test/assert-eq! "resumed mode recorded" (:mode (:stats v-resumed)) :checkpoint-resumed)
          (dev.test/assert-eq! "replayed exactly 2 post-checkpoint txs" (:replayed-txs (:stats v-resumed)) 2)
          (dev.test/assert-eq! "resumed view matches full datom/q 100%" (:rows v-resumed) expected)
          (dev.test/assert-eq! "exact rows after resume" (:rows v-resumed) #{["A" 20] ["B" 50] ["D" 40]}))

        ;; Tampering 1 byte in checkpoint file MUST fail closed!
        (let [raw (ec.io.files/read ckpt-path)
              tampered (str raw " ")
              bad-path (str dir "/tampered.ecdc")]
          (ec.io.files/write bad-path tampered)
          ;; Corrupting inside body triggers SHA-256 mismatch
          (let [corrupt-str (clojure.string/replace raw "item/code" "item/xode")
                c-path (str dir "/corrupt.ecdc")]
            (ec.io.files/write c-path corrupt-str)
            (let [err (try (dbsp/load-checkpoint c-path) nil (catch e (ex-data e)))]
              (dev.test/assert-eq! "tampered checkpoint rejected by SHA-256" (:kind err) :checkpoint-corrupted))))
        (finally (d/close! c2))))
    (finally (ec.io.files/rm-rf dir))))

(println "PASS: m19_production_dbsp_test")
