(ns vc.worktree
  "Fast working-copy scanner (batched `ec.io.files/ls-stat` + directory-pruning
   `.gitignore` + Datom stat cache for O(dirty) snapshotting), selective tree
   materializer, inotify watcher helper, and Unison-lite `.ec` definition indexer."
  (:require [clojure.string :as str]
            [datom :as d]
            [vc.store :as obj]
            [vc.merge :as m]
            [vc.polyglot :as poly]))

;; ── .gitignore matching (directory-pruning) ─────────────────────────────────

(def ^:private ALWAYS-IGNORED #{".git" ".evc" ".enchant" ".enchant-cache"})

(defn- glob->regex [pat]
  (let [escaped (-> pat
                    (str/replace "\\" "\\\\")
                    (str/replace "." "\\.")
                    (str/replace "+" "\\+")
                    (str/replace "?" ".")
                    (str/replace "(" "\\(")
                    (str/replace ")" "\\)")
                    (str/replace "[" "\\[")
                    (str/replace "]" "\\]")
                    (str/replace "^" "\\^")
                    (str/replace "$" "\\$")
                    (str/replace "**/" "(.+/)?")
                    (str/replace "*" "[^/]*"))]
    (re-pattern (str "^" escaped "$"))))

(defn load-ignore-rules
  "Parse `.gitignore` at `repo-root` into fast matcher records."
  [repo-root]
  (let [p (str repo-root "/.gitignore")]
    (if-not (ec.io.files/file? p)
      []
      (let [raw (try (ec.data.bytes/to-string (ec.io.files/read p)) (catch _ ""))]
        (vec (keep (fn [line]
                     (let [t (str/trim line)]
                       (when (and (not (empty? t)) (not (str/starts-with? t "#")))
                         (let [neg? (str/starts-with? t "!")
                               t (if neg? (subs t 1) t)
                               dir-only? (str/ends-with? t "/")
                               t (if dir-only? (subs t 0 (dec (count t))) t)
                               anchored? (str/includes? t "/")
                               t (if (str/starts-with? t "/") (subs t 1) t)]
                           {:neg? neg? :dir-only? dir-only? :anchored? anchored?
                            :rx (glob->regex t)}))))
                   (str/split raw "\n")))))))

(defn ignored? [rules rel-path name is-dir?]
  (if (contains? ALWAYS-IGNORED name)
    true
    (reduce (fn [acc {:keys [neg? dir-only? anchored? rx]}]
              (if (and dir-only? (not is-dir?))
                acc
                (let [target (if anchored? rel-path name)]
                  (if (re-matches rx target) (not neg?) acc))))
            false
            rules)))

;; ── Batched `ls-stat` Working-Copy Scan ─────────────────────────────────────

(defn scan-worktree
  "Recursively scan `root` using batched `ec.io.files/ls-stat {:all true}`, pruning
   ignored directories before descending. Returns `{rel-path {:mtime :size :mode :type :link-target}}`."
  ([root] (scan-worktree root (load-ignore-rules root)))
  ([root rules]
   (let [walk (fn walk [dir prefix]
                (let [res (ec.io.files/ls-stat dir {:all true})]
                  (if (and (vector? res) (= :ok (first res)))
                    (reduce
                      (fn [acc e]
                        (let [nm (:name e)
                              rel (if (empty? prefix) nm (str prefix "/" nm))
                              t (:type e)
                              dir? (= t :directory)]
                          (cond
                            (or (= nm ".") (= nm "..") (ignored? rules rel nm dir?))
                            acc

                            dir?
                            (merge acc (walk (str dir "/" nm) rel))

                            (= t :symlink)
                            (assoc acc rel {:mtime (or (:mtime e) 0)
                                            :size (or (:size e) 0)
                                            :mode "120000"
                                            :type :symlink
                                            :link-target (:link-target e)})

                            (= t :regular)
                            (let [exec? (pos? (bit-and (or (:mode e) 0) 64))]
                              (assoc acc rel {:mtime (or (:mtime e) 0)
                                              :size (or (:size e) 0)
                                              :mode (if exec? "100755" "100644")
                                              :type :regular}))

                            :else acc)))
                      {}
                      (second res))
                    {})))]
     (walk root ""))))

;; ── Sharded Per-Directory Stat Cache (O(1) 1-file commits at 100k+ files!) ─

(defn- bucket-of [rel-path]
  (if-let [sl (str/index-of rel-path "/")]
    (subs rel-path 0 sl)
    "."))

(defn read-stat-shards
  "Load `{bucket {:eid eid :entries {rel-path [mtime size mode sha256]}}}` for `wc-id`."
  [database wc-id]
  (reduce (fn [m [e b entries]]
            (assoc m b {:eid e :entries (or entries {})}))
          {}
          (d/q '[:find ?e ?b ?entries
                 :in $ ?wid
                 :where [?e :shard/wc ?wid]
                        [?e :shard/bucket ?b]
                        [?e :shard/entries ?entries]]
               database wc-id)))

(defn read-stat-cache
  "Flatten all per-directory stat shards into `{rel-path [mtime size mode sha256]}`."
  [database wc-id]
  (reduce (fn [acc [_ {:keys [entries]}]] (merge acc entries))
          {}
          (seq (read-stat-shards database wc-id))))

(defn- shard-diff-ops
  "Compute Datom ops ONLY for directory shards whose entries actually changed!
   Editing 1 file in a 5,000-file repo writes ONLY 1 small shard (100 entries) instead of 5,000!"
  [wc-id old-shards next-cache]
  (let [new-by-bucket (reduce (fn [m [path entry]]
                                (let [b (bucket-of path)]
                                  (assoc m b (assoc (get m b {}) path entry))))
                              {}
                              (seq next-cache))
        all-buckets (distinct (concat (keys old-shards) (keys new-by-bucket)))]
    (reduce
      (fn [ops b]
        (let [old-rec (get old-shards b)
              old-entries (:entries old-rec)
              new-entries (get new-by-bucket b)]
          (cond
            (and (nil? new-entries) old-rec)
            (conj ops [:db/retractEntity (:eid old-rec)])

            (= old-entries new-entries)
            ops

            :else
            (conj ops {:db/id (or (:eid old-rec) (- -2000 (count ops)))
                       :shard/key (str wc-id ":" b)
                       :shard/wc wc-id
                       :shard/bucket b
                       :shard/entries new-entries}))))
      []
      all-buckets)))

(defn- read-symlink-target [full]
  (let [rl (ec.io.files/read-link full)]
    (cond
      (and (vector? rl) (= :ok (first rl))) (str (second rl))
      (string? rl) rl
      :else "")))

(defn snapshot-worktree!
  "Snapshot the working copy at `root` into a Datom-native SHA-256 tree OID using
   the sharded per-directory Datom stat cache.
   - 0 changes -> O(1) returns `prev-tree-oid`, 0 hashes, 0 Datom writes!
   - k dirty files -> native Rust SHA-256 + O(k * depth) `store/patch-tree!` + updates ONLY affected shards!"
  ([store database wc-id root] (snapshot-worktree! store database wc-id root nil nil nil))
  ([store database wc-id root wc-eid prev-tree-oid]
   (snapshot-worktree! store database wc-id root wc-eid prev-tree-oid nil))
  ([store database wc-id root _wc-eid prev-tree-oid seed-cache]
   (let [now-sec (quot (ec.core.time/system-time :millisecond) 1000)
         scanned (scan-worktree root)
         old-shards (if seed-cache {} (read-stat-shards database wc-id))
         cached (or seed-cache
                    (reduce (fn [acc [_ {:keys [entries]}]] (merge acc entries)) {} (seq old-shards)))
         seeded? (some? seed-cache)
         [files next-cache updates hashed cache-dirty?]
         (reduce
           (fn [[fmap ncache ups hcount dirty?] [path info]]
             (let [hit (get cached path)
                   mt (:mtime info) sz (:size info) md (:mode info)
                   racy? (and (not seeded?) (>= mt now-sec))
                   unchanged? (and hit
                                   (not racy?)
                                   (= (nth hit 0) mt)
                                   (= (nth hit 1) sz)
                                   (= (nth hit 2) md))]
               (if unchanged?
                 (let [oid (nth hit 3)]
                   [(assoc fmap path {:mode md :oid oid})
                    (assoc ncache path hit)
                    ups
                    hcount
                    dirty?])
                 (let [full (str root "/" path)
                       payload (if (= :symlink (:type info))
                                 (read-symlink-target full)
                                 (ec.io.files/read full))
                       oid (obj/write-blob! store payload)
                       entry [mt sz md oid]
                       changed-content? (or (nil? hit) (not= (nth hit 3) oid) (not= (nth hit 2) md))]
                   [(assoc fmap path {:mode md :oid oid})
                    (assoc ncache path entry)
                    (if changed-content? (assoc ups path {:mode md :oid oid}) ups)
                    (inc hcount)
                    (or dirty? (not= hit entry))]))))
           [{} {} {} 0 false]
           (seq scanned))
         deletes (reduce (fn [ds [path _]]
                           (if (contains? scanned path) ds (conj ds path)))
                         #{}
                         (seq cached))
         tree-oid (cond
                    (and prev-tree-oid (empty? updates) (empty? deletes))
                      prev-tree-oid
                    prev-tree-oid
                      (obj/patch-tree! store prev-tree-oid updates deletes)
                    :else
                      (obj/build-tree! store files))
         stat-ops (if (or cache-dirty? (seq deletes) (empty? old-shards) seeded?)
                    (shard-diff-ops wc-id old-shards next-cache)
                    [])]
     {:tree-oid tree-oid
      :files files
      :updates updates
      :deletes deletes
      :stat-index next-cache
      :stat-tx-ops stat-ops
      :hashed-count hashed
      :total-files (count files)})))

;; ── Selective Working-Copy Materialization ──────────────────────────────────

(defn- prune-empty-parents! [root rel-path]
  (loop [p rel-path]
    (when-let [idx (str/last-index-of p "/")]
      (let [parent-rel (subs p 0 idx)
            parent-full (str root "/" parent-rel)]
        (when (and (ec.io.files/dir? parent-full)
                   (empty? (try (ec.io.files/ls parent-full) (catch _ ["keep"]))))
          (try (ec.io.files/rm-rf parent-full) (catch _ nil))
          (recur parent-rel))))))

(defn- clear-file-ancestors!
  "Before creating parent directories for `rel-path`, remove any ancestor path
   that currently exists as a regular file or symlink (file -> dir transition)."
  [root rel-path]
  (let [parts (str/split rel-path "/")]
    (when (> (count parts) 1)
      (loop [i 1]
        (when (< i (count parts))
          (let [anc (str root "/" (str/join "/" (take i parts)))]
            (when (and (not (ec.io.files/dir? anc))
                       (or (ec.io.files/exists? anc)
                           (let [ls (try (ec.io.files/lstat anc) (catch _ nil))]
                             (and (vector? ls) (= :ok (first ls))))))
              (ec.io.files/rm anc)))
          (recur (inc i)))))))

(defn- write-worktree-file! [root rel-path {:keys [mode oid]} store]
  (let [full (str root "/" rel-path)
        idx (str/last-index-of full "/")]
    (clear-file-ancestors! root rel-path)
    (when idx (ec.io.files/mkdir-p (subs full 0 idx)))
    ;; If target currently exists as a directory (dir -> file/symlink transition), remove it!
    (when (ec.io.files/dir? full)
      (ec.io.files/rm-rf full))
    ;; Remove existing symlink before writing (avoid following dangling or live symlink!)
    (let [ls (try (ec.io.files/lstat full) (catch _ nil))]
      (when (and (vector? ls) (= :ok (first ls)) (= :symlink (:type (second ls))))
        (ec.io.files/rm full)))
    (if (= mode "120000")
      (let [target (obj/read-blob-string store oid)]
        (when (ec.io.files/exists? full) (ec.io.files/rm full))
        (ec.io.files/symlink target full))
      (let [data (obj/read-blob store oid)]
        (ec.io.files/write full data)
        (ec.io.files/chmod full (if (= mode "100755") 493 420))))))

(defn materialize-tree!
  "Update working copy `root` to match `target-tree-oid`, only writing or deleting
   paths that differ from `current-files` (or current working tree). Handles
   file <-> symlink <-> directory type transitions cleanly."
  [store root current-files target-tree-oid]
  (let [target-files (obj/walk-tree store target-tree-oid)]
    ;; Delete removed paths and prune empty directories
    (doseq [[path _] (seq current-files)]
      (when-not (contains? target-files path)
        (let [full (str root "/" path)
              ls (try (ec.io.files/lstat full) (catch _ nil))]
          (when (or (ec.io.files/exists? full) (and (vector? ls) (= :ok (first ls))))
            (if (ec.io.files/dir? full)
              (ec.io.files/rm-rf full)
              (ec.io.files/rm full)))
          (prune-empty-parents! root path))))
    ;; Write added or modified paths
    (doseq [[path leaf] (seq target-files)]
      (let [cur (get current-files path)]
        (when (not= cur leaf)
          (write-worktree-file! root path leaf store))))
    target-files))

;; ── Fast Tree Diff (changed paths between two trees) ────────────────────────

(defn diff-trees
  "Compare two flat file maps `a-files` and `b-files` -> `{:added [...] :modified [...] :deleted [...]}`."
  [a-files b-files]
  (let [all-paths (sort (distinct (concat (keys a-files) (keys b-files))))]
    (reduce (fn [acc p]
              (let [ea (get a-files p) eb (get b-files p)]
                (cond
                  (nil? ea)    (update acc :added conj p)
                  (nil? eb)    (update acc :deleted conj p)
                  (not= ea eb) (update acc :modified conj p)
                  :else        acc)))
            {:added [] :modified [] :deleted []}
            all-paths)))

(defn changed-paths-between-trees
  "Fast recursive diff of two Git tree OIDs (short-circuits identical subtrees in O(1)!).
   Returns sorted vector of changed relative paths."
  ([store tree-a tree-b] (changed-paths-between-trees store "" tree-a tree-b))
  ([store prefix tree-a tree-b]
   (if (= tree-a tree-b)
     []
     (let [am (into {} (map (fn [e] [(:name e) e]) (or (when tree-a (obj/read-tree store tree-a)) [])))
           bm (into {} (map (fn [e] [(:name e) e]) (or (when tree-b (obj/read-tree store tree-b)) [])))
           names (sort (distinct (concat (keys am) (keys bm))))]
       (reduce
         (fn [acc nm]
           (let [ea (get am nm) eb (get bm nm)
                 p (if (empty? prefix) nm (str prefix "/" nm))]
             (cond
               (= (:oid ea) (:oid eb)) acc
               (and (or (nil? ea) (= :tree (:type ea)))
                    (or (nil? eb) (= :tree (:type eb))))
               (into acc (changed-paths-between-trees store p (:oid ea) (:oid eb)))
               :else (conj acc p))))
         []
         names)))))

;; ── Unison-lite Structural Definition Indexer (.ec / .clj / .bl) ────────────

(defn extract-ec-defs
  "Extract top-level definition metadata (`{:ns :name :kind :hash}`) from Enchant source text."
  [src]
  (let [{:keys [forms]} (m/parse-top-level-forms (or src ""))]
    (loop [fs forms cur-ns "user" acc []]
      (if (empty? fs)
        acc
        (let [{:keys [key text]} (first fs)
              [kind nm] key]
          (cond
            (= kind :ns)
            (recur (rest fs) nm acc)

            (contains? #{:defn :defn- :def :defmacro :defprotocol :defrecord :defmulti :defonce :deftest} kind)
            (recur (rest fs) cur-ns
                   (conj acc {:ns cur-ns
                              :name nm
                              :kind kind
                              :hash (subs (ec.io.crypto/hex-encode (ec.io.crypto/sha256 text)) 0 16)}))

            :else
            (recur (rest fs) cur-ns acc)))))))

(defn structural-file?
  "True if `path` supports structural definition extraction & Mergiraf-style merge
   (Enchant/Lisp OR Tree-sitter/polyglot TS/JS/Rust/Python/Go/C/C++/Java)."
  [path]
  (or (m/sexp-file? path) (poly/polyglot-file? path)))

(defn extract-file-defs
  "Extract top-level definition metadata (`{:ns :name :kind :hash}`) for any
   Enchant/Lisp OR polyglot source file."
  [path src]
  (cond
    (m/sexp-file? path)      (extract-ec-defs src)
    (poly/polyglot-file? path) (poly/extract-polyglot-defs path src)
    :else []))

;; ── Native Linux inotify Watcher Helper ─────────────────────────────────────

(defn watch-repo!
  "Open a native `inotify` watcher over non-ignored directories in `root`."
  [root]
  (let [rules (load-ignore-rules root)
        raw-w (ec.io.files/watch-open)
        wd (if (and (vector? raw-w) (= :ok (first raw-w))) (second raw-w) raw-w)
        dirs (atom [])]
    (letfn [(add-dir! [dir prefix]
              (try (ec.io.files/watch-add wd dir) (catch _ nil))
              (swap! dirs conj dir)
              (let [res (ec.io.files/ls-stat dir {:all true})]
                (when (and (vector? res) (= :ok (first res)))
                  (doseq [e (second res)]
                    (when (= :directory (:type e))
                      (let [nm (:name e)
                            rel (if (empty? prefix) nm (str prefix "/" nm))]
                        (when-not (or (= nm ".") (= nm "..") (ignored? rules rel nm true))
                          (add-dir! (str dir "/" nm) rel))))))))]
      (add-dir! root "")
      {:wd wd :dirs @dirs})))

(defn poll-watch
  ([watcher] (poll-watch watcher 0))
  ([watcher _timeout-ms]
   (let [res (ec.io.files/watch-poll (:wd watcher))]
     (cond
       (and (vector? res) (= :ok (first res))) (second res)
       (sequential? res) res
       :else []))))

(defn close-watch! [watcher]
  (ec.io.files/watch-close (:wd watcher)))
