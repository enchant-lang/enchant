(ns data.sorted-batch-test
  (:require [ec.data.sorted :as s] [ec.data.sorted.batch :as b] [ec.data.durable :as d]))
(defn key-at [i] (ec.data.bytes/pack [:u32 i]))
(defn updates [n offset]
  (mapv (fn [i] [(key-at (mod (+ (* 3571 i) offset) 5003)) (+ i offset)]) (range n)))
(defn walk [t rev]
  (let [out (volatile! (transient []))]
    (s/visit t nil nil rev (fn [k v] (vswap! out conj! [k v]) true))
    (persistent! @out)))
(loop [one s/empty-tree many s/empty-tree
       todo [(updates 4200 0) (updates 73 89) (updates 400 397) (updates 31 11)]]
  (when (seq todo)
    (let [edits (first todo)
          left (reduce (fn [tree [k v]] (s/put tree k v)) one edits)
          right (b/put-batch many edits)]
      (assert (= (walk left false) (walk right false)))
      (assert (= (walk left true) (walk right true)))
      (assert (= (walk one false) (walk many false)))
      (recur left right (rest todo)))))
;; Keys equal to a separator belong to its right child, even when
;; deletion has since emptied that child. Test duplicate updates from
;; lists (WAL replay) and vectors (live writes) across the cutoff.
(let [key-of (fn [i] (ec.data.bytes/pack [:u8 (quot i 256) :u8 (mod i 256)]))
      initial (b/put-batch s/empty-tree (mapv (fn [i] [(key-of i) i]) (range 512)))
      base (reduce (fn [t i] (s/del t (key-of i))) initial (range 128 192))
      changes (mapv (fn [i] [(key-of (mod (* 53 i) 601)) (- i)]) (range 640))]
  (assert (nil? (s/lookup base (key-of 128))))
  (doseq [n [255 256 640]]
    (let [edits (conj (subvec changes 0 (- n 3)) [(key-of 128) :first]
                      [(key-of 192) false] [(key-of 128) :last])
          reference (reduce (fn [t [k v]] (s/put t k v)) base edits)
          actual (b/put-batch base edits)]
      (assert (= actual (b/put-batch base (reverse (reverse edits)))))
      (assert (= :last (s/lookup actual (key-of 128))))
      (assert (= false (s/lookup actual (key-of 192))))
      (assert (= (walk reference false) (walk actual false)))
      (assert (= (walk reference true) (walk actual true)))
      (assert (nil? (s/lookup base (key-of 128)))))))

(def dir (str (ec.sys/tmp-dir) "/sorted-test-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(try
  (let [h (d/open dir)
        writes (mapv (fn [i] [:put (str (mod i 129)) (str i)]) (range 4100))
        edits (into writes [[:delete "7"] [:put (ec.data.bytes/part "7" 0 1) "last"]
                            [:delete "3"]])]
    (try
      (assert (= (count edits) (d/commit! h edits)))
      (assert (= "last" (d/get h "7")))
      (assert (= 128 (count (d/range h nil nil))))
      (finally (d/close h))))
  (let [h (d/open dir)]
    (try
      (assert (= "last" (d/get h "7")))
      (assert (nil? (d/get h "3")))
      (assert (= "4099" (d/get h (str (mod 4099 129)))))
      (assert (= 128 (count (d/range h nil nil))))
      (finally (d/close h))))
  (finally (ec.io.files/rm-rf dir)))

;; The final edit before a flush and the first after it can touch the
;; same key. Compare *all* keys with the live tree after each restart.
(doseq [n [4095 4096 4097 8192 8193]]
  (try
    (let [ops (mapv (fn [i]
                      (let [key (str (mod (quot i 3) 131))]
                        (if (zero? (mod i 5)) [:delete key] [:put key (str i)])))
                    (range n))
          h (d/open dir)
          expected (try
                     (d/commit! h ops)
                     (vec (d/range h nil nil))
                     (finally (d/close h)))
          reopened (d/open dir)]
      (try
        (assert (= expected (vec (d/range reopened nil nil))))
        (finally (d/close reopened))))
    (finally (ec.io.files/rm-rf dir))))

;; Capped count must not advance into the next leaf at an exact limit.
(let [tree (b/put-batch s/empty-tree (mapv (fn [i] [(key-at i) i]) (range 256)))
      cursor (s/seek tree nil true)
      first-size (count (:ks (peek (:ns cursor))))
      unexpected (fn [& _] (throw (ex-info "read beyond cap" {})))]
  (with-redefs [s/advance unexpected]
    (assert (= first-size (b/count-through cursor nil first-size :deleted)))))

;; Snapshot rows shadowed by writes and tombstones, then a long delta
;; suffix. Check both bounds and exact limits before and after checkpoint.
(let [path (str dir "-counts")
      h (d/open path {:layout :paged-ranges})
      key-of (fn [i] (str "k" (+ 1000 i)))
      write (fn [i] [:put (key-of i) (str i)])
      gone? (fn [i] (or (zero? (mod i 5)) (<= 64 i 140)))
      check (fn []
              (doseq [[lo hi] [[0 0] [0 311] [7 63] [37 285] [65 125] [141 299] [300 2] [nil nil] [24 nil]]
                      cap [0 1 16 64 128 500]]
                (let [n (count (remove gone? (range (or lo 0) (inc (or hi 311)))))]
                  (assert (= {:count (min n cap) :capped (>= n cap)}
                             (d/count-keys h (when lo (key-of lo)) (when hi (key-of hi)) cap))))))]
  (try
    (d/commit! h (mapv write (range 40)))
    (d/checkpoint! h)
    (d/commit! h (mapv (fn [i] (if (gone? i) [:delete (key-of i)] (write i))) (range 10 312)))
    (d/delete! h (key-of 0))
    (d/delete! h (key-of 5))
    (check)
    (d/checkpoint! h)
    (check)
    (finally (d/close h) (ec.io.files/rm-rf path))))
