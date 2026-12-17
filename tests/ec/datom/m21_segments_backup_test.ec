(ns test.ec.datom.m21-segments-backup-test
  (:require [datom :as d]
            [datom.store.backup :as backup]
            [datom.store.durable :as disk]
            [datom.store.retention :as ret]
            [datom.store.segments :as segs]
            [dev.test]))

(defn- temp-dir [tag]
  (let [p (str (ec.sys/tmp-dir) "/ec-m21-" tag "-" (ec.sys/unique-id))]
    (ec.io.files/mkdir-p p)
    p))

;; 1. Segmented immutable runs, incremental overlapping compaction, retention-pinned
;;    reclamation, cold-block bitrot scrubbing, and verified peer repair
(let [dir (temp-dir "segments")]
  (try
    (let [s (segs/open dir {:block-size 4})]
      ;; Write two disjoint cold segments at L1 ("a0".."a5" and "z0".."z5")
      (let [s-a (segs/write-segment! s (mapv #(vector (str "a" %) %) (range 6)) 10 1)
            s-z (segs/write-segment! s (mapv #(vector (str "z" %) %) (range 6)) 10 1)
            ;; Write new L0 segment overlapping ONLY "a*" (updates a2 -> 999, deletes a4)
            s-l0 (segs/write-segment! s [["a2" 999] ["a4" :datom.seg/tombstone] ["a6" 66]] 20 0)]
        (dev.test/assert-eq! "L0 overrides L1 for a2" (segs/get-key s "a2") 999)
        (dev.test/assert-eq! "L0 tombstone hides a4" (segs/get-key s "a4") nil)
        (dev.test/assert-eq! "cold z3 readable" (segs/get-key s "z3") 3)

        ;; Compact L0 -> L1: merges ONLY s-a + s-l0, leaving cold s-z UNTOUCHED!
        (let [cmp (segs/compact-level! s 0 1)]
          (dev.test/assert-eq! "compacted 2 overlapping segments" (:compacted cmp) 2)
          (dev.test/assert-eq! "cold z segment untouched" (:untouched cmp) 1)
          (dev.test/assert-eq! "a2 still 999 after compaction" (segs/get-key s "a2") 999)
          (dev.test/assert-eq! "a4 still deleted" (segs/get-key s "a4") nil)
          (dev.test/assert-eq! "range scan exact"
                               (segs/range-scan s "a1" "a6")
                               [["a1" 1] ["a2" 999] ["a3" 3] ["a5" 5] ["a6" 66]])

          ;; Retention-aware reclamation: reader pinned at tx=15 keeps s-l0 (max-tx=20) pinned,
          ;; reclaims s-a (max-tx=10 < 15)!
          (let [r0 (-> (ret/make-tracker {:head-tx 30})
                       (ret/pin-reader "r1" 15 1000))
                rec1 (segs/reclaim-retired! s r0)
                r1 (ret/release-reader r0 "r1")
                rec2 (segs/reclaim-retired! s r1)]
            (dev.test/assert-eq! "s-a reclaimed while s-l0 stayed pinned" (:reclaimed rec1) [(:id s-a)])
            (dev.test/assert-eq! "s-l0 stayed pinned" (:still-pinned rec1) [(:id s-l0)])
            (dev.test/assert-eq! "s-l0 reclaimed after reader released" (:reclaimed rec2) [(:id s-l0)]))

          ;; Clean scrub passes
          (let [sc1 (segs/scrub! s)]
            (dev.test/assert-eq! "clean scrub ok" (:ok? sc1) true)
            (dev.test/assert-eq! "checked both live L1 segments" (:segments-checked sc1) 2))

          ;; Inject 1-byte bitrot into cold z segment -> scrub catches it!
          (let [z-path (str dir "/seg-" (:id s-z) ".seg")
                good-bytes (ec.io.files/read z-path)
                bad-bytes (clojure.string/replace good-bytes "z3" "zX")]
            (ec.io.files/write z-path bad-bytes)
            (let [sc2 (segs/scrub! s)]
              (dev.test/assert-eq! "bitrot detected fail-closed" (:ok? sc2) false)
              (dev.test/assert-eq! "corrupted segment identified" (:seg-id (first (:corrupted sc2))) (:id s-z)))
            ;; Tampered peer repair rejected; authentic peer repair restores 100%!
            (let [bad-rep (try (segs/repair-segment! s (:id s-z) bad-bytes) nil (catch e (ex-data e)))]
              (dev.test/assert-eq! "bad peer copy rejected" (:kind bad-rep) :repair-digest-mismatch))
            (segs/repair-segment! s (:id s-z) good-bytes)
            (dev.test/assert-eq! "scrub passes after verified repair" (:ok? (segs/scrub! s)) true)
            (dev.test/assert-eq! "z3 readable again after repair" (segs/get-key s "z3") 3)))))
    (finally (ec.io.files/rm-rf dir))))

;; 2. Full + Incremental Content-Addressed Backup & Point-in-Time Recovery (PITR)
(let [dir (temp-dir "pitr-backup")
      src-dir (str dir "/src-db")
      bak-dir (str dir "/backups")
      r1-dir  (str dir "/restore-tx1")
      r2-dir  (str dir "/restore-latest")
      sch [{:db/ident :acct/id   :db/valueType :db.type/string :db/unique :db.unique/identity}
           {:db/ident :acct/bal  :db/valueType :db.type/long   :db/index true}]]
  (try
    (let [c (d/connect-with (disk/open src-dir {:layout :paged-ranges}) sch)
          q-bal '[:find ?id ?b :where [?e :acct/id ?id] [?e :acct/bal ?b]]]
      (try
        ;; tx1: initial accounts -> Full Backup
        (let [r1 (d/transact! c [{:db/id -1 :acct/id "alice" :acct/bal 100}
                                 {:db/id -2 :acct/id "bob"   :acct/bal 50}])
              tx1 (d/basis-t (:db-after r1))
              b-full (backup/backup-full! (:db-after r1) bak-dir)
              ;; tx2: transfer 30 -> Incremental Backup 1
              a-eid (first (d/eids-by (:db-after r1) :acct/id "alice"))
              b-eid (first (d/eids-by (:db-after r1) :acct/id "bob"))
              r2 (d/transact! c [{:db/id a-eid :acct/bal 70}
                                 {:db/id b-eid :acct/bal 80}])
              tx2 (d/basis-t (:db-after r2))
              b-inc1 (backup/backup-incremental! (:db-after r2) bak-dir)
              ;; tx3: add charlie -> Incremental Backup 2
              r3 (d/transact! c [{:db/id -1 :acct/id "charlie" :acct/bal 200}])
              b-inc2 (backup/backup-incremental! (:db-after r3) bak-dir)
              ver (backup/verify-backup! bak-dir)]
          (dev.test/assert-eq! "full backup kind" (:kind b-full) :full)
          (dev.test/assert-eq! "inc1 backup kind" (:kind b-inc1) :incremental)
          (dev.test/assert-eq! "inc2 only captured 2 datoms" (:datom-count b-inc2) 2)
          (dev.test/assert-eq! "backup verification passed" (:ok? ver) true)
          (dev.test/assert-eq! "verified 6 chunks" (:chunks-verified ver) 6)

          ;; PITR 1: Cold-restore exact state at tx1 (BEFORE transfer & charlie!)
          (backup/restore-at-tx! bak-dir r1-dir tx1)
          (let [cr1 (d/connect-with (disk/open r1-dir {:layout :paged-ranges}) sch)]
            (try
              (dev.test/assert-eq! "PITR tx1 matches pre-transfer balances"
                                   (d/q q-bal (d/db cr1)) #{["alice" 100] ["bob" 50]})
              (finally (d/close! cr1))))

          ;; PITR 2: Cold-restore exact :latest state (tx3)
          (backup/restore-at-tx! bak-dir r2-dir :latest)
          (let [cr2 (d/connect-with (disk/open r2-dir {:layout :paged-ranges}) sch)]
            (try
              (dev.test/assert-eq! "PITR latest matches final balances"
                                   (d/q q-bal (d/db cr2)) #{["alice" 70] ["bob" 80] ["charlie" 200]})
              (finally (d/close! cr2))))

          ;; Bitrot in backup chunk MUST be caught by verify-backup!
          (let [cpath (str bak-dir "/chunks/" (:datoms-chunk b-inc2) ".chunk")]
            (ec.io.files/write cpath (str (ec.io.files/read cpath) "X"))
            (dev.test/assert-eq! "corrupted backup chunk detected" (:ok? (backup/verify-backup! bak-dir)) false)))
        (finally (d/close! c))))
    (finally (ec.io.files/rm-rf dir))))

(println "PASS: m21_segments_backup_test")
