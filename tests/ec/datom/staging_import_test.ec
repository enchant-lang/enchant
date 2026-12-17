(ns test.ec.datom.staging-import-test
  (:require [datom :as d]
            [datom.lease :as lease]
            [datom.store.durable :as disk]
            [datom.store.staging :as staging]
            [dev.test]))

(def bulk-schema
  (into lease/schema
        [{:db/ident :bulk/key     :db/valueType :db.type/string :db/unique :db.unique/identity}
         {:db/ident :bulk/batch   :db/valueType :db.type/long   :db/index true}
         {:db/ident :bulk/payload :db/valueType :db.type/string}]))

(defn- repeat-str [s n]
  (apply str (repeat n s)))

;; ── 1. Real >16 MiB atomic disk-backed import on durable store + reopen ──
;; 36 batches x 16 rows x ~32 KiB payload = ~18.4 MiB encoded (> 16 MiB = 16,777,216 bytes!)
(let [root (str (ec.sys/tmp-dir) "/staging-big-" (ec.sys/unique-id))
      store-dir (str root "/db")
      stage-dir (str root "/stage")
      payload-32k (repeat-str "0123456789abcdef" 2048) ; 32,768 bytes
      n-batches 36
      rows-per-batch 16
      total-rows (* n-batches rows-per-batch)]
  (try
    (let [c1 (d/connect-with (disk/open store-dir {:layout :paged-ranges}) bulk-schema)]
      (try
        (let [tok (lease/acquire! c1 "bulk-importer" "worker-1" 60000)
              st (staging/open-stage stage-dir {:max-chunk-bytes 1048576})
              basis0 (d/basis-t (d/db c1))]
          (doseq [b (range n-batches)]
            (let [rows (mapv (fn [j]
                               (let [idx (+ (* b rows-per-batch) j)]
                                 {:db/id (- -1 j)
                                  :bulk/key (str "k-" idx)
                                  :bulk/batch b
                                  :bulk/payload (str idx ":" payload-32k)}))
                             (range rows-per-batch))]
              (staging/stage-batch! st rows)))
          (let [sealed (staging/seal! st)]
            (dev.test/assert-eq! "staged payload strictly exceeds 16 MiB"
                                 (> (:total-bytes sealed) 16777216) true)
            (dev.test/assert-eq! "staged form count matches" (:total-forms sealed) total-rows)
            ;; Nothing visible in DB before commit-stage!
            (dev.test/assert-eq! "zero rows visible before commit"
                                 (count (d/datoms (d/db c1) :aevt :bulk/key)) 0)

            ;; Commit atomically under fenced lease!
            (let [receipt (staging/commit-stage! c1 stage-dir {:lease tok})
                  db1 (d/db c1)]
              (dev.test/assert-eq! "basis advanced by exactly 1 tx"
                                   (:tx receipt) (inc basis0))
              (dev.test/assert-eq! "current db basis matches receipt tx"
                                   (d/basis-t db1) (:tx receipt))
              (dev.test/assert-eq! "all 576 rows visible after single atomic tx"
                                   (count (d/datoms db1 :aevt :bulk/key)) total-rows)
              ;; Spot-check first, middle, last row payload integrity
              (let [e0 (d/entity db1 [:bulk/key "k-0"])
                    em (d/entity db1 [:bulk/key "k-288"])
                    el (d/entity db1 [:bulk/key (str "k-" (dec total-rows))])]
                (dev.test/assert-eq! "first row payload exact" (:bulk/payload e0) (str "0:" payload-32k))
                (dev.test/assert-eq! "middle row batch exact" (:bulk/batch em) 18)
                (dev.test/assert-eq! "last row payload exact"
                                     (:bulk/payload el) (str (dec total-rows) ":" payload-32k)))
              ;; Historical as-of before import still sees 0 rows!
              (dev.test/assert-eq! "as-of before import sees 0 rows"
                                   (count (d/datoms (d/as-of db1 basis0) :aevt :bulk/key)) 0)
              ;; Idempotent replay returns same receipt without duplicating
              (let [replay (staging/commit-stage! c1 stage-dir {:lease tok})]
                (dev.test/assert-eq! "idempotent replay flagged" (:idempotent? replay) true)
                (dev.test/assert-eq! "idempotent replay keeps same tx" (:tx replay) (:tx receipt))))))
        (finally (d/close! c1))))

    ;; Reopen durable store and verify every row survived power-off!
    (let [c2 (d/connect-with (disk/open store-dir {:layout :paged-ranges}) bulk-schema)]
      (try
        (dev.test/assert-eq! "all 576 rows durable across reopen"
                             (count (d/datoms (d/db c2) :aevt :bulk/key)) total-rows)
        (dev.test/assert-eq! "tx audit fenced-by persisted across reopen"
                             (:lease/fenced-by (d/entity (d/db c2) (d/basis-t (d/db c2))))
                             "bulk-importer")
        (finally (d/close! c2))))
    (finally (ec.io.files/rm-rf root))))

;; ── 2. Simulated mid-import crash -> zero partial visibility -> clean rollback -> retry ──
(let [root (str (ec.sys/tmp-dir) "/staging-crash-" (ec.sys/unique-id))
      store-dir (str root "/db")
      stage-dir (str root "/stage")]
  (try
    (let [c1 (d/connect-with (disk/open store-dir {:layout :paged-ranges}) bulk-schema)]
      (try
        (d/transact! c1 [{:db/id -1 :bulk/key "pre-existing" :bulk/batch 0 :bulk/payload "keep"}])
        (let [basis0 (d/basis-t (d/db c1))
              st (staging/open-stage stage-dir {:max-chunk-bytes 4096})]
          (doseq [b (range 6)]
            (staging/stage-batch! st [{:db/id -1 :bulk/key (str "c-" b) :bulk/batch b :bulk/payload (str "val-" b)}]))
          (staging/seal! st)
          ;; Inject crash right after chunk 2 (3 chunks written to store, BEFORE atomic publication!)
          (let [err (try (staging/commit-stage! c1 stage-dir {:fail-after-chunk 2})
                         nil
                         (catch e (:kind (ex-data e))))]
            (dev.test/assert-eq! "injected crash raised" err :injected-crash))
          ;; Zero partial visibility on live connection!
          (dev.test/assert-eq! "basis unchanged after crash" (d/basis-t (d/db c1)) basis0)
          (dev.test/assert-eq! "only pre-existing row visible"
                               (count (d/datoms (d/db c1) :aevt :bulk/key)) 1)
          (dev.test/assert-eq! "pending import recorded"
                               (some? (staging/pending-import c1)) true))
        (finally (d/close! c1))))

    ;; Reopen store after crash, verify zero partial visibility, recover!, then commit cleanly!
    (let [c2 (d/connect-with (disk/open store-dir {:layout :paged-ranges}) bulk-schema)]
      (try
        (dev.test/assert-eq! "zero partial visibility after reopen"
                             (count (d/datoms (d/db c2) :aevt :bulk/key)) 1)
        ;; Refuses new commit until recover! runs
        (dev.test/assert-eq! "new commit refused while pending import exists"
                             (try (staging/commit-stage! c2 stage-dir) :ok
                                  (catch e (:kind (ex-data e))))
                             :pending-import-exists)
        (let [rec (staging/recover! c2)]
          (dev.test/assert-eq! "recover! rolled back interrupted import" (:status rec) :rolled-back)
          (dev.test/assert-eq! "recover! deleted orphan datoms" (> (:removed-datoms rec) 0) true)
          (dev.test/assert-eq! "no pending import after recover!" (staging/pending-import c2) nil))
        ;; Ordinary write succeeds cleanly after rollback
        (d/transact! c2 [{:db/id -1 :bulk/key "after-recover" :bulk/batch 99 :bulk/payload "ok"}])
        ;; Now retry the sealed stage cleanly — all 6 staged rows publish atomically!
        (let [res (staging/commit-stage! c2 stage-dir {:cleanup? true})]
          (dev.test/assert-eq! "retry committed all 6 staged forms" (:total-forms res) 6)
          (dev.test/assert-eq! "pre-existing + after-recover + 6 staged = 8 rows"
                               (count (d/datoms (d/db c2) :aevt :bulk/key)) 8)
          (dev.test/assert-eq! "stage dir cleaned up" (ec.io.files/exists? stage-dir) false))
        (finally (d/close! c2))))
    (finally (ec.io.files/rm-rf root))))

;; ── 3. Corruption detection & fenced-lease refusal ──
(let [root (str (ec.sys/tmp-dir) "/staging-corrupt-" (ec.sys/unique-id))
      stage-dir (str root "/stage")
      c (d/connect bulk-schema)]
  (try
    (let [tok (lease/acquire! c "imp" "node-1" 500 {:now 1000})
          st (staging/open-stage stage-dir)]
      (staging/stage-batch! st [{:db/id -1 :bulk/key "x1" :bulk/batch 1 :bulk/payload "hello"}])
      (staging/seal! st)
      ;; Expired lease refuses commit fail-closed
      (dev.test/assert-eq! "expired lease refuses staged commit"
                           (try (staging/commit-stage! c stage-dir {:lease tok :now 2000}) :ok
                                (catch e (:kind (ex-data e))))
                           :lease-fenced)
      ;; Corrupt a byte inside stage.bin -> verify-stage! refuses fail-closed!
      (let [fd (ec.io.fd/open (str stage-dir "/stage.bin") :rw)]
        (try
          (ec.io.fd/write-at fd 24 (ec.data.bytes/pack [:u8 255]))
          (finally (ec.io.fd/close fd))))
      (dev.test/assert-eq! "corrupted stage.bin rejected by CRC verification"
                           (try (staging/verify-stage! stage-dir) :ok
                                (catch e (:kind (ex-data e))))
                           :corrupt-stage))
    (finally
      (d/close! c)
      (ec.io.files/rm-rf root))))

(println "[staging_import_test] PASS")
