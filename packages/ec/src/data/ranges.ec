(ns ec.data.ranges
  "Immutable sorted pages in an append-only pack. A checksummed directory
   names a complete generation. The durable owner supplies WAL and lock."
  (:require [ec.data.sorted :as tree] [ec.data.range-directory :as directory]))

(def magic "ECR1")
(defn range-root? [m] (or (= m magic) (= m directory/magic)))
(def ^:private header-size 44)
(def ^:private stride 48)
(def ^:private page-size 65536)
(def ^:private max-row (+ 8 67108864))
(defn- size [b] (ec.data.bytes/size b))
(defn- part [b i n] (ec.data.bytes/part b i n))
(defn- u32 [b i] (ec.data.bytes/u32 b i))
(defn- u64 [b i] (ec.data.bytes/u64 b i))
(defn- pack [v] (ec.data.bytes/pack v))
(defn- crc [b] (ec.data.bytes/crc32 b 0))
(def ^:private padding (pack [:u64 0 :u64 0 :u32 0]))
(defn- inline-key [key]
  (let [n (min 20 (size key))]
    (ec.data.bytes/concat [(part key 0 n) (part padding 0 (- 20 n))])))
(defn- check [ok]
  (when-not ok (throw (ex-info "Invalid range snapshot" {:reason :range-corruption}))))
(defn- read-n [fd at len]
  (let [b (ec.io.fd/pread fd at len)]
    (check (= len (size b))) b))
(defn- checksum [fd len]
  (loop [pos 0 sum 0]
    (if (= pos len) sum
      (let [n (min 1048576 (- len pos))]
        (recur (+ pos n) (ec.data.bytes/crc32 (read-n fd pos n) sum))))))
(defn- path [dir generation] (str dir "/ec.pages." generation))
(defn- offset [i] (+ header-size (* i stride)))

(defn load-root [dir root]
  (let [idx (ec.io.fd/open root :read)]
    (try
      (let [h (read-n idx 0 header-size)
            format (ec.data.bytes/to-string (part h 0 4)) paged? (= format directory/magic)
            generation (u64 h 4) end (u64 h 12) blocks (u64 h 20)
            n (u64 h 28) live (u64 h 36) len (- (ec.io.fd/size idx) 4)]
        (check (and (range-root? format)
                    (<= 0 live end) (<= 0 blocks n) (pos? generation)
                    (= len (if paged? (- directory/root-size 4) (offset blocks)))
                    (= (checksum idx len) (u32 (read-n idx len 4) 0))))
        (let [fd (ec.io.fd/open (path dir generation) :read)]
          (try
            (check (<= end (ec.io.fd/size fd)))
            (let [snap {:generation generation :fd fd :idx idx :count n :blocks blocks
                        :pack-end end :live live :len (+ end len 4)
                        :decoded (atom (vec (repeat 32 nil)))}]
              (if paged? (directory/attach snap (read-n idx 0 len)) snap))
            (catch e (ec.io.fd/close fd) (throw e)))))
      (catch e (ec.io.fd/close idx) (throw e)))))

(defn- checked-descriptor [snap d]
  (let [off (u64 d 0) len (u32 d 8)]
    (check (and (<= 0 off) (<= 8 len max-row) (<= (+ off len) (:pack-end snap))
                (<= (+ 8 (u32 d 20)) len)))
    d))

(defn- descriptor [snap i]
  (check (< -1 i (:blocks snap)))
  (checked-descriptor snap
    (if (:dir-root snap) (directory/descriptor snap i) (read-n (:idx snap) (offset i) stride))))

(defn- fence [snap d]
  (let [n (u32 d 20)
        k (if (<= n 20) (part d 28 n) (read-n (:fd snap) (+ 8 (u64 d 0)) n))]
    (check (= (crc k) (u32 d 24))) k))

(defn first-key [snap i] (fence snap (descriptor snap i)))

(defn- compare-fence [snap d key]
  ;; The checksummed directory contains the first 20 bytes. Fetch a long
  ;; fence from the pack only when its prefix cannot decide the order.
  (if (<= (u32 d 20) 20)
    (ec.data.bytes/compare (fence snap d) key)
    (let [c (ec.data.bytes/compare (part d 28 20) (part key 0 (min 20 (size key))))]
      (if (zero? c) (ec.data.bytes/compare (fence snap d) key) c))))

(defn compare-first [snap i key] (compare-fence snap (descriptor snap i) key))

(defn count-below [snap key inclusive?]
  (directory/count-below snap
    (fn [d] (let [c (compare-fence snap (checked-descriptor snap d) key)] (if inclusive? (<= c 0) (neg? c))))))

(defn- decode-page [d data]
  (let [len (size data)]
    (loop [at 0 out []]
      (if (= at len)
        (do (check (= (count out) (u32 d 12))) out)
        (do
          (check (<= (+ at 8) len))
          (let [kl (u32 data at) vl (u32 data (+ at 4)) start (+ at 8 kl)]
            (check (<= (+ start vl) len))
            (recur (+ start vl) (conj out [(part data (+ at 8) kl) start vl data]))))))))

(defn rows [snap i]
  ;; Cache parsing only. Read and check the actual bytes on every access,
  ;; including scrubs. Pinned readers keep the cache of their own root.
  (let [d (descriptor snap i) len (u32 d 8) data (read-n (:fd snap) (u64 d 0) len)
        slots (:decoded snap) slot (mod i (count @slots))
        cached (nth @slots slot)]
    (check (= (crc data) (u32 d 16)))
    (if (and cached (= i (first cached))
             (zero? (ec.data.bytes/compare data (second cached))))
      (let [page (nth cached 2)]
        (check (= (count page) (u32 d 12)))
        page)
      (let [page (decode-page d data)]
        (when (and (<= len page-size) (<= (count page) 128))
          (swap! slots assoc slot [i data page]))
        page))))

(defn value [[_ start len data]] (part data start len))

(defn- flush-page! [w]
  (let [{:keys [buf bytes start count-rows end]} @w]
    (when (pos? bytes)
      (let [data (ec.data.bytes/concat buf)]
        (ec.io.fd/append (:pack @w) data)
        (vswap! w (fn [s] (-> s (assoc :buf [] :bytes 0 :start nil :count-rows 0)
                               (update :end + bytes) (update :live + bytes)
                               (update :count + count-rows) (update :blocks inc))))
        (let [d (pack [:u64 end :u32 bytes :u32 count-rows :u32 (crc data)
                       :u32 (size start) :u32 (crc start) :bytes (inline-key start)])]
          (if (:paged? @w) (directory/emit! w d) (ec.io.fd/append (:idx @w) d)))))))

(defn- emit! [w k v]
  (let [n (+ 8 (size k) (size v))]
    (check (<= n max-row))
    (when (or (>= (:count-rows @w) 128) (> (+ n (:bytes @w)) page-size)) (flush-page! w))
    (vswap! w (fn [s] (-> s (update :buf conj (pack [:u32 (size k) :u32 (size v)]) k v)
                           (assoc :start (or (:start s) k))
                           (update :bytes + n) (update :count-rows inc))))
    true))

(defn- copy! [w snap from to]
  (when (< from to)
    (flush-page! w)
    (cond
      (:dir-root snap) (directory/copy! w snap from to)
      (:paged? @w) (loop [i from]
                     (when (< i to)
                       (directory/emit! w (descriptor snap i))
                       (recur (inc i))))
      :else
      (loop [at (offset from)]
        (when (< at (offset to))
          (let [n (min 1048576 (- (offset to) at))]
            (ec.io.fd/append (:idx @w) (read-n (:idx snap) at n))
            (recur (+ at n))))))
    (vswap! w update :blocks + (- to from))))

(defn- span-end [rows i stop slots until]
  ;; Both key and end offset increase within a decoded page.
  (loop [lo i hi (min (count rows) (+ i slots))]
    (if (= lo hi) lo
      (let [mid (quot (+ lo hi) 2)
            [key offset len] (nth rows mid)]
        (if (and (<= (+ offset len) until)
                 (or (nil? stop) (neg? (ec.data.bytes/compare key stop))))
          (recur (inc mid) hi)
          (recur lo mid))))))

(defn- emit-span! [w old i stop]
  ;; Copy complete encoded rows from this one CRC-checked page. Keep
  ;; the same split points as emit!, including oversized singleton rows.
  (let [[k offset _ data :as row] (nth old i)
        start (- offset 8 (size k))
        j (span-end old i stop (- 128 (:count-rows @w)) (+ start (- page-size (:bytes @w))))]
    (if (= i j)
      (do (emit! w k (value row)) (inc i))
      (let [[_ at len] (nth old (dec j))
            n (- (+ at len) start)]
        (vswap! w (fn [s] (-> s (update :buf conj (part data start n))
                              (assoc :start (or (:start s) k))
                              (update :bytes + n) (update :count-rows + (- j i)))))
        j))))

(defn- merge-page! [w old delta stop tomb]
  (loop [i 0 cur delta]
    (let [row (when (< i (count old)) (nth old i))
          k (when cur (tree/cursor-key cur))
          in? (and cur (or (nil? stop) (neg? (ec.data.bytes/compare k stop))))
          comparison (when (and row in?) (ec.data.bytes/compare (first row) k))]
      (cond
        (and row (or (not in?) (neg? comparison)))
        (recur (emit-span! w old i (when in? k)) cur)
        in?
        (let [v (tree/cursor-val cur)]
          (when (not= v tomb) (emit! w k v))
          (recur (if (and row (zero? comparison)) (inc i) i) (tree/advance cur true)))
        :else cur))))

(defn- rewrite! [w snap delta tomb find-page]
  ;; Assign the gap before the first page to page zero. Consume a contiguous
  ;; group of mutations up to the next page's first key. Copy untouched
  ;; directory spans directly, without fetching the corresponding payloads.
  (let [n (or (:blocks snap) 0)]
    (loop [c (tree/seek delta nil true) from 0]
      (if-not c (copy! w snap from n)
        (let [i (if (zero? n) 0 (find-page snap (tree/cursor-key c)))
              _ (copy! w snap from i)
              next-key (when (< (inc i) n) (first-key snap (inc i)))
              old (if (zero? n) [] (rows snap i))
              _ (when (seq old)
                  (vswap! w update :count - (count old))
                  (vswap! w update :live - (size (nth (first old) 3))))
              tail (merge-page! w old c next-key tomb)]
          (recur tail (inc i)))))))

(defn- verify-directory! [snap]
  ;; Recheck the pinned inode before copying descriptors into a new root.
  ;; Otherwise damage since open would be covered by a fresh checksum.
  (let [idx (:idx snap) len (if (:dir-root snap) (- directory/root-size 4) (offset (:blocks snap)))]
    (check (and (= (+ len 4) (ec.io.fd/size idx))
                (= (checksum idx len) (u32 (read-n idx len 4) 0))))))

(defn stage!
  "Sync the pack and a temporary directory. Publication is the owner's job.
   A rebuild streams through visit-all into a fresh generation."
  [dir snap delta tomb find-page visit-all rebuild? paged?]
  (when (:generation snap) (verify-directory! snap))
  (let [prior (or (:generation snap) 0)
        paged? (or paged? (some? (:dir-root snap)))
        format (if paged? directory/magic magic)
        gen (if rebuild? (inc prior) prior)
        end (if rebuild? 0 (:pack-end snap))
        fd (ec.io.fd/open (path dir gen) :rw)]
    (try
      (check (>= (ec.io.fd/size fd) end))
      (ec.io.fd/truncate fd end)
      (let [idx (ec.io.fd/open (str dir "/ec.snap.tmp") :replace)
            w (volatile! {:idx idx :pack fd :paged? paged? :buffers {} :blocks 0 :end end
                          :count (if rebuild? 0 (:count snap)) :live (if rebuild? 0 (:live snap))
                          :buf [] :bytes 0 :count-rows 0})]
        (try
          (ec.io.fd/append idx (pack [:bytes format :u64 0 :u64 0 :u64 0 :u64 0 :u64 0]))
          (if rebuild? (visit-all (fn [k v] (emit! w k v)))
            (rewrite! w snap delta tomb find-page))
          (flush-page! w)
          (when paged? (ec.io.fd/append idx (directory/finish! w)))
          (ec.io.fd/sync-all fd)
          (let [s @w len (if paged? (- directory/root-size 4) (offset (:blocks s)))]
            (check (= len (ec.io.fd/size idx)))
            (ec.io.fd/write-at idx 0 (pack [:bytes format :u64 gen :u64 (:end s)
                                           :u64 (:blocks s) :u64 (:count s) :u64 (:live s)]))
            (ec.io.fd/append idx (pack [:u32 (checksum idx len)]))
            (ec.io.fd/sync-all idx)
            {:entries (:count s) :bytes (+ (:end s) len 4)
             :written (+ (- (:end s) end) len 4) :generation gen})
          (finally (ec.io.fd/close idx))))
      (finally (ec.io.fd/close fd)))))

(defn verify!
  "Check every live page, ordering, fence and count on a pinned generation."
  [snap]
  (verify-directory! snap)
  (when (:dir-root snap) (directory/verify! snap))
  (loop [i 0 last-key nil n 0 live 0]
    (if (= i (:blocks snap))
      (do (check (and (= n (:count snap)) (= live (:live snap))))
          {:entries n :live-bytes live :pages i})
      (let [page (rows snap i)
            _ (check (and (seq page) (zero? (compare-first snap i (ffirst page)))))
            high (reduce (fn [prior row]
                           (let [k (first row)]
                             (check (or (nil? prior) (neg? (ec.data.bytes/compare prior k)))) k))
                         last-key page)]
        (recur (inc i) high (+ n (count page)) (+ live (size (nth (first page) 3))))))))
