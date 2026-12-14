(ns ec.data.range-directory
  "Persistent ordinal directory for ECR2. Children precede parents in the
   immutable page pack. Only the fixed-size root lives in ec.snap.")

(def magic "ECR2")
(def root-size 84)
(def ^:private fanout 128)
(def ^:private page-stride 48)
(def ^:private link-size 32)
;; Interior nodes carry the leftmost page descriptor alongside each link.
;; This allows a key seek to descend once, with no ordinal probes.
(def ^:private link-stride (+ link-size page-stride))
(defn- check [ok]
  (when-not ok (throw (ex-info "Invalid range directory" {:reason :range-corruption}))))
(defn- size [b] (ec.data.bytes/size b))
(defn- part [b i n] (ec.data.bytes/part b i n))
(defn- u32 [b i] (ec.data.bytes/u32 b i))
(defn- u64 [b i] (ec.data.bytes/u64 b i))
(defn- crc [b] (ec.data.bytes/crc32 b 0))
(defn- pack [v] (ec.data.bytes/pack v))
(defn- stride [level] (if (zero? level) page-stride link-stride))
(defn- link [at len sum live pages]
  (pack [:u64 at :u32 len :u32 sum :u64 live :u64 pages]))
(defn- pages [ref] (u64 ref 24))
(defn- live [ref] (u64 ref 16))

;; The last field of the 32-byte link is its exclusive ordinal in the parent.
;; In isolation the same field is the number of pages under that link.
(defn- boundary [data i] (if (zero? i) 0 (u64 data (+ (* (dec i) link-stride) 24))))
(defn- child [data i]
  (let [at (* i link-stride) lo (boundary data i) hi (boundary data (inc i))]
    (check (< lo hi))
    (ec.data.bytes/concat
      [(link (u64 data at) (u32 data (+ at 8)) (u32 data (+ at 12))
             (u64 data (+ at 16)) (- hi lo))
       (part data (+ at link-size) page-stride)])))

(defn- node [snap ref level limit]
  (let [at (u64 ref 0) len (u32 ref 8) step (stride level)]
    (check (and (<= 0 at) (<= step len (* fanout step)) (zero? (mod len step))
                (<= (+ at len) limit) (<= len (live ref) (:pack-end snap))))
    (let [b (ec.io.fd/pread (:fd snap) at len) n (quot len step)]
      (check (and (= len (size b)) (= (crc b) (u32 ref 12))
                  (= (pages ref) (if (zero? level) n (boundary b n)))))
      (when (= link-stride (size ref))
        (check (zero? (ec.data.bytes/compare (part ref link-size page-stride)
                                            (part b (if (zero? level) 0 link-size) page-stride)))))
      b)))

(defn attach [snap root]
  (let [height (u32 root 44) ref (part root 48 link-size)]
    (check (and (<= height 32) (= (:blocks snap) (pages ref))
                (<= 0 (live ref) (- (:pack-end snap) (:live snap)))))
    (if (zero? (:blocks snap))
      (check (and (zero? height) (= ref (link 0 0 0 0 0))))
      (node snap ref height (:pack-end snap)))
    (assoc snap :dir-root ref :dir-height height :dir-live (live ref))))

(defn- descend [snap i window]
  (loop [ref (:dir-root snap) level (:dir-height snap) rank i limit (:pack-end snap)]
    (let [data (node snap ref level limit)]
      (check (< -1 rank (pages ref)))
      (if (zero? level)
        (do
          (when window (vreset! window [(- i rank) (+ (- i rank) (pages ref)) data]))
          (part data (* rank page-stride) page-stride))
        (let [j (loop [lo 0 hi (quot (size data) link-stride)]
                  (if (= lo hi) lo
                    (let [mid (quot (+ lo hi) 2)]
                      (if (< rank (boundary data (inc mid)))
                        (recur lo mid) (recur (inc mid) hi)))))]
          (recur (child data j) (dec level) (- rank (boundary data j)) (u64 ref 0)))))))

(defn descriptor [snap i]
  ;; A cursor pins one checked leaf. New lookups and scrubs start cold.
  (let [window (:dir-window snap) leaf (when window @window)]
    (if (and leaf (<= (first leaf) i) (< i (second leaf)))
      (part (nth leaf 2) (* (- i (first leaf)) page-stride) page-stride)
      (descend snap i window))))

(defn count-below
  "Return the number of page fences satisfying a monotone predicate."
  [snap below?]
  (loop [ref (:dir-root snap) level (:dir-height snap) base 0 limit (:pack-end snap)]
    (let [b (node snap ref level limit) step (stride level)
          skip (if (zero? level) 0 link-size)
          n (loop [lo 0 hi (quot (size b) step)]
              (if (= lo hi) lo
                (let [mid (quot (+ lo hi) 2)]
                  (if (below? (part b (+ skip (* mid step)) page-stride))
                    (recur (inc mid) hi) (recur lo mid)))))]
      ;; A seek usually reads the page it just located. Keep the checked
      ;; leaf in the cursor's own window for that descriptor lookup.
      (when (and (zero? level) (:dir-window snap))
        (vreset! (:dir-window snap) [base (+ base (pages ref)) b]))
      (if (or (zero? level) (zero? n))
        (+ base n)
        (recur (child b (dec n)) (dec level) (+ base (boundary b (dec n))) (u64 ref 0))))))

;; One bounded buffer per height. Delay a split until the next entry arrives
;; and keep half the entries on each side to handle repeated front inserts.
(defn- seal! [w level entries]
  (let [leaf? (zero? level)
        bytes (if leaf? (ec.data.bytes/concat entries)
                (loop [i 0 end 0 parts []]
                  (if (= i (count entries)) (ec.data.bytes/concat parts)
                    (let [ref (nth entries i) next-end (+ end (pages ref))]
                      (recur (inc i) next-end
                             (conj parts (part ref 0 24) (pack [:u64 next-end]) (part ref link-size page-stride)))))))
        n (if leaf? (count entries) (boundary bytes (count entries)))
        len (size bytes) at (:end @w)
        total (if leaf? len (reduce (fn [s r] (+ s (live r))) len entries))]
    (ec.io.fd/append (:pack @w) bytes)
    (vswap! w update :end + len)
    (ec.data.bytes/concat
      [(link at len (crc bytes) total n)
       (part bytes (if leaf? 0 link-size) page-stride)])))

(defn- buffer [w level] (get (:buffers @w) level []))
(defn- put-buffer! [w level v] (vswap! w assoc-in [:buffers level] v))

(defn- push! [w level entry]
  (let [entries (buffer w level)]
    (if (< (count entries) fanout)
      (put-buffer! w level (conj entries entry))
      (let [mid (quot fanout 2)]
        (push! w (inc level) (seal! w level (subvec entries 0 mid)))
        (put-buffer! w level (conj (subvec entries mid) entry))))))

(defn emit! [w descriptor] (push! w 0 descriptor))

(defn- flush-level! [w level]
  (let [entries (buffer w level)]
    (when (seq entries)
      (push! w (inc level) (seal! w level entries))
      (put-buffer! w level []))))

(defn- reuse! [w ref level]
  (dotimes [i (inc level)] (flush-level! w i))
  (push! w (inc level) ref))

(defn- copy-span! [w snap ref level limit from to]
  (if (and (zero? from) (= to (pages ref)))
    (reuse! w ref level)
    (let [b (node snap ref level limit)]
      (if (zero? level)
        (doseq [i (range from to)] (emit! w (part b (* i page-stride) page-stride)))
        (dotimes [i (quot (size b) link-stride)]
          (let [a (boundary b i) z (boundary b (inc i))]
            (when (and (< a to) (< from z))
              (copy-span! w snap (child b i) (dec level) (u64 ref 0)
                          (max 0 (- from a)) (- (min to z) a)))))))))

(defn copy! [w snap from to]
  (copy-span! w snap (:dir-root snap) (:dir-height snap) (:pack-end snap) from to))

(defn finish! [w]
  (if (zero? (:blocks @w))
    (pack [:u32 0 :bytes (link 0 0 0 0 0)])
    (loop [level 0]
      (check (<= level 33))
      (let [entries (buffer w level)]
        (if (and (pos? level) (= 1 (count entries)) (= (:blocks @w) (pages (first entries))))
          (pack [:u32 (dec level) :bytes (part (first entries) 0 link-size)])
          (do (flush-level! w level) (recur (inc level))))))))

(defn- scrub! [snap ref level limit]
  (let [b (node snap ref level limit)
        total (if (zero? level) (size b)
                (reduce (fn [sum i]
                          (+ sum (scrub! snap (child b i) (dec level) (u64 ref 0))))
                        (size b) (range (quot (size b) link-stride))))]
    (check (= total (live ref)))
    total))

(defn verify! [snap]
  (when (pos? (:blocks snap))
    (scrub! snap (:dir-root snap) (:dir-height snap) (:pack-end snap))))
