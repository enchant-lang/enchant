(ns vc.internal.git.objects
  "Native pure-Enchant Git object store reader & writer.
   Supports loose objects (.git/objects/xx/yyyy...) AND packfile v2 + .idx v2
   (including OFS_DELTA and REF_DELTA reconstruction) with zero shelling out to git."
  (:require [clojure.string :as str]
            [vc.internal.sha1 :as sha1]
            [vc.store :as native-store]))

;; ── Binary helpers ──────────────────────────────────────────────────────────

(defn- read-u32-be [buf off]
  (let [b0 (ec.data.bytes/at buf off)
        b1 (ec.data.bytes/at buf (+ off 1))
        b2 (ec.data.bytes/at buf (+ off 2))
        b3 (ec.data.bytes/at buf (+ off 3))]
    (+ (bit-shift-left b0 24)
       (bit-shift-left b1 16)
       (bit-shift-left b2 8)
       b3)))

(defn- read-u64-be [buf off]
  (+ (bit-shift-left (read-u32-be buf off) 32)
     (read-u32-be buf (+ off 4))))

(defn- bytes-compare
  "Lexicographic unsigned byte comparison of `buf[off..off+len]` vs `target` (length `len`)."
  [buf off target len]
  (loop [i 0]
    (if (= i len)
      0
      (let [a (ec.data.bytes/at buf (+ off i))
            b (ec.data.bytes/at target i)]
        (cond
          (< a b) -1
          (> a b) 1
          :else (recur (inc i)))))))

(defn- find-byte
  "Find first index >= `start` where `buf[i] == target`, or nil."
  [buf target start]
  (let [n (ec.data.bytes/size buf)]
    (loop [i start]
      (cond
        (>= i n) nil
        (= (ec.data.bytes/at buf i) target) i
        :else (recur (inc i))))))

;; ── Store handle ────────────────────────────────────────────────────────────

(defn open-store
  "Create a cached Git object store handle for `git-dir` (e.g. \"/repo/.git\")."
  [git-dir]
  {:git-dir git-dir
   :packs (atom nil)
   :cache (atom {})})

(defn invalidate-packs! [store]
  (reset! (:packs store) nil))

;; ── Loose object read & write ───────────────────────────────────────────────

(defn- loose-path [git-dir oid]
  (str git-dir "/objects/" (subs oid 0 2) "/" (subs oid 2)))

(defn- parse-raw-object [raw]
  (let [nul (find-byte raw 0 0)]
    (when (nil? nul)
      (throw (ex-info "Malformed Git object: missing NUL header separator" {})))
    (let [hdr (ec.data.bytes/to-string (ec.data.bytes/part raw 0 nul))
          sp (str/index-of hdr " ")
          type-str (subs hdr 0 sp)
          body (ec.data.bytes/part raw (inc nul) (- (ec.data.bytes/size raw) (inc nul)))]
      {:type (keyword type-str)
       :size (ec.data.bytes/size body)
       :data body})))

(defn- read-bytes-safe [p]
  (when (ec.io.files/file? p)
    (try (ec.io.files/read p) (catch _ nil))))

(defn read-loose [store oid]
  (when-let [raw (read-bytes-safe (loose-path (:git-dir store) oid))]
    (parse-raw-object (ec.data.bytes/zlib-uncompress raw))))

(defn write-object!
  "Write a Git object (`type-kw` in #{:blob :tree :commit :tag}, `payload` bytes/string)
   into `.git/objects/xx/yyyy...` and return its 40-char lowercase SHA-1 hex OID."
  [store type-kw payload]
  (let [type-str (name type-kw)
        header (str type-str " " (ec.data.bytes/size payload) "\u0000")
        raw (ec.data.bytes/concat [header payload])
        oid (sha1/sha1-hex raw)
        p (loose-path (:git-dir store) oid)]
    (when-not (ec.io.files/file? p)
      (let [dir (str (:git-dir store) "/objects/" (subs oid 0 2))
            tmp (str p ".tmp." (ec.sys/pid) "." (ec.sys/unique-id))
            compressed (ec.data.bytes/zlib-compress raw)]
        (ec.io.files/mkdir-p dir)
        (ec.io.files/write tmp compressed)
        (ec.io.files/rename tmp p)))
    (swap! (:cache store) assoc oid {:type type-kw :size (ec.data.bytes/size payload) :data payload})
    oid))

;; ── Packfile v2 + .idx v2 reader ────────────────────────────────────────────

(defn- parse-idx-v2
  "Load ONLY the compact `.idx` v2 file upfront (KB, not MB). The `.pack` file and
   sorted offset table are loaded lazily only if a lookup actually hits this pack."
  [idx-path pack-path]
  (when-let [idx (read-bytes-safe idx-path)]
    (when (>= (ec.data.bytes/size idx) 1032)
      (let [magic (read-u32-be idx 0)
            ver (read-u32-be idx 4)]
        (when (and (= magic 4285812579) (= ver 2)) ;; 0xff744f63 == \xfftOc
          (let [fanout (loop [i 0 acc []]
                         (if (< i 256)
                           (recur (inc i) (conj acc (read-u32-be idx (+ 8 (* i 4)))))
                           acc))
                n (nth fanout 255)
                names-off 1032
                crc-off (+ names-off (* n 20))
                off32-off (+ crc-off (* n 4))
                off64-off (+ off32-off (* n 4))]
            {:idx idx
             :pack-path pack-path
             :pack-atom (atom nil)
             :next-off-atom (atom nil)
             :fanout fanout
             :count n
             :names-off names-off
             :off32-off off32-off
             :off64-off off64-off}))))))

(defn- idx-offset-at [p i]
  (let [idx (:idx p)
        raw-off (read-u32-be idx (+ (:off32-off p) (* i 4)))]
    (if (pos? (bit-and raw-off 2147483648))
      (let [idx64 (bit-and raw-off 2147483647)]
        (read-u64-be idx (+ (:off64-off p) (* idx64 8))))
      raw-off)))

(defn- ensure-pack-data! [p]
  (or @(:pack-atom p)
      (let [pack (read-bytes-safe (:pack-path p))]
        (reset! (:pack-atom p) pack)
        pack)))

(defn- ensure-next-off! [p pack]
  (or @(:next-off-atom p)
      (let [n (:count p)
            offs (loop [i 0 acc []]
                   (if (< i n)
                     (recur (inc i) (conj acc (idx-offset-at p i)))
                     acc))
            sorted-offs (vec (sort offs))
            pack-end (- (ec.data.bytes/size pack) 20)
            m (loop [i 0 acc {}]
                (if (< i n)
                  (let [cur (nth sorted-offs i)
                        nxt (if (< (inc i) n) (nth sorted-offs (inc i)) pack-end)]
                    (recur (inc i) (assoc acc cur nxt)))
                  acc))]
        (reset! (:next-off-atom p) m)
        m)))

(defn- load-packs [store]
  (let [cached @(:packs store)]
    (if (some? cached)
      cached
      (let [pack-dir (str (:git-dir store) "/objects/pack")
            entries (if (ec.io.files/dir? pack-dir)
                      (try (ec.io.files/ls pack-dir) (catch _ []))
                      [])
            packs (reduce
                    (fn [acc fname]
                      (if (str/ends-with? fname ".idx")
                        (let [base (subs fname 0 (- (count fname) 4))
                              idx-p (str pack-dir "/" fname)
                              pack-p (str pack-dir "/" base ".pack")
                              parsed (when (ec.io.files/file? pack-p)
                                       (parse-idx-v2 idx-p pack-p))]
                          (if parsed (conj acc parsed) acc))
                        acc))
                    []
                    entries)]
        (reset! (:packs store) packs)
        packs))))

(defn- idx-find-offset
  "Binary-search `.idx` v2 for 20-byte `oid-bytes`, returning pack byte offset or nil."
  [p oid-bytes]
  (let [b0 (ec.data.bytes/at oid-bytes 0)
        lo (if (zero? b0) 0 (nth (:fanout p) (dec b0)))
        hi (dec (nth (:fanout p) b0))
        idx (:idx p)
        names-off (:names-off p)]
    (loop [l lo r hi]
      (if (> l r)
        nil
        (let [mid (quot (+ l r) 2)
              cmp (bytes-compare idx (+ names-off (* mid 20)) oid-bytes 20)]
          (cond
            (zero? cmp) (idx-offset-at p mid)
            (< cmp 0) (recur (inc mid) r)
            :else (recur l (dec mid))))))))

(defn- read-delta-varint [delta pos]
  (loop [p pos shift 0 val 0]
    (let [b (ec.data.bytes/at delta p)
          nv (bit-or val (bit-shift-left (bit-and b 127) shift))]
      (if (pos? (bit-and b 128))
        (recur (inc p) (+ shift 7) nv)
        [nv (inc p)]))))

(defn- apply-delta
  "Apply a Git binary delta (`delta`) onto `base` bytes, returning target bytes."
  [base delta]
  (let [[_src-len p1] (read-delta-varint delta 0)
        [_dst-len p2] (read-delta-varint delta p1)
        dlen (ec.data.bytes/size delta)]
    (loop [p p2 chunks []]
      (if (>= p dlen)
        (ec.data.bytes/concat chunks)
        (let [cmd (ec.data.bytes/at delta p)]
          (cond
            ;; Copy from base
            (pos? (bit-and cmd 128))
            (let [p (inc p)
                  [cp0 p] (if (pos? (bit-and cmd 1))  [(ec.data.bytes/at delta p) (inc p)] [0 p])
                  [cp1 p] (if (pos? (bit-and cmd 2))  [(ec.data.bytes/at delta p) (inc p)] [0 p])
                  [cp2 p] (if (pos? (bit-and cmd 4))  [(ec.data.bytes/at delta p) (inc p)] [0 p])
                  [cp3 p] (if (pos? (bit-and cmd 8))  [(ec.data.bytes/at delta p) (inc p)] [0 p])
                  [sz0 p] (if (pos? (bit-and cmd 16)) [(ec.data.bytes/at delta p) (inc p)] [0 p])
                  [sz1 p] (if (pos? (bit-and cmd 32)) [(ec.data.bytes/at delta p) (inc p)] [0 p])
                  [sz2 p] (if (pos? (bit-and cmd 64)) [(ec.data.bytes/at delta p) (inc p)] [0 p])
                  cp-off (bit-or cp0 (bit-shift-left cp1 8) (bit-shift-left cp2 16) (bit-shift-left cp3 24))
                  raw-sz (bit-or sz0 (bit-shift-left sz1 8) (bit-shift-left sz2 16))
                  cp-sz (if (zero? raw-sz) 65536 raw-sz)]
              (recur p (conj chunks (ec.data.bytes/part base cp-off cp-sz))))

            ;; Insert literal bytes from delta
            (pos? cmd)
            (recur (+ p 1 cmd) (conj chunks (ec.data.bytes/part delta (inc p) cmd)))

            :else
            (throw (ex-info "Invalid Git delta opcode 0" {:pos p}))))))))

(declare read-object)

(defn- read-pack-entry [store p off]
  (let [pack (ensure-pack-data! p)
        next-off (get (ensure-next-off! p pack) off)
        b0 (ec.data.bytes/at pack off)
        otype (bit-and 7 (bit-shift-right b0 4))
        [_size pos] (loop [pos (inc off) shift 4 sz (bit-and b0 15) more? (pos? (bit-and b0 128))]
                      (if-not more?
                        [sz pos]
                        (let [b (ec.data.bytes/at pack pos)]
                          (recur (inc pos) (+ shift 7)
                                 (bit-or sz (bit-shift-left (bit-and b 127) shift))
                                 (pos? (bit-and b 128))))))]
    (cond
      ;; Direct object: commit(1), tree(2), blob(3), tag(4)
      (contains? #{1 2 3 4} otype)
      (let [type-kw (case otype 1 :commit 2 :tree 3 :blob 4 :tag)
            zslice (ec.data.bytes/part pack pos (- next-off pos))
            data (ec.data.bytes/zlib-uncompress zslice)]
        {:type type-kw :size (ec.data.bytes/size data) :data data})

      ;; OFS_DELTA (6)
      (= otype 6)
      (let [[neg-off pos2]
            (loop [b (ec.data.bytes/at pack pos) acc (bit-and (ec.data.bytes/at pack pos) 127) cur (inc pos)]
              (if (pos? (bit-and b 128))
                (let [nb (ec.data.bytes/at pack cur)]
                  (recur nb (+ (bit-shift-left (inc acc) 7) (bit-and nb 127)) (inc cur)))
                [acc cur]))
            zslice (ec.data.bytes/part pack pos2 (- next-off pos2))
            delta (ec.data.bytes/zlib-uncompress zslice)
            base-obj (read-pack-entry store p (- off neg-off))
            res (apply-delta (:data base-obj) delta)]
        {:type (:type base-obj) :size (ec.data.bytes/size res) :data res})

      ;; REF_DELTA (7)
      (= otype 7)
      (let [base-oid (ec.io.crypto/hex-encode (ec.data.bytes/part pack pos 20))
            pos2 (+ pos 20)
            zslice (ec.data.bytes/part pack pos2 (- next-off pos2))
            delta (ec.data.bytes/zlib-uncompress zslice)
            base-obj (read-object store base-oid)
            res (apply-delta (:data base-obj) delta)]
        {:type (:type base-obj) :size (ec.data.bytes/size res) :data res})

      :else
      (throw (ex-info "Unsupported Git pack object type" {:otype otype :offset off})))))

(defn read-object
  "Read any Git object by 40-char hex `oid` (cached -> loose -> packfile v2).
   Returns `{:type :blob|:tree|:commit|:tag :size n :data <bytes>}` or nil."
  [store oid]
  (when (and (string? oid) (= 40 (count oid)))
    (if-let [hit (get @(:cache store) oid)]
      hit
      (let [obj (or (read-loose store oid)
                    (let [oid-bytes (ec.data.bytes/hex-decode oid)
                          packs (load-packs store)]
                      (loop [ps packs]
                        (when (seq ps)
                          (let [p (first ps)]
                            (if-let [off (idx-find-offset p oid-bytes)]
                              (read-pack-entry store p off)
                              (recur (rest ps))))))))]
        (when obj
          (swap! (:cache store) assoc oid obj))
        obj))))

(defn object-exists? [store oid]
  (some? (read-object store oid)))

;; ── Blob helpers ────────────────────────────────────────────────────────────

(defn write-blob! [store data]
  (write-object! store :blob data))

(defn read-blob [store oid]
  (when-let [o (read-object store oid)]
    (when (= :blob (:type o)) (:data o))))

(defn read-blob-string [store oid]
  (when-let [b (read-blob store oid)]
    (ec.data.bytes/to-string b)))

;; ── Tree parser, serializer, walker & builder ───────────────────────────────

(defn parse-tree
  "Parse raw Git tree bytes into a vector of `{:mode str :name str :oid hex :type :tree|:blob}`."
  [data]
  (let [n (ec.data.bytes/size data)]
    (loop [pos 0 acc []]
      (if (>= pos n)
        acc
        (let [sp (find-byte data 32 pos)
              nul (find-byte data 0 (inc sp))
              mode (ec.data.bytes/to-string (ec.data.bytes/part data pos (- sp pos)))
              nm (ec.data.bytes/to-string (ec.data.bytes/part data (inc sp) (- nul (inc sp))))
              oid (ec.io.crypto/hex-encode (ec.data.bytes/part data (inc nul) 20))
              kind (if (= mode "40000") :tree :blob)]
          (recur (+ nul 21) (conj acc {:mode mode :name nm :oid oid :type kind})))))))

(defn read-tree [store oid]
  (when-let [o (read-object store oid)]
    (when (= :tree (:type o))
      (parse-tree (:data o)))))

(defn- tree-sort-key [{:keys [name type]}]
  (if (= type :tree) (str name "/") name))

(defn serialize-tree
  "Serialize tree entries in Git's exact canonical sort order."
  [entries]
  (let [sorted (sort-by tree-sort-key entries)
        parts (mapv (fn [{:keys [mode name oid]}]
                      (ec.data.bytes/concat [(str mode " " name "\u0000")
                                             (ec.data.bytes/hex-decode oid)]))
                    sorted)]
    (if (empty? parts)
      (ec.data.bytes/from-iolist [])
      (ec.data.bytes/concat parts))))

(defn write-tree! [store entries]
  (write-object! store :tree (serialize-tree entries)))

(defn walk-tree
  "Flatten a Git tree OID into `{rel-path {:mode str :oid hex}}`."
  ([store tree-oid] (walk-tree store tree-oid ""))
  ([store tree-oid prefix]
   (if (nil? tree-oid)
     {}
     (reduce
       (fn [acc {:keys [mode name oid type]}]
         (let [p (if (empty? prefix) name (str prefix "/" name))]
           (if (= type :tree)
             (merge acc (walk-tree store oid p))
             (assoc acc p {:mode mode :oid oid}))))
       {}
       (or (read-tree store tree-oid) [])))))

(defn build-tree!
  "Build and persist nested Git trees from a flat `{rel-path {:mode str :oid hex}}` map.
   Returns the root tree OID."
  [store files-map]
  (native-store/build-tree-with! (fn [entries] (write-tree! store entries)) files-map))

(defn- patch-nested-tree!
  "Recursively patch ONLY directories along paths in `updates` (`{path leaf}`) or
   `deletes` (`#{path}`), leaving all untouched subtrees completely unread and unhashed!"
  [store base-tree-oid updates deletes]
  (if (and (empty? updates) (empty? deletes))
    base-tree-oid
    (let [existing (into {} (map (fn [e] [(:name e) e])
                                 (or (when base-tree-oid (read-tree store base-tree-oid)) [])))
          ;; Split updates & deletes by top-level directory segment
          [direct-up sub-up]
          (reduce (fn [[du su] [p leaf]]
                    (if-let [sl (str/index-of p "/")]
                      (let [dir (subs p 0 sl) rest-p (subs p (inc sl))]
                        [du (assoc su dir (assoc (get su dir {}) rest-p leaf))])
                      [(assoc du p leaf) su]))
                  [{} {}]
                  (seq updates))
          [direct-del sub-del]
          (reduce (fn [[dd sd] p]
                    (if-let [sl (str/index-of p "/")]
                      (let [dir (subs p 0 sl) rest-p (subs p (inc sl))]
                        [dd (assoc sd dir (conj (get sd dir #{}) rest-p))])
                      [(conj dd p) sd]))
                  [#{} {}]
                  deletes)
          ;; Apply direct deletes and updates
          step1 (reduce dissoc existing direct-del)
          step2 (reduce (fn [m [nm leaf]]
                          (assoc m nm {:mode (or (:mode leaf) "100644") :name nm :oid (:oid leaf) :type :blob}))
                        step1
                        (seq direct-up))
          ;; Recurse ONLY into affected child directories
          touched-dirs (distinct (concat (keys sub-up) (keys sub-del)))
          step3 (reduce (fn [m dir]
                          (let [cur (get m dir)
                                cur-oid (when (= :tree (:type cur)) (:oid cur))
                                new-oid (patch-nested-tree! store cur-oid (get sub-up dir {}) (get sub-del dir #{}))]
                            (if (and new-oid (seq (read-tree store new-oid)))
                              (assoc m dir {:mode "40000" :name dir :oid new-oid :type :tree})
                              (dissoc m dir))))
                        step2
                        touched-dirs)]
      (write-tree! store (vec (vals step3))))))

(defn patch-tree!
  "O(dirty * depth) incremental Git tree update! Only reads and rewrites the ancestor
   tree objects of `updates` (`{rel-path {:mode :oid}}`) and `deletes` (`#{rel-path}`).
   Untouched subtrees keep their existing OIDs in O(1)."
  [store base-tree-oid updates deletes]
  (patch-nested-tree! store base-tree-oid (or updates {}) (set (or deletes #{}))))

(defn read-git-index
  "Parse `.git/index` (v2/v3) in pure Enchant -> `{rel-path [mtime size mode oid]}`.
   Lets `evc takeover` seed its Datom stat cache in milliseconds with ZERO SHA-1 hashing
   of clean files — even on huge 10,000+ file repositories!"
  [git-dir]
  (when-let [buf (read-bytes-safe (str git-dir "/index"))]
    (let [n (ec.data.bytes/size buf)]
      (when (and (>= n 12)
                 (= 1145655875 (read-u32-be buf 0))) ;; "DIRC"
        (let [ver (read-u32-be buf 4)
              cnt (read-u32-be buf 8)]
          (when (contains? #{2 3} ver)
            (loop [i 0 pos 12 acc {}]
              (if (or (>= i cnt) (> (+ pos 62) n))
                acc
                (let [mtime-s (read-u32-be buf (+ pos 8))
                      raw-mode (read-u32-be buf (+ pos 24))
                      size (read-u32-be buf (+ pos 36))
                      oid (ec.io.crypto/hex-encode (ec.data.bytes/part buf (+ pos 40) 20))
                      flags (bit-or (bit-shift-left (ec.data.bytes/at buf (+ pos 60)) 8)
                                    (ec.data.bytes/at buf (+ pos 61)))
                      ext? (and (= ver 3) (pos? (bit-and flags 16384)))
                      name-start (+ pos (if ext? 64 62))
                      nul (find-byte buf 0 name-start)]
                  (if (nil? nul)
                    acc
                    (let [path (ec.data.bytes/to-string (ec.data.bytes/part buf name-start (- nul name-start)))
                          mode (cond
                                 (= 40960 (bit-and raw-mode 61440)) "120000"
                                 (pos? (bit-and raw-mode 64))       "100755"
                                 :else                              "100644")
                          entry-len (- (inc nul) pos)
                          pad (mod (- 8 (mod entry-len 8)) 8)
                          next-pos (+ pos entry-len pad)]
                      (recur (inc i) next-pos (assoc acc path [mtime-s size mode oid])))))))))))))

;; ── Commit parser & serializer ──────────────────────────────────────────────

(defn- parse-sig-time [sig]
  (let [parts (str/split (str/trim sig) " ")
        n (count parts)]
    (if (>= n 2)
      (try (parse-long (nth parts (- n 2))) (catch _ 0))
      0)))

(defn parse-commit
  "Parse raw Git commit bytes into `{:tree :parents :author :committer :time :message :headers}`."
  [data]
  (let [s (ec.data.bytes/to-string data)
        sep (str/index-of s "\n\n")
        hdr-text (if sep (subs s 0 sep) s)
        msg (if sep (subs s (+ sep 2)) "")
        lines (str/split hdr-text "\n")]
    (loop [ls lines tree nil parents [] author "" committer "" extra []]
      (if (empty? ls)
        {:tree tree
         :parents parents
         :author author
         :committer committer
         :time (parse-sig-time (if (empty? committer) author committer))
         :message msg
         :headers extra}
        (let [ln (first ls)]
          (cond
            (str/starts-with? ln "tree ")      (recur (rest ls) (subs ln 5) parents author committer extra)
            (str/starts-with? ln "parent ")    (recur (rest ls) tree (conj parents (subs ln 7)) author committer extra)
            (str/starts-with? ln "author ")    (recur (rest ls) tree parents (subs ln 7) committer extra)
            (str/starts-with? ln "committer ") (recur (rest ls) tree parents author (subs ln 10) extra)
            :else                              (recur (rest ls) tree parents author committer (conj extra ln))))))))

(defn read-commit [store oid]
  (when-let [o (read-object store oid)]
    (when (= :commit (:type o))
      (assoc (parse-commit (:data o)) :oid oid))))

(defn default-signature
  ([] (default-signature "evc" "evc@local"))
  ([nm email]
   (let [ts (quot (ec.core.time/system-time :millisecond) 1000)]
     (str nm " <" email "> " ts " +0000"))))

(defn serialize-commit [{:keys [tree parents author committer message]}]
  (let [a (or author (default-signature))
        c (or committer a)
        lines (concat [(str "tree " tree)]
                      (mapv #(str "parent " %) (or parents []))
                      [(str "author " a)
                       (str "committer " c)
                       ""
                       (or message "")])]
    (str/join "\n" lines)))

(defn write-commit!
  "Write a Git commit object into `.git/objects` and return its 40-char SHA-1 OID."
  [store commit-map]
  (write-object! store :commit (serialize-commit commit-map)))
