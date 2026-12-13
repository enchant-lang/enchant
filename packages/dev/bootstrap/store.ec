; build/store.bl — THE LIBRARY STORE: where a dependency lives once it is known.
;
; One rule decides everything here: A LIBRARY'S ADDRESS IS CONTENT. The path is
; `<name>-<vsn>-<sha8>` from the lock's own digest, so a version whose contents
; changed without its digest changing cannot exist, and two trees sharing a store
; share exactly the bytes their locks name. The same rule the datom blob store
; follows, and the same one the AOT cache follows.
;
; Nothing above the store inspects a library's SOURCE to decide anything: it
; either finds the bytes its lock names or it does not.
;
; ── What `verify` does and does not prove ──────────────────────────────────
;
; `verify` is OFFLINE and cheap: it answers "is every locked library present, and
; does the digest recorded beside it agree with the lock?" — the question a build
; asks before it starts and the question CI asks without a network. It does NOT
; re-hash a library's files: the digest in a hex lock is the digest of the
; TARBALL, which the store does not keep. `install!` is where the tarball's
; digest is checked, against the bytes themselves, and it is checked BEFORE the
; rename that makes the library visible. So the store is trustworthy because
; nothing enters it unverified, and `verify` reports the state rather than
; re-deriving it. A store whose `.hex-sha` file was hand-edited is a store
; someone attacked directly — that is what a signature is for, not this.

(ns store
  (:require [drop :as d] [claim :as c]))

(defn root
  "The shared store: `$XDG_CACHE_HOME/beam_lisp/lib`, or `~/.cache/...`."
  []
  (BeamLisp.Loader/shared_cache_root "lib"))

(defn dir-for
  "The store path for one library, addressed by content."
  ([name vsn sha] (dir-for (root) name vsn sha))
  ([root name vsn sha]
   (Path/join root (str name "-" vsn "-" (subs sha 0 8)))))

(defn sha-file
  "Where a library's lock digest is recorded, beside the library's bytes."
  [dir]
  (Path/join dir ".hex-sha"))

(defn present?
  "Whether the store holds this library AND remembers the digest it was installed
   under."
  [name vsn sha]
  (let [dir (dir-for name vsn sha)]
    (and (File/dir? dir)
         (File/exists? (sha-file dir))
         (= sha (String/trim (File/read! (sha-file dir)))))))

(defn- lock-entry
  "One `{:name :vsn :sha}` from a lock map."
  [e]
  {:name (:name e) :vsn (:vsn e) :sha (:sha e)})

(defn verify
  "Does the store hold exactly what `lock` names? OFFLINE: no network, no hex —
  the bytes on disk against the digest recorded with them. Returns
  `{:ok? :checked :missing [{:name :vsn :sha} …]}`."
  [lock]
  (let [deps (vec (:deps lock))
        missing (vec (remove (fn [e] (present? (:name e) (:vsn e) (:sha e)))
                             (map lock-entry deps)))]
    {:ok? (empty? missing) :checked (count deps) :missing missing}))

(defn- entry-custody [dir]
  ;; Metadata lives outside the published immutable package. Installer and
  ;; sweeper derive exactly the same per-entry admission resource.
  (Path/join (Path/join (Path/join (Path/dirname dir) ".bl") "store-custody") (Path/basename dir)))

(defn- checked-entry! [dir]
  (let [info (File/lstat dir)]
    (when (and (= :ok (elem info 0)) (= :symlink (:type (elem info 1))))
      (throw (ex-info "Store entry cannot redirect publication" {:kind :store-entry-scope :path dir}))))
  dir)

(defn- complete-entry? [dir sha]
  (let [read (File/read (sha-file dir))]
    (and (File/dir? dir) (= :ok (elem read 0)) (= sha (String/trim (elem read 1))))))

(defn install-dir!
  "Publish one complete content-addressed package under per-entry kernel custody.
   A valid existing entry is immutable. A unique sibling temporary is invisible
   until copy and digest recording finish; concurrent sweep uses the same claim."
  [name vsn sha from]
  (let [root (root) basename (str name "-" vsn "-" (subs sha 0 8))]
    (when (or (not= basename (Path/basename basename)) (= :absolute (Path/type basename)))
      (throw (ex-info "Store entry must be one directory name" {:kind :store-entry-scope})))
    (let [dir (checked-entry! (Path/join root basename))]
      (if (complete-entry? dir sha) dir
        (c/with-writer! (entry-custody dir) "store install"
          (fn []
            (checked-entry! dir)
            (if (complete-entry? dir sha) dir
              (let [tmp (str dir ".tmp-" (c/owner-pid) "-" (ec.system/unique-id (list :positive)))]
                (try
                  (File/mkdir_p! tmp)
                  (File/cp_r! from tmp)
                  (File/write! (sha-file tmp) sha)
                  (File/rm_rf! dir)
                  (File/rename! tmp dir)
                  dir
                  (finally (File/rm_rf! tmp)))))))))))

(defn- temporary-entry [path]
  (let [parts (String/split (Path/basename path) ".tmp-")]
    (when (and (> (count parts) 1) (not= "" (first parts))
               (Regex/match? (Regex/compile! "^[0-9]+(-[0-9]+)?$") (last parts)))
      (Path/join (Path/dirname path) (Enum/join (Enum/drop (to-list parts) -1) ".tmp-")))))

(defn- published-entry? [path]
  ;; A published version can itself contain .tmp-<digits>. Its content address,
  ;; not that substring, identifies a complete immutable entry. Ambiguous legacy
  ;; temporaries with an identical address/marker are conservatively retained.
  (let [read (File/read (sha-file path))]
    (and (= :ok (elem read 0)) (File/dir? path)
         (let [sha (String/trim (elem read 1))]
           (and (Regex/match? (Regex/compile! "^[0-9a-fA-F]{64}$") sha)
                (String/ends_with? (Path/basename path) (str "-" (subs sha 0 8))))))))

(defn- sweep-candidate! [path entry]
  (let [candidate (entry-custody path) installer (entry-custody entry)]
    ;; One spelling can be either a legacy temporary or a published address.
    ;; Own both possible writers before checking its marker or removing bytes.
    ;; Never sweep this process's own in-progress operation.
    (if (or (c/owned? candidate) (c/owned? installer)) false
      (try
        (c/with-writer! candidate "store sweep candidate"
          (fn []
            (c/with-writer! installer "store sweep installer"
              (fn []
                (if (or (published-entry? path) (= (tuple :error :enoent) (File/lstat path)))
                  false
                  (do (File/rm_rf! path) true))))))
        (catch error
          (if (= :build-workspace-held (:kind (ex-data error))) false (throw error)))))))

(defn sweep-temp!
  "Sweep inactive legacy temporary installs under both candidate and installer
   custody. Complete content-addressed publication is never inferred as scratch
   from its name; marker validation happens after acquiring the actual scopes."
  []
  (let [directory (root)]
    (if-not (File/dir? directory) 0
      (reduce
        (fn [removed path]
          (if-let [entry (temporary-entry path)]
            (if (sweep-candidate! path entry) (inc removed) removed)
            removed))
        0 (Path/wildcard (Path/join directory "*"))))))

(defn entries
  "What the store actually holds, sorted: `[{:name :vsn :sha8 :dir} …]` read from
   the directories themselves, so `bl deps list` reports the disk, not the lock."
  []
  (let [r (root)]
    (if-not (File/dir? r)
      []
      (vec (sort-by (fn [e] (:dir e))
                    (keep (fn [p]
                            (let [base (Path/basename p)
                                  parts (String/split base "-")
                                  n (count parts)]
                              (when (and (File/dir? p) (or (not (temporary-entry p)) (published-entry? p)) (>= n 3))
                                {:name (join "-" (take (- n 2) parts))
                                 :vsn (nth parts (- n 2))
                                 :sha8 (nth parts (dec n))
                                 :dir p})))
                          (Path/wildcard (Path/join r "*"))))))))
