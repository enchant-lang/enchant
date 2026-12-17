(ns datom.store.segments
  "Milestone 21A: Segmented Immutable Sorted Runs, Per-Block Checksums,
   Retention-Aware Incremental Compaction, and Cold-Block Scrubbing.

   Eliminates full-snapshot rewrite stalls for large working sets:
     - Writes immutable leveled `.seg` files (`L0 -> L1 -> L2`) divided into
       individually SHA-256 checksummed blocks with `[min-key, max-key]` indexes.
     - Publishes an atomic temp+rename SHA-256 `MANIFEST` decoded via `safe-edn`.
     - `compact-level!` merges ONLY overlapping segments into the next level
       without touching unrelated cold runs.
     - Integrates `datom.store.retention/safe-reclaim-tx` so retired segments
       pinned by active readers or replay subscribers are never unlinked early.
     - `scrub!` verifies every cold block on disk (catching 1-byte bitrot fail-
       closed) and `repair-segment!` restores a bad segment from a verified peer."
  (:require [datom.codec.safe-edn :as safe-edn]
            [datom.store.retention :as ret]))

(defn- sha256-str [s]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 s) :lower))

(defn- atomic-write-edn! [path data]
  (let [body (safe-edn/encode data {:max-depth 64})
        dig (sha256-str body)
        env (safe-edn/encode {:magic "ECSEG/1" :sha256 dig :body body} {:max-depth 16})
        tmp (str path ".tmp." (ec.sys/unique-id))]
    (ec.io.files/write tmp env)
    (ec.io.files/rename tmp path)
    {:sha256 dig :bytes (ec.data.bytes/size env)}))

(defn- read-verified-edn [path]
  (let [raw (ec.io.files/read path)
        env (safe-edn/decode raw {:max-bytes 67108864 :max-depth 16})]
    (when-not (and (map? env) (= "ECSEG/1" (:magic env)) (string? (:body env)) (string? (:sha256 env)))
      (throw (ex-info "Invalid segment/manifest envelope" {:kind :corrupt-envelope :path path})))
    (let [actual (sha256-str (:body env))]
      (when-not (ec.io.crypto/ct-eq actual (:sha256 env))
        (throw (ex-info "Checksum mismatch reading segment/manifest"
                        {:kind :checksum-mismatch :path path :expected (:sha256 env) :actual actual})))
      (safe-edn/decode (:body env) {:max-bytes 67108864 :max-depth 64}))))

(defn- manifest-path [dir] (str dir "/MANIFEST"))
(defn- seg-path [dir seg-id] (str dir "/seg-" seg-id ".seg"))

(defn open
  "Open or initialize a segmented immutable run store in `dir`."
  ([dir] (open dir {}))
  ([dir opts]
   (ec.io.files/mkdir-p dir)
   (let [mpath (manifest-path dir)
         manifest (if (ec.io.files/exists? mpath)
                    (read-verified-edn mpath)
                    (let [init {:version 1
                                :next-id 1
                                :block-size (or (:block-size opts) 64)
                                :levels {0 [] 1 [] 2 []}
                                :retired []}]
                      (atomic-write-edn! mpath init)
                      init))]
     {:dir dir :manifest (atom manifest)})))

(defn- build-blocks [sorted-entries block-size]
  (vec (map-indexed
         (fn [i chunk]
           (let [rows (vec chunk)
                 body (safe-edn/encode rows {:max-depth 32})]
             {:idx i
              :min-key (first (first rows))
              :max-key (first (peek rows))
              :count (count rows)
              :sha256 (sha256-str body)
              :body body}))
         (partition-all block-size sorted-entries))))

(defn write-segment!
  "Write an immutable sorted segment to level `level` (default 0) from `kv-map`
   (or vector of `[k v]`) with associated `tx-id` (for retention tracking)."
  ([store kv-entries tx-id] (write-segment! store kv-entries tx-id 0))
  ([store kv-entries tx-id level]
   (let [m @(:manifest store)
         sorted (vec (sort-by first kv-entries))]
     (when (empty? sorted)
       (throw (ex-info "Cannot write empty segment" {:kind :empty-segment})))
     (let [seg-id (:next-id m)
           blocks (build-blocks sorted (:block-size m))
           seg-doc {:id seg-id
                    :level level
                    :min-key (first (first sorted))
                    :max-key (first (peek sorted))
                    :min-tx tx-id
                    :max-tx tx-id
                    :entry-count (count sorted)
                    :block-count (count blocks)
                    :blocks blocks}
           spath (seg-path (:dir store) seg-id)
           wr (atomic-write-edn! spath seg-doc)
           meta {:id seg-id
                 :level level
                 :min-key (:min-key seg-doc)
                 :max-key (:max-key seg-doc)
                 :min-tx tx-id
                 :max-tx tx-id
                 :entry-count (:entry-count seg-doc)
                 :block-count (:block-count seg-doc)
                 :sha256 (:sha256 wr)
                 :bytes (:bytes wr)}
           m2 (-> m
                  (assoc :next-id (inc seg-id))
                  (update-in [:levels level] (fnil conj []) meta))]
       (atomic-write-edn! (manifest-path (:dir store)) m2)
       (reset! (:manifest store) m2)
       meta))))

(defn- decode-verified-block [block seg-id]
  (let [actual (sha256-str (:body block))]
    (when-not (ec.io.crypto/ct-eq actual (:sha256 block))
      (throw (ex-info (str "Block checksum mismatch in segment " seg-id " block " (:idx block))
                      {:kind :block-corrupted :seg-id seg-id :block-idx (:idx block)})))
    (safe-edn/decode (:body block) {:max-bytes 16777216 :max-depth 32})))

(defn- lookup-in-segment [dir meta k]
  (when (and (<= (compare (:min-key meta) k) 0)
             (>= (compare (:max-key meta) k) 0))
    (let [seg (read-verified-edn (seg-path dir (:id meta)))]
      (loop [bs (:blocks seg)]
        (when (seq bs)
          (let [b (first bs)]
            (if (and (<= (compare (:min-key b) k) 0)
                     (>= (compare (:max-key b) k) 0))
              (let [rows (decode-verified-block b (:id meta))
                    hit (first (filter #(= k (first %)) rows))]
                (if hit [:found (second hit)] (recur (rest bs))))
              (recur (rest bs)))))))))

(defn get-key
  "Point lookup of `k` across levels `L0 -> L1 -> L2` (newest segment wins).
   Verifies every touched block's SHA-256 before returning."
  [store k]
  (let [m @(:manifest store)
        dir (:dir store)]
    (loop [lvls [0 1 2]]
      (when (seq lvls)
        (let [segs (reverse (get-in m [:levels (first lvls)] []))]
          (let [res (loop [ss segs]
                      (when (seq ss)
                        (or (lookup-in-segment dir (first ss) k)
                            (recur (rest ss)))))]
            (if res
              (let [v (second res)]
                (when (not= v :datom.seg/tombstone) v))
              (recur (rest lvls)))))))))

(defn range-scan
  "Sorted range scan `[lo, hi]` (inclusive; nil means unbounded) across all
   levels, resolving duplicates in favor of newest segment/level."
  [store lo hi]
  (let [m @(:manifest store)
        dir (:dir store)
        ;; Collect oldest-to-newest so newer levels/segments overwrite older keys
        ordered-segs (concat (get-in m [:levels 2] [])
                             (get-in m [:levels 1] [])
                             (get-in m [:levels 0] []))
        merged
        (reduce
          (fn [acc meta]
            (if (and (or (nil? lo) (>= (compare (:max-key meta) lo) 0))
                     (or (nil? hi) (<= (compare (:min-key meta) hi) 0)))
              (let [seg (read-verified-edn (seg-path dir (:id meta)))]
                (reduce
                  (fn [a2 b]
                    (if (and (or (nil? lo) (>= (compare (:max-key b) lo) 0))
                             (or (nil? hi) (<= (compare (:min-key b) hi) 0)))
                      (let [rows (decode-verified-block b (:id meta))]
                        (reduce (fn [a3 [k v]]
                                  (if (and (or (nil? lo) (>= (compare k lo) 0))
                                           (or (nil? hi) (<= (compare k hi) 0)))
                                    (if (= v :datom.seg/tombstone)
                                      (dissoc a3 k)
                                      (assoc a3 k v))
                                    a3))
                                a2 rows))
                      a2))
                  acc (:blocks seg)))
              acc))
          {}
          ordered-segs)]
    (vec (sort-by first merged))))

(defn- overlaps? [a b]
  (and (<= (compare (:min-key a) (:max-key b)) 0)
       (<= (compare (:min-key b) (:max-key a)) 0)))

(defn compact-level!
  "Incrementally compact `from-level` into `to-level` by merging ONLY segments
   in `to-level` whose key range overlaps `from-level` — leaving non-overlapping
   cold segments untouched! Moves replaced segments into `:retired` (respecting
   `retention-tracker` pins before unlinking files)."
  [store from-level to-level]
  (let [m @(:manifest store)
        dir (:dir store)
        src-segs (get-in m [:levels from-level] [])]
    (if (empty? src-segs)
      {:compacted 0 :untouched (count (get-in m [:levels to-level] []))}
      (let [dst-segs (get-in m [:levels to-level] [])
            overlapping (filterv (fn [d] (some #(overlaps? % d) src-segs)) dst-segs)
            untouched (filterv (fn [d] (not (some #(overlaps? % d) src-segs))) dst-segs)
            ;; Merge oldest (overlapping dst) then src (oldest-to-newest)
            all-to-merge (concat overlapping src-segs)
            merged-map
            (reduce
              (fn [acc meta]
                (let [seg (read-verified-edn (seg-path dir (:id meta)))]
                  (reduce
                    (fn [a2 b]
                      (reduce (fn [a3 [k v]] (assoc a3 k v))
                              a2 (decode-verified-block b (:id meta))))
                    acc (:blocks seg))))
              {}
              all-to-merge)
            ;; Drop tombstones only at bottom level (level 2)
            cleaned (if (= 2 to-level)
                      (reduce-kv (fn [acc k v] (if (= v :datom.seg/tombstone) acc (assoc acc k v))) {} merged-map)
                      merged-map)
            sorted (vec (sort-by first cleaned))
            min-tx (apply min (map :min-tx all-to-merge))
            max-tx (apply max (map :max-tx all-to-merge))
            seg-id (:next-id m)
            blocks (if (seq sorted) (build-blocks sorted (:block-size m)) [])
            new-meta (when (seq sorted)
                       (let [seg-doc {:id seg-id :level to-level
                                      :min-key (first (first sorted)) :max-key (first (peek sorted))
                                      :min-tx min-tx :max-tx max-tx
                                      :entry-count (count sorted) :block-count (count blocks)
                                      :blocks blocks}
                             wr (atomic-write-edn! (seg-path dir seg-id) seg-doc)]
                         {:id seg-id :level to-level
                          :min-key (:min-key seg-doc) :max-key (:max-key seg-doc)
                          :min-tx min-tx :max-tx max-tx
                          :entry-count (:entry-count seg-doc) :block-count (:block-count seg-doc)
                          :sha256 (:sha256 wr) :bytes (:bytes wr)}))
            retired2 (into (vec (:retired m)) all-to-merge)
            m2 (-> m
                   (assoc :next-id (if new-meta (inc seg-id) seg-id))
                   (assoc-in [:levels from-level] [])
                   (assoc-in [:levels to-level] (if new-meta (conj untouched new-meta) untouched))
                   (assoc :retired retired2))]
        (atomic-write-edn! (manifest-path dir) m2)
        (reset! (:manifest store) m2)
        {:compacted (count all-to-merge)
         :untouched (count untouched)
         :new-segment (:id new-meta)
         :retired-pending (count retired2)}))))

(defn reclaim-retired!
  "Unlink retired segment files whose `:max-tx` is strictly below the retention
   tracker's `safe-reclaim-tx`. Pinned segments stay on disk until readers and
   replay subscribers advance!"
  [store retention-state]
  (let [safe-tx (ret/safe-reclaim-tx retention-state)
        m @(:manifest store)
        dir (:dir store)
        [kept removed]
        (reduce (fn [[kp rm] seg]
                  (if (< (:max-tx seg) safe-tx)
                    (do (try (ec.io.files/rm (seg-path dir (:id seg))) (catch _ nil))
                        [kp (conj rm (:id seg))])
                    [(conj kp seg) rm]))
                [[] []]
                (:retired m))]
    (when (seq removed)
      (let [m2 (assoc m :retired kept)]
        (atomic-write-edn! (manifest-path dir) m2)
        (reset! (:manifest store) m2)))
    {:safe-reclaim-tx safe-tx
     :reclaimed removed
     :still-pinned (mapv :id kept)}))

(defn scrub!
  "Background cold-block integrity scrubber: re-verifies every live segment
   envelope SHA-256 AND every individual block SHA-256 on disk. Returns
   `{:ok? bool :segments-checked n :blocks-checked m :corrupted [...]}`."
  [store]
  (let [m @(:manifest store)
        dir (:dir store)
        live-segs (vec (mapcat #(get-in m [:levels %] []) [0 1 2]))]
    (reduce
      (fn [acc meta]
        (let [spath (seg-path dir (:id meta))]
          (try
            (let [raw (ec.io.files/read spath)
                  env (safe-edn/decode raw {:max-bytes 67108864 :max-depth 16})
                  actual (sha256-str (:body env))]
              (if-not (and (ec.io.crypto/ct-eq actual (:sha256 env))
                           (ec.io.crypto/ct-eq actual (:sha256 meta)))
                (-> acc
                    (assoc :ok? false)
                    (update :segments-checked inc)
                    (update :corrupted conj {:seg-id (:id meta) :reason :segment-checksum-mismatch}))
                (let [seg (safe-edn/decode (:body env) {:max-bytes 67108864 :max-depth 64})
                      bad-blocks (keep (fn [b]
                                         (when-not (ec.io.crypto/ct-eq (sha256-str (:body b)) (:sha256 b))
                                           {:seg-id (:id meta) :block-idx (:idx b) :reason :block-checksum-mismatch}))
                                       (:blocks seg))]
                  (-> acc
                      (update :segments-checked inc)
                      (update :blocks-checked + (count (:blocks seg)))
                      (cond-> (seq bad-blocks)
                        (-> (assoc :ok? false) (update :corrupted into bad-blocks)))))))
            (catch e
              (-> acc
                  (assoc :ok? false)
                  (update :segments-checked inc)
                  (update :corrupted conj {:seg-id (:id meta) :reason :read-error :error (ex-message e)}))))))
      {:ok? true :segments-checked 0 :blocks-checked 0 :corrupted []}
      live-segs)))

(defn repair-segment!
  "Repair corrupted segment `seg-id` by installing `peer-raw-bytes` ONLY if its
   envelope SHA-256 matches the trusted manifest digest!"
  [store seg-id peer-raw-bytes]
  (let [m @(:manifest store)
        live-segs (mapcat #(get-in m [:levels %] []) [0 1 2])
        meta (first (filter #(= seg-id (:id %)) live-segs))]
    (when (nil? meta)
      (throw (ex-info (str "Unknown live segment: " seg-id) {:kind :unknown-segment :seg-id seg-id})))
    (let [env (safe-edn/decode peer-raw-bytes {:max-bytes 67108864 :max-depth 16})
          actual (sha256-str (:body env))]
      (when-not (and (ec.io.crypto/ct-eq actual (:sha256 env))
                     (ec.io.crypto/ct-eq actual (:sha256 meta)))
        (throw (ex-info "Refusing segment repair: peer copy failed manifest SHA-256 check"
                        {:kind :repair-digest-mismatch :seg-id seg-id})))
      (let [spath (seg-path (:dir store) seg-id)
            tmp (str spath ".repair." (ec.sys/unique-id))]
        (ec.io.files/write tmp peer-raw-bytes)
        (ec.io.files/rename tmp spath)
        {:repaired seg-id :sha256 actual}))))
