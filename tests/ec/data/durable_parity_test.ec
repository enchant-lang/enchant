(ns ec.data.durable-parity-test
  (:require [ec.data.durable :as d] [ec.data.store :as old] [ec.data.store.format :as wal]))

(defn- tmp [] (str (ec.sys/tmp-dir) "/parity-" (ec.sys/pid) "-" (ec.sys/unique-id)))

;; A separate sorted map, plus the shipped engine, check every batch.
(let [a (tmp) b (tmp) x (old/open a) y (d/open b) ref (atom (sorted-map))]
  (dotimes [i 40]
    (let [ops (mapv (fn [j]
                      (let [n (+ (* i 7) j) k (str "k" (mod (* 73 n) 157))]
                        (if (zero? (mod n 5)) [:delete k] [:put k (str "v" n)])))
                    (range 7))]
      (old/commit! x ops false)
      (d/commit! y ops false)
      (doseq [op ops]
        (if (= :put (first op))
          (swap! ref assoc (nth op 1) (nth op 2))
          (swap! ref dissoc (nth op 1))))
      (when (= 24 i) (old/checkpoint! x) (d/checkpoint! y))
      (assert (= (mapv vec @ref) (d/range y nil nil)) "reference mismatch")
      (assert (= (mapv vec @ref) (mapv vec (old/range x nil nil))) "legacy mismatch")))
  (old/close x)
  (d/close y)
  (let [reader (d/open a) legacy (old/open b)]
    (assert (= (mapv vec @ref) (d/range reader nil nil)) "read legacy snapshot and WAL")
    (assert (= (mapv vec @ref) (mapv vec (old/range legacy nil nil))) "old runtime reads new files")
    (old/close legacy)
    (let [seen (atom [])]
      (d/visit reader nil nil false
        (fn [k v]
          (when (empty? @seen)
            (d/put! reader "z" "later")
            (d/checkpoint! reader))
          (swap! seen conj [(ec.data.bytes/to-string k) (ec.data.bytes/to-string v)])
          true))
      (assert (= (mapv vec @ref) @seen) "pinned snapshot across reentrant checkpoint"))
    (d/close reader))
  (ec.io.files/rm-rf a)
  (ec.io.files/rm-rf b))

(let [dir (tmp) h (d/open dir)]
  (d/put! h "key" "value")
  (let [k (:last (d/page h nil nil nil 1 false nil))]
    (d/checkpoint! h)
    (assert (= k (:last (d/page h nil nil nil 1 false nil))) "cursor identity"))
  (d/close h)
  ;; Sparse file exercises actual offsets above 1 TiB without materializing the gap.
  (let [fd (ec.io.fd/open (str dir "/sparse") :rw) offset 1099511627809]
    (ec.io.fd/truncate fd offset)
    (ec.io.fd/append fd "sentinel")
    (assert (= "sentinel" (ec.data.bytes/to-string (ec.io.fd/pread fd offset 8))))
    (ec.io.fd/close fd))
  (ec.io.files/rm-rf dir))

(defn- patch-byte! [path offset]
  (let [fd (ec.io.fd/open path :rw)]
    (try (ec.io.fd/write-at fd offset "!")
         (finally (ec.io.fd/close fd)))))

(let [dir (tmp) h (d/open dir)]
  (d/commit! h [[:put "a" "alpha"] [:put "b" "beta"]])
  (assert (try (d/commit! h [[:put "c" "bad"] [:typo "d"]]) false (catch e true)))
  (assert (nil? (d/get h "c")) "invalid batch applied a prefix")
  (d/checkpoint! h)
  (d/close h)
  (patch-byte! (str dir "/ec.idx") 36)
  (let [reader (d/open dir)]
    (assert (= "beta" (d/get reader "b")) "bad sparse index rebuilt")
    (d/close reader))
  (patch-byte! (str dir "/ec.snap") 17)
  (assert (try (d/open dir) false (catch e true)) "damaged snapshot accepted")
  (ec.io.files/rm-rf dir))

(let [dir (tmp) h (d/open dir) path (str dir "/ec.wal")]
  (d/put! h "a" "alpha" true)
  (d/put! h "b" "beta" true)
  (let [len (:wal-bytes (d/stats h))]
    (d/close h)
    (patch-byte! path 14)
    (assert (try (d/open dir) false (catch e true)) "corrupt frame must fail closed")
    (let [fd (ec.io.fd/open path :read)]
      (assert (= len (ec.io.fd/size fd)) "corruption must not truncate later acknowledged frames")
      (ec.io.fd/close fd)))
  (ec.io.files/rm-rf dir))

(let [dir (tmp) h (d/open dir {:wal-budget 80})]
  (dotimes [i 24]
    (d/commit! h [[:put (str "k" i) "v"] [:put "latest" (str i)]])
    (assert (<= (:wal-bytes (d/stats h)) 80)))
  (d/close h)
  (let [r (d/open dir)]
    (assert (= "23" (d/get r "latest")))
    (assert (= 25 (:keys (d/stats r))))
    (d/close r))
  (ec.io.files/rm-rf dir))

;; WAL chunk boundaries must be invisible. Compare every encoded byte to a
;; flat, independent reference including zero-length values and deletions.
(doseq [n [0 1 127 128 129 255 256 257 513]]
  (let [ops (mapv (fn [i]
                    (let [k (case (mod i 4)
                              0 (ec.data.bytes/pack [:u8 255 :i64 i])
                              1 (str "鍵-" i)
                              (str "key-" i))]
                      (if (zero? (mod i 3)) [:delete k nil]
                        [:put k (case (mod i 4)
                                  0 (ec.data.bytes/pack [:i64 (- i)])
                                  1 (str "é" i)
                                  2 ""
                                  (str "value-" i))]))) (range n))
        ref (ec.data.bytes/concat
              (into [(ec.data.bytes/pack [:u32 n])]
                (mapv (fn [[tag k v]]
                        (ec.data.bytes/pack [:u8 (if (= :put tag) 1 2)
                                             :u32 (ec.data.bytes/size k) :u32 (ec.data.bytes/size (or v ""))
                                             :bytes k :bytes (or v "")])) ops)))]
    (assert (zero? (ec.data.bytes/compare ref (d/edit-payload (mapv d/op-form ops)))))
    (assert (zero? (ec.data.bytes/compare ref (wal/batch-payload ops))))))

;; The same key crosses the 4096-edit insertion window. A reader of the
;; old format must see the final values in the original operation order.
(let [dir (tmp) h (d/open dir)
      ops (into (vec (repeat 4094 [:put "a" "old"]))
                [(tuple :put "b" "old") [:put "c" "old"]
                 (tuple :del "a") [:delete "b"] [:put "c" ""] [:put "a" ":ec.data.durable/tombstone"]])
      expected [["a" ":ec.data.durable/tombstone"] ["c" ""]]]
  (assert (= (count ops) (d/commit! h ops true)))
  (assert (= expected (d/range h nil nil)))
  (d/close h)
  (let [reader (old/open dir)]
    (assert (= expected (mapv vec (old/range reader nil nil))))
    (old/close reader))
  (ec.io.files/rm-rf dir))

;; The cursor outside the interval is intentionally engine-specific.
(let [a (tmp) b (tmp) x (old/open a) y (d/open b)
      batch [[:put "a" "one"] [:put "b" "two"] [:put "c" "three"] [:put "d" "four"]]]
  (try
    (old/commit! x batch)
    (d/commit! y batch)
    (old/checkpoint! x)
    (d/checkpoint! y)
    (old/commit! x [[:delete "d"] [:put "b" "new"]])
    (d/commit! y [[:delete "d"] [:put "b" "new"]])
    (assert (= :missing (old/get x "d" :missing) (d/get y "d" :missing)))
    (assert (= "new" (old/get x "b") (d/get y "b")))
    (assert (= 3 (:keys (old/stats x)) (:keys (d/stats y))))
    (doseq [reverse? [false true]]
      (assert (empty? (:entries (d/page y nil nil nil 2 reverse? 1))))
      (assert (empty? (:entries (old/page x nil nil nil 2 reverse? 1))))
      (assert (= 1 (count (:entries (d/range-page y nil nil nil 2 reverse? 1)))
                   (count (:entries (old/range-page x nil nil nil 2 reverse? 1)))))
      (let [expected (if reverse? "a" "c")]
        (assert (= expected (ec.data.bytes/to-string (:last (old/page x "a" "b" "c" 1 reverse? 64)))
                            (ec.data.bytes/to-string (:last (d/page y "a" "b" "c" 1 reverse? 64)))))))
    (assert (= "a" (ec.data.bytes/to-string (:last (old/page x "b" "0" "c" 1 false 64)))))
    (assert (= "b" (ec.data.bytes/to-string (:last (d/page y "b" "0" "c" 1 false 64)))))
    (finally (old/close x) (d/close y) (ec.io.files/rm-rf a) (ec.io.files/rm-rf b))))
