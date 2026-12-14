;; Phase 3 End-to-End Verification Script:
;;   1. ec.core.time (datom.time + proof.temporal half-open integer spans, 13 Allen relations, bitemporal views)
;;   2. ec.data.store (durable CRC-32 WAL, atomic commit!, cas!, prefix/range/count-range, torn-tail crash recovery, checkpoint!)
;;   3. datom.wal (durable bitemporal Datom engine with sound PLAN-115 valid-at/as-of/since/history)
;;   4. ec.pubsub (in-process topic broadcast + actor mailbox delivery)

(defn assert! [cond msg]
  (when-not cond
    (throw (ex-info (str "PHASE 3 ASSERT FAILED: " msg) {}))))

;; ── 1. ec.core.time: Half-Open Integer Time + All 13 Allen Relations ──────────────
(let [s1 (ec.core.time/span 10 20)
      s2 (ec.core.time/span 20 30)
      empty-s (ec.core.time/span 15 15)]
  (assert! (= 10 (ec.core.time/duration s1)) "duration [10,20) = 10")
  (assert! (ec.core.time/empty-span? empty-s) "empty span [15,15)")
  (assert! (ec.core.time/contains-instant? s1 10) "half-open includes :from")
  (assert! (not (ec.core.time/contains-instant? s1 20)) "half-open excludes :to")
  (assert! (not (ec.core.time/intersects? s1 s2)) "touching [10,20) and [20,30) do NOT intersect")
  (assert! (ec.core.time/covers? s1 empty-s) "every span covers an empty span")
  (assert! (= {:__type :temporal-span :profile :bl/half-open-integer-time-v1 :from 15 :to 25}
              (ec.core.time/shift s1 5)) "shift translates endpoints")

  ;; All 13 Allen Interval Algebra relations!
  (assert! (ec.core.time/allen? :precedes      (ec.core.time/span 1 3) (ec.core.time/span 5 8)) "allen :precedes")
  (assert! (ec.core.time/allen? :meets         (ec.core.time/span 1 5) (ec.core.time/span 5 8)) "allen :meets")
  (assert! (ec.core.time/allen? :overlaps      (ec.core.time/span 1 6) (ec.core.time/span 4 8)) "allen :overlaps")
  (assert! (ec.core.time/allen? :starts        (ec.core.time/span 1 4) (ec.core.time/span 1 8)) "allen :starts")
  (assert! (ec.core.time/allen? :during        (ec.core.time/span 3 6) (ec.core.time/span 1 8)) "allen :during")
  (assert! (ec.core.time/allen? :finishes      (ec.core.time/span 5 8) (ec.core.time/span 1 8)) "allen :finishes")
  (assert! (ec.core.time/allen? :equals        (ec.core.time/span 1 8) (ec.core.time/span 1 8)) "allen :equals")
  (assert! (ec.core.time/allen? :preceded-by   (ec.core.time/span 5 8) (ec.core.time/span 1 3)) "allen :preceded-by")
  (assert! (ec.core.time/allen? :met-by        (ec.core.time/span 5 8) (ec.core.time/span 1 5)) "allen :met-by")
  (assert! (ec.core.time/allen? :overlapped-by (ec.core.time/span 4 8) (ec.core.time/span 1 6)) "allen :overlapped-by")
  (assert! (ec.core.time/allen? :started-by    (ec.core.time/span 1 8) (ec.core.time/span 1 4)) "allen :started-by")
  (assert! (ec.core.time/allen? :contains      (ec.core.time/span 1 8) (ec.core.time/span 3 6)) "allen :contains")
  (assert! (ec.core.time/allen? :finished-by   (ec.core.time/span 1 8) (ec.core.time/span 5 8)) "allen :finished-by")

  ;; Calendar projection at display boundary only
  (let [jan-ms (ec.core.time/parse-iso8601 "2026-01-15T12:30:00Z")]
    (assert! (= "2026-01-15T12:30:00Z" (ec.core.time/iso8601 jan-ms)) "iso8601 round-trip exact"))
  (println "[PASS] 1. ec.core.time: half-open integer spans + all 13 Allen relations + pure ISO-8601 projection"))

;; ── 2. ec.data.store + datom.wal: Durable WAL, Bitemporal PLAN-115, Crash Recovery & Compaction ──
(let [dir (str "/tmp/ec-phase3-datom-" (ec.sys/unique-id))
      jan (ec.core.time/parse-iso8601 "2026-01-01T00:00:00Z")
      mar (ec.core.time/parse-iso8601 "2026-03-15T00:00:00Z")
      jun (ec.core.time/parse-iso8601 "2026-06-01T00:00:00Z")
      jul (ec.core.time/parse-iso8601 "2026-07-15T00:00:00Z")
      conn (datom.wal/open dir)]
  ;; Tx 1: price = 100 valid [Jan, Jun)
  (let [tx1 (datom.wal/transact! conn [[:db/add :order/1 :amt 100]] {:valid-from jan :valid-to jun})
        ;; Tx 2: price = 120 valid [Jun, ∞)
        tx2 (datom.wal/transact! conn [[:db/add :order/1 :amt 120]] {:valid-from jun})
        ;; Tx 3: status = :shipped (always valid)
        tx3 (datom.wal/transact! conn [{:db/id :order/1 :status :shipped}])
        d (datom.wal/db conn)]
    (assert! (= 1 (:t tx1)) "tx1 = 1")
    (assert! (= 2 (:t tx2)) "tx2 = 2")
    (assert! (= 3 (:t tx3)) "tx3 = 3")

    ;; Sound bitemporal valid-at (PLAN-115: valid-time filters BEFORE tx-time supersession!)
    (assert! (= 100 (:amt (datom.wal/entity (datom.wal/valid-at d mar) :order/1))) "March price = 100")
    (assert! (= 120 (:amt (datom.wal/entity (datom.wal/valid-at d jul) :order/1))) "July price = 120")
    (assert! (= :shipped (:status (datom.wal/entity (datom.wal/valid-at d mar) :order/1))) "Always-valid status visible in March")

    ;; Exact disjoint partition between as-of (inclusive) and since (exclusive)
    (let [past (datom.wal/datoms (datom.wal/history (datom.wal/as-of d 1)))
          later (datom.wal/datoms (datom.wal/history (datom.wal/since d 1)))
          full (datom.wal/datoms (datom.wal/history d))]
      (assert! (= (count full) (+ (count past) (count later))) "as-of + since partition history exactly"))

    ;; Entity refuses history view (datom.time invariant!)
    (let [refused? (try (datom.wal/entity (datom.wal/history d) :order/1) false (catch _ true))]
      (assert! refused? "entity must refuse history view"))

    ;; CAS + range scan on underlying store
    (let [st (:store conn)]
      (assert! (ec.data.store/cas! st "k/cas" nil "v1") "cas nil->v1 succeeds")
      (assert! (not (ec.data.store/cas! st "k/cas" "wrong" "v2")) "cas stale fails")
      (assert! (ec.data.store/cas! st "k/cas" "v1" "v2") "cas v1->v2 succeeds")
      (assert! (= 3 (ec.data.store/count-range st "datom/" "datom0" 100)) "count-range counts 3 datoms"))

    ;; Simulate crash with torn WAL tail!
    (datom.wal/close conn)
    (ec.io.files/append (ec.io.path/join dir "ec.wal") "ECWL\x01\x99\x00\x00\x00CORRUPTED_TORN_TAIL")

    ;; Reopen after crash: all 3 txes survive + torn tail cleanly truncated!
    (let [conn2 (datom.wal/open dir)
          d2 (datom.wal/db conn2)]
      (assert! (= 100 (:amt (datom.wal/entity (datom.wal/valid-at d2 mar) :order/1))) "Survived crash: March=100")
      (assert! (= 120 (:amt (datom.wal/entity (datom.wal/valid-at d2 jul) :order/1))) "Survived crash: July=120")
      (assert! (= "v2" (ec.data.store/get (:store conn2) "k/cas")) "Survived crash: CAS key=v2")

      ;; Atomic checkpoint compaction -> WAL resets to 0 bytes, reopen from snapshot alone!
      (let [cp (datom.wal/checkpoint! conn2)]
        (assert! (>= (:entries cp) 5) "checkpoint wrote all entries")
        (assert! (= 0 (:wal-bytes (ec.data.store/stats (:store conn2)))) "WAL compacted to 0 bytes"))
      (datom.wal/close conn2)

      (let [conn3 (datom.wal/open dir)
            d3 (datom.wal/db conn3)]
        (assert! (= 100 (:amt (datom.wal/entity (datom.wal/valid-at d3 mar) :order/1))) "Snapshot reopen: March=100")
        (assert! (= 120 (:amt (datom.wal/entity (datom.wal/valid-at d3 jul) :order/1))) "Snapshot reopen: July=120")
        (datom.wal/close conn3))))
  (println "[PASS] 2. ec.data.store + datom.wal: durable WAL + PLAN-115 bitemporal + torn-tail crash recovery + atomic checkpoint!"))

;; ── 3. ec.pubsub: In-Process Topic Fan-Out ───────────────────────────────────
(let [me (ec.system.process/self)]
  (ec.pubsub/subscribe "phase3/events")
  (assert! (= 1 (ec.pubsub/broadcast "phase3/events" [:ping 42])) "broadcast reached 1 subscriber")
  (let [got (receive [:ping n] n (after 500 :timeout))]
    (assert! (= 42 got) "pubsub delivered [:ping 42]"))
  (ec.pubsub/unsubscribe "phase3/events")
  (assert! (= 0 (ec.pubsub/broadcast "phase3/events" [:ping 99])) "unsubscribed cleanly")
  (println "[PASS] 3. ec.pubsub: live topic subscribe/broadcast/unsubscribe"))

(println "PHASE 3 CORE ENCHANT SUITE PASSED!")
