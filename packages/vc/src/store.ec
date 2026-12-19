(ns vc.store
  "Datom-native content-addressed blob & persistent tree store powered by hardware-accelerated
   native Rust SHA-256 (`ec.io.crypto/sha256`).

   Zero Git internals on the hot path:
     - Blobs: raw content-addressed by 64-char SHA-256 under `.evc/blobs/xx/yyyy...`
     - Trees: canonical sorted maps encoded with `ec.data.bytes/term-encode` + SHA-256
       under `.evc/trees/xx/yyyy...`
     - `patch-tree!`: O(dirty * depth) incremental updates touching ONLY modified directories
     - `read-commit` / `write-commit!`: pure SHA-256 commits (zero SHA-1, zero zlib)
   Git SHA-1 objects are synthesized strictly at the boundary (`vc.bridge.git`) on
   `push` / `export-git` and ingested on `takeover` / `fetch`."
  (:require [clojure.string :as str]))

;; ── Store Handle ────────────────────────────────────────────────────────────

(defn open
  "Open a cached Datom-native SHA-256 object store at `evc-dir` (e.g. \"/repo/.evc\")."
  [evc-dir]
  (ec.io.files/mkdir-p (str evc-dir "/blobs"))
  (ec.io.files/mkdir-p (str evc-dir "/trees"))
  (ec.io.files/mkdir-p (str evc-dir "/commits"))
  {:evc-dir evc-dir
   :blob-cache (atom {})
   :tree-cache (atom {})
   :commit-cache (atom {})
   :dirs-cache (atom #{})})

(defn sha256-hex [data]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 data)))

(defn- obj-path [evc-dir bucket oid]
  (str evc-dir "/" bucket "/" (subs oid 0 2) "/" (subs oid 2)))

(defn- write-atomic-once! [store bucket oid raw-bytes]
  (let [evc-dir (:evc-dir store)
        p (obj-path evc-dir bucket oid)]
    (when-not (ec.io.files/file? p)
      (let [dir (str evc-dir "/" bucket "/" (subs oid 0 2))
            tmp (str p ".tmp." (ec.sys/pid) "." (ec.sys/unique-id))]
        (when-not (contains? @(:dirs-cache store) dir)
          (ec.io.files/mkdir-p dir)
          (swap! (:dirs-cache store) conj dir))
        (ec.io.files/write tmp raw-bytes)
        (ec.io.files/rename tmp p)))
    oid))

(defn- read-raw [evc-dir bucket oid]
  (let [p (obj-path evc-dir bucket oid)]
    (when (ec.io.files/file? p)
      (try (ec.io.files/read p) (catch _ nil)))))

;; ── Blobs (native Rust SHA-256, zero zlib overhead) ─────────────────────────

(defn write-blob!
  "Write raw bytes/string to `.evc/blobs/` keyed by native SHA-256. Returns 64-char hex OID."
  [store data]
  (let [oid (sha256-hex data)]
    (when-not (contains? @(:blob-cache store) oid)
      (write-atomic-once! store "blobs" oid data)
      (swap! (:blob-cache store) assoc oid data))
    oid))

(defn read-blob
  "Read raw blob bytes by 64-char SHA-256 OID, or nil."
  [store oid]
  (when (and (string? oid) (= 64 (count oid)))
    (if-let [hit (get @(:blob-cache store) oid)]
      hit
      (when-let [raw (read-raw (:evc-dir store) "blobs" oid)]
        (swap! (:blob-cache store) assoc oid raw)
        raw))))

(defn read-blob-string [store oid]
  (when-let [b (read-blob store oid)]
    (ec.data.bytes/to-string b)))

;; ── Persistent Sharded Trees (term-encoded canonical sorted vectors + SHA-256) ─

(defn- tree-sort-key [{:keys [name type]}]
  (if (= type :tree) (str name "/") name))

(defn write-tree!
  "Persist a directory tree (vector of `{:mode :name :oid :type}`) keyed by native SHA-256."
  [store entries]
  (let [sorted (vec (sort-by tree-sort-key entries))
        encoded (ec.data.bytes/term-encode sorted)
        oid (sha256-hex encoded)]
    (when-not (contains? @(:tree-cache store) oid)
      (write-atomic-once! store "trees" oid encoded)
      (swap! (:tree-cache store) assoc oid sorted))
    oid))

(def EMPTY-TREE-BYTES (ec.data.bytes/term-encode []))
(def EMPTY-TREE-OID   (sha256-hex EMPTY-TREE-BYTES))

(defn read-tree
  "Read tree entries vector by 64-char SHA-256 OID, or nil."
  [store oid]
  (when (and (string? oid) (= 64 (count oid)))
    (if (= oid EMPTY-TREE-OID)
      []
      (if-let [hit (get @(:tree-cache store) oid)]
        hit
        (when-let [raw (read-raw (:evc-dir store) "trees" oid)]
          (let [entries (ec.data.bytes/term-decode raw)]
            (swap! (:tree-cache store) assoc oid entries)
            entries))))))

(defn walk-tree
  "Flatten a native SHA-256 tree OID into `{rel-path {:mode str :oid sha256}}`."
  ([store tree-oid] (walk-tree store tree-oid ""))
  ([store tree-oid prefix]
   (if (or (nil? tree-oid) (= tree-oid EMPTY-TREE-OID))
     {}
     (reduce
       (fn [acc {:keys [mode name oid type]}]
         (let [p (if (empty? prefix) name (str prefix "/" name))]
           (if (= type :tree)
             (merge acc (walk-tree store oid p))
             (assoc acc p {:mode mode :oid oid}))))
       {}
       (or (read-tree store tree-oid) [])))))

(defn- insert-nested [m segments leaf]
  (let [k (first segments)]
    (if (= 1 (count segments))
      (assoc m k leaf)
      (assoc m k (insert-nested (get m k {}) (rest segments) leaf)))))

(defn- write-nested-tree! [write-entries! node]
  (let [entries (mapv (fn [[nm v]]
                        (if (contains? v :oid)
                          {:mode (or (:mode v) "100644") :name nm :oid (:oid v) :type :blob}
                          {:mode "40000" :name nm :oid (write-nested-tree! write-entries! v) :type :tree}))
                      (seq node))]
    (write-entries! entries)))

(defn build-tree-with!
  "Build and persist nested trees from flat `{rel-path {:mode :oid}}` using `write-entries!`."
  [write-entries! files-map]
  (if (empty? files-map)
    (write-entries! [])
    (let [nested (reduce (fn [acc [path leaf]]
                           (insert-nested acc (str/split path "/") leaf))
                         {}
                         (seq files-map))]
      (write-nested-tree! write-entries! nested))))

(defn build-tree!
  "Build and persist nested native SHA-256 trees from flat `{rel-path {:mode :oid}}`."
  [store files-map]
  (build-tree-with! (fn [entries] (write-tree! store entries)) files-map))

(defn- patch-nested-tree! [store base-tree-oid updates deletes]
  (if (and (empty? updates) (empty? deletes))
    (or base-tree-oid (write-tree! store []))
    (let [existing (into {} (map (fn [e] [(:name e) e])
                                 (or (when base-tree-oid (read-tree store base-tree-oid)) [])))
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
          step1 (reduce dissoc existing direct-del)
          step2 (reduce (fn [m [nm leaf]]
                          (assoc m nm {:mode (or (:mode leaf) "100644") :name nm :oid (:oid leaf) :type :blob}))
                        step1
                        (seq direct-up))
          touched-dirs (distinct (concat (keys sub-up) (keys sub-del)))
          step3 (reduce (fn [m dir]
                          (let [cur (get m dir)
                                cur-oid (when (= :tree (:type cur)) (:oid cur))
                                new-oid (patch-nested-tree! store cur-oid (get sub-up dir {}) (get sub-del dir #{}))]
                            (if (and new-oid (not= new-oid EMPTY-TREE-OID) (seq (read-tree store new-oid)))
                              (assoc m dir {:mode "40000" :name dir :oid new-oid :type :tree})
                              (dissoc m dir))))
                        step2
                        touched-dirs)]
      (write-tree! store (vec (vals step3))))))

(defn patch-tree!
  "O(dirty * depth) incremental native SHA-256 tree update! Only hashes modified
   ancestor directories using hardware-accelerated Rust SHA-256."
  [store base-tree-oid updates deletes]
  (patch-nested-tree! store base-tree-oid (or updates {}) (set (or deletes #{}))))

;; ── Native SHA-256 Commits ──────────────────────────────────────────────────

(defn default-signature
  ([] (default-signature "evc" "evc@local"))
  ([nm email]
   (let [ts (quot (ec.core.time/system-time :millisecond) 1000)]
     (str nm " <" email "> " ts " +0000"))))

(defn write-commit!
  "Persist a native SHA-256 commit map into `.evc/commits/` and return its 64-char OID."
  [store {:keys [tree parents author committer message time]}]
  (let [a (or author (default-signature))
        c (or committer a)
        t (or time (quot (ec.core.time/system-time :millisecond) 1000))
        rec {:tree tree
             :parents (vec (or parents []))
             :author a
             :committer c
             :time t
             :message (or message "")}
        encoded (ec.data.bytes/term-encode rec)
        oid (sha256-hex encoded)]
    (when-not (contains? @(:commit-cache store) oid)
      (write-atomic-once! store "commits" oid encoded)
      (swap! (:commit-cache store) assoc oid (assoc rec :oid oid)))
    oid))

(defn read-commit
  "Read native commit map by 64-char SHA-256 OID, or nil."
  [store oid]
  (when (and (string? oid) (= 64 (count oid)))
    (if-let [hit (get @(:commit-cache store) oid)]
      hit
      (when-let [raw (read-raw (:evc-dir store) "commits" oid)]
        (let [rec (assoc (ec.data.bytes/term-decode raw) :oid oid)]
          (swap! (:commit-cache store) assoc oid rec)
          rec)))))
