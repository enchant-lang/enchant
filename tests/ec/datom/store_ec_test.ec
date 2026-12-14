;; tests/ec/datom/store_ec_test.ec — Native Enchant Datom pluggable storage &
;; full-stack verification (store-ec, store-map, store-ets, custom wrapper,
;; composite tuples, full-text, blobs/files, watches, history, excision).

(ns ec.datom.store-ec-test
  (:require [datom]
            [datom.store :as ds]
            [datom.store.ec :as store-ec]
            [datom.store.durable :as durable]
            [datom.store.map :as store-map]
            [datom.store.ets :as store-ets]
            [datom.store.file :as dfile]
            [datom.index.text :as dtext]
            [datom.index.compound :as compound]
            [datom.index :as dindex]))

(defn- fresh-dir [tag]
  (str "/tmp/ec-datom-test-" tag "-" (ec.sys/pid) "-" (ec.sys/unique-id)))

;; ── 1. Pluggable Custom Wrapper Store (proves Store protocol composability) ──

(defrecord CountingWrapperStore [inner puts commits])

(defn- wrap-store [inner]
  (->CountingWrapperStore inner (atom 0) (atom 0)))

(extend-type CountingWrapperStore
  datom.store/Store
  (-get [s k] (ds/-get (:inner s) k))
  (-range [s lo hi] (ds/-range (:inner s) lo hi))
  (-put [s k v]
    (swap! (:puts s) inc)
    (ds/-put (:inner s) k v)
    s)
  (-delete [s k]
    (ds/-delete (:inner s) k)
    s)
  (-update [s k f]
    (let [[_ nv] (ds/-update (:inner s) k f)]
      [s nv]))
  (-commit [s ops]
    (swap! (:commits s) inc)
    (ds/-commit (:inner s) ops)
    s))

(extend-protocol datom.store/Count
  CountingWrapperStore
  (-count-range [s lo hi limit]
    (ds/-count-range (:inner s) lo hi limit)))

(extend-protocol datom.store/Durable
  CountingWrapperStore
  (-sync [s] (ds/-sync (:inner s)) s))

(extend-protocol datom.store/Closeable
  CountingWrapperStore
  (-close [s] (ds/-close (:inner s))))

;; ── 2. Store Conformance Suite (runs identically across every backend) ──────

(defn- key-str [k]
  (if (string? k) k (ec.data.bytes/from-iolist [k])))

(defn- run-store-conformance! [label make-store cleanup!]
  (let [s (make-store)]
    (try
      ;; Point ops
      (assert (nil? (ds/-get s "absent")) (str label ": absent key is nil"))
      (ds/-put s "k1" 42)
      (assert (= 42 (ds/-get s "k1")) (str label ": get after put"))
      (ds/-put s "k1" 99)
      (assert (= 99 (ds/-get s "k1")) (str label ": put replaces"))
      (ds/-delete s "k1")
      (assert (nil? (ds/-get s "k1")) (str label ": delete removes"))
      (ds/-delete s "k1")
      (assert (nil? (ds/-get s "k1")) (str label ": delete idempotent"))

      ;; Ordered inclusive range scans
      (ds/-put s "c" 3)
      (ds/-put s "a" 1)
      (ds/-put s "d" 4)
      (ds/-put s "b" 2)
      (let [all (ds/-range s nil nil)
            ks (mapv (fn [row] (key-str (get row 0))) all)
            vs (mapv (fn [row] (get row 1)) all)]
        (assert (= ["a" "b" "c" "d"] ks) (str label ": ascending order"))
        (assert (= [1 2 3 4] vs) (str label ": values match order")))

      (let [sub (ds/-range s "b" "c")
            ks (mapv (fn [row] (key-str (get row 0))) sub)]
        (assert (= ["b" "c"] ks) (str label ": inclusive bounds [b, c]")))

      (assert (= [] (ds/-range s "z" nil)) (str label ": past last key empty"))
      (assert (= [] (ds/-range s "c" "a")) (str label ": inverted bounds empty"))

      ;; Bounded inclusive count
      (assert (= {:count 4 :capped false} (ds/-count-range s nil nil 10))
              (str label ": uncapped count"))
      (assert (= {:count 2 :capped false} (ds/-count-range s "b" "c" 10))
              (str label ": inclusive sub-range count"))
      (assert (= {:count 2 :capped true} (ds/-count-range s nil nil 2))
              (str label ": capped count"))
      ;; The Count contract: a range holding EXACTLY `limit` keys answers
      ;; :capped true, without reading a key past the limit.
      (assert (= {:count 4 :capped true} (ds/-count-range s nil nil 4))
              (str label ": exactly-limit count is capped"))
      (assert (= {:count 2 :capped true} (ds/-count-range s "b" "c" 2))
              (str label ": exactly-limit sub-range count is capped"))
      (assert (= {:count 1 :capped true} (ds/-count-range s "c" "c" 1))
              (str label ": exact-key probe is capped"))

      ;; Atomic -update
      (let [[_ v1] (ds/-update s "counter" (fn [cur] (inc (or cur 0))))
            [_ v2] (ds/-update s "counter" (fn [cur] (inc (or cur 0))))]
        (assert (= 1 v1) (str label ": first update from nil"))
        (assert (= 2 v2) (str label ": second update")))

      ;; Atomic ordered -commit (retract then reassert same key!)
      (ds/-commit s [[:delete "a"] [:put "a" 100] [:put "e" 5] [:delete "d"]])
      (assert (= 100 (ds/-get s "a")) (str label ": ordered commit delete-then-put"))
      (assert (= 5 (ds/-get s "e")) (str label ": commit put"))
      (assert (nil? (ds/-get s "d")) (str label ": commit delete"))
      (finally
        (cleanup! s)))))

(let [dir (fresh-dir "durable")]
  (run-store-conformance! "durable" #(durable/open dir)
    (fn [s] (durable/close! s) (ec.io.files/rm-rf dir))))
(run-store-conformance! "store-map" #(store-map/open) (fn [_] nil))
(run-store-conformance! "store-ets" #(store-ets/open) (fn [_] nil))
(let [d (fresh-dir "conf-ec")]
  (run-store-conformance! "store-ec"
                          #(store-ec/open d)
                          (fn [s] (store-ec/close! s) (ec.io.files/rm-rf d))))
(let [d (fresh-dir "conf-wrap")
      w-ref (atom nil)]
  (run-store-conformance! "custom-wrapper"
                          #(let [w (wrap-store (store-ec/open d))]
                             (reset! w-ref w)
                             w)
                          (fn [w]
                            (assert (> @(:puts w) 0) "wrapper observed puts")
                            (assert (> @(:commits w) 0) "wrapper observed commits")
                            (ds/-close w)
                            (ec.io.files/rm-rf d))))

(doseq [[open-store sync-store! checkpoint-store!]
        [[store-ec/open store-ec/sync! store-ec/checkpoint!]
         [durable/open durable/sync! durable/checkpoint!]]]
;; ── 3. Durability, Checkpoint, Lock Lifecycle, and Reopen ───────────────────

(let [dir (fresh-dir "durable")]
  (try
    (let [s1 (open-store dir)]
      (assert (ds/durable? s1) "store-ec satisfies Durable")
      (assert (ds/-alive? s1) "store-ec alive after open")

      ;; Exclusive OS writer lock rejects second open with typed :store-already-open
      (let [err (try (open-store dir) nil (catch e e))]
        (assert (some? err) "second open must fail while locked")
        (assert (= :store-already-open (:reason (ex-data err)))
                (str "expected :store-already-open, got " (ex-data err))))

      ;; Connect, transact, sync, checkpoint, close
      (let [c (datom/connect-with s1 [{:db/ident :item/code
                                       :db/valueType :db.type/string
                                       :db/unique :db.unique/identity}
                                      {:db/ident :item/val
                                       :db/valueType :db.type/long}])]
        (datom/transact! c [{:db/id -1 :item/code "x" :item/val 42}])
        (sync-store! s1)
        (let [cp (checkpoint-store! s1)]
          (assert (> (:entries cp) 0) "checkpoint wrote SSTable entries"))
        (datom/close! c))

      (assert (not (ds/-alive? s1)) "store-ec not alive after datom/close!"))

    ;; Reopen same directory cleanly after close!
    (let [s2 (open-store dir)
          c2 (datom/connect-with s2)]
      (try
        (assert (= #{[42]} (datom/q '[:find ?v :where [?e :item/code "x"] [?e :item/val ?v]]
                                    (datom/db c2)))
                "data survives checkpoint + close + reopen")
        (finally
          (datom/close! c2))))
    (finally
      (ec.io.files/rm-rf dir)
      (ec.io.files/rm-rf (str dir ".blobs")))))

;; ── 4. Multi-Platform Messenger Workload on Native Datom (`store-ec`) ───────

(let [dir (fresh-dir "messenger")
      schema [{:db/ident :person/id     :db/valueType :db.type/string :db/unique :db.unique/identity}
              {:db/ident :person/name   :db/valueType :db.type/string}
              {:db/ident :ident/key     :db/valueType :db.type/string :db/unique :db.unique/identity}
              {:db/ident :ident/platform :db/valueType :db.type/keyword}
              {:db/ident :ident/person  :db/valueType :db.type/ref}
              {:db/ident :room/key      :db/valueType :db.type/string :db/unique :db.unique/identity}
              {:db/ident :room/platform :db/valueType :db.type/keyword}
              {:db/ident :room/kind     :db/valueType :db.type/keyword}
              {:db/ident :room/peer     :db/valueType :db.type/ref}
              {:db/ident :msg/room      :db/valueType :db.type/ref :db/index true}
              {:db/ident :msg/sender    :db/valueType :db.type/ref}
              {:db/ident :msg/sent-at   :db/valueType :db.type/long :db/index true}
              {:db/ident :msg/room+sent :db/valueType :db.type/tuple
               :db/tupleAttrs [:msg/room :msg/sent-at] :db/index true}
              {:db/ident :msg/text      :db/valueType :db.type/string :db/fulltext true}
              {:db/ident :msg/file      :db/valueType :db.type/file}]]
  (try
    (let [s (open-store dir)
          c (datom/connect-with s schema)
          t1-events (atom [])
          t2-events (atom [])
          w1 (datom/watch c '[?e :msg/text ?v] (fn [ev] (swap! t1-events conj ev)))
          w2 (datom/watch c '[:find ?e ?t :where [?e :msg/text ?t]] (fn [ev] (swap! t2-events conj ev)))
          att (dfile/file "fake-jpeg-bytes-for-chat-photo" {:media-type "image/jpeg"})]

  ;; Seed separate Telegram and WhatsApp contacts for Alice + messages
  (let [tx (datom/transact! c
             [{:db/id -1 :person/id "p-alice-tg" :person/name "Alice"}
              {:db/id -2 :person/id "p-alice-wa" :person/name "Alice WA"}
              {:db/id -3 :ident/key "tg:user:101" :ident/platform :telegram :ident/person -1}
              {:db/id -4 :ident/key "wa:jid:5511@s.whatsapp.net" :ident/platform :whatsapp :ident/person -2}
              {:db/id -5 :room/key "tg:dm:101" :room/platform :telegram :room/kind :dm :room/peer -3}
              {:db/id -6 :room/key "wa:dm:5511" :room/platform :whatsapp :room/kind :dm :room/peer -4}
              {:db/id -10 :msg/room -5 :msg/sender -3 :msg/sent-at 1000 :msg/text "hello from telegram"}
              {:db/id -11 :msg/room -6 :msg/sender -4 :msg/sent-at 2000 :msg/text "restaurant link on whatsapp" :msg/file att}
              {:db/id -12 :msg/room -5 :msg/sender -3 :msg/sent-at 3000 :msg/text "see you at seven"}])
        m10 (get (:tempids tx) -10)
        m11 (get (:tempids tx) -11)
        r-tg (get (:tempids tx) -5)]

    ;; Wait for both observers, including when concurrent disk work delays delivery.
    (let [deadline (+ (ec.core.time/monotonic-time :millisecond) 2000)]
      (loop []
        (when (and (or (empty? @t1-events) (empty? @t2-events))
                   (< (ec.core.time/monotonic-time :millisecond) deadline))
          (Process/sleep 5)
          (recur))))
    (assert (seq @t1-events) "T1 pattern watch fired on commit")
    (assert (seq @t2-events) "T2 query diff watch fired on commit")
    (assert (= 3 (count (:added (first @t2-events)))) "T2 diff reports all 3 added messages")

    ;; Before merge: p-alice-tg only sees Telegram messages
    (let [unified-q '[:find ?sent ?plat ?txt
                      :in $ ?pid
                      :where
                      [?p :person/id ?pid]
                      [?i :ident/person ?p]
                      [?r :room/kind :dm]
                      [?r :room/peer ?i]
                      [?r :room/platform ?plat]
                      [?m :msg/room ?r]
                      [?m :msg/sent-at ?sent]
                      [?m :msg/text ?txt]]]
      (assert (= 2 (count (datom/q unified-q (datom/db c) "p-alice-tg")))
              "before merge: only 2 TG messages")

      ;; Merge Alice WA identity into Alice TG person in ONE tx (zero messages rewritten!)
      (let [db0 (datom/db c)
            wa-ident (:db/id (datom/entity db0 [:ident/key "wa:jid:5511@s.whatsapp.net"]))
            alice-tg (:db/id (datom/entity db0 [:person/id "p-alice-tg"]))
            alice-wa (:db/id (datom/entity db0 [:person/id "p-alice-wa"]))]
        (datom/transact! c [[:db/add wa-ident :ident/person alice-tg]])

        ;; After merge: unified timeline interleaves Telegram + WhatsApp chronologically!
        (let [timeline (sort-by first (datom/q unified-q (datom/db c) "p-alice-tg"))]
          (assert (= [[1000 :telegram "hello from telegram"]
                      [2000 :whatsapp "restaurant link on whatsapp"]
                      [3000 :telegram "see you at seven"]]
                     timeline)
                  "after merge: unified TG+WA timeline"))

        ;; Reverse-ref pull shows both platform identities on one person
        (let [pulled (datom/pull (datom/db c) '[:person/name {:ident/_person [:ident/key]}] [:person/id "p-alice-tg"])]
          (assert (= #{"tg:user:101" "wa:jid:5511@s.whatsapp.net"}
                     (set (map :ident/key (:ident/_person pulled))))
                  "reverse pull lists both merged identities"))

        ;; Unmerge cleanly back to p-alice-wa
        (datom/transact! c [[:db/add wa-ident :ident/person alice-wa]])
        (assert (= 2 (count (datom/q unified-q (datom/db c) "p-alice-tg")))
                "after unmerge: back to 2 TG messages")
        (assert (= 1 (count (datom/q unified-q (datom/db c) "p-alice-wa")))
                "after unmerge: WA message restored to p-alice-wa")

        ;; Re-merge for reopen test
        (datom/transact! c [[:db/add wa-ident :ident/person alice-tg]])))

    ;; Message edit preserves full history (assert old, retract old, assert new)
    (datom/transact! c [[:db/add m10 :msg/text "hello from telegram (edited)"]])
    (assert (= "hello from telegram (edited)" (:msg/text (datom/entity (datom/db c) m10))))
    (let [chg (datom/changes (datom/db c) m10 :msg/text)]
      (assert (= ["hello from telegram" "hello from telegram (edited)"]
                 (mapv :value (filter :added chg)))
              "history preserves original + edited message"))

    ;; Composite tuple index + reverse OrderedPageScan (:desc) for bottom-up timeline
    (let [lo (compound/tuple-prefix (datom.db/schema-of (datom/db c)) :msg/room+sent [r-tg])
          hi (dindex/prefix-end lo)
          page (ds/-ordered-page s lo nil hi 1 :desc 65536)]
      (assert (= 1 (count (:datoms page))) "reverse ordered page returns 1 newest message")
      (assert (= [r-tg 3000] (get (first (:datoms page)) 2))
              "reverse ordered page returns newest timestamp 3000 first"))

    ;; Full-text search across platforms
    (assert (= #{m11} (:eids (dtext/candidates (datom/db c) :msg/text "restaurant"
                                               {:rows 100 :seeks 100 :bytes 65536})))
            "fulltext finds WhatsApp message")

    ;; Content-addressed file attachment via datom.blob.fs
    (let [stored (:msg/file (datom/entity (datom/db c) m11))]
      (assert (dfile/file? stored) "stored attachment is a DFile record")
      (assert (= "fake-jpeg-bytes-for-chat-photo" (datom/file-bytes (datom/db c) stored))
              "file-bytes round-trips through blob-fs"))

    ;; Unwatch & close, then reopen and verify everything persisted (including fulltext & blob!)
    (datom/unwatch w1)
    (datom/unwatch w2)
    (checkpoint-store! s)
    (datom/close! c)

    (let [s2 (open-store dir)
          c2 (datom/connect-with s2)
          db2 (datom/db c2)
          stored2 (:msg/file (datom/entity db2 m11))]
      (assert (dfile/file? stored2) "DFile record survives reopen")
      (assert (= "fake-jpeg-bytes-for-chat-photo" (datom/file-bytes db2 stored2))
              "blob bytes survive reopen")
      (assert (= #{m11} (:eids (dtext/candidates db2 :msg/text "restaurant"
                                                 {:rows 100 :seeks 100 :bytes 65536})))
              "fulltext index survives reopen")

      ;; Excision physically removes entity from current AND history
      (datom/excise! c2 [[:entity m10]])
      (assert (nil? (datom/entity (datom/db c2) m10)) "excised message absent from current db")
      (assert (empty? (datom/changes (datom/db c2) m10 :msg/text))
              "excised message absent from history")
      (datom/close! c2))))
    (finally
      (ec.io.files/rm-rf dir)
      (ec.io.files/rm-rf (str dir ".blobs")))))

)
:ok
