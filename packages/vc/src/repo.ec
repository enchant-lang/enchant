(ns vc.repo
  "High-level evc repository engine: Datom-native SHA-256 internals with opt-in Git
   boundary compatibility (`takeover`, `export-git`, `sync-git`, `fetch`, `push`).
   Features working-copy-as-a-commit, stable Change IDs, sharded per-directory stat
   cache, Datom operation log (`undo` / `op restore` via `datom/as-of`), auto-rebasing
   descendants, speculative dry-run rebase via `datom/with`, algebraic conflicts,
   structural merge, multi-agent workspaces, and verification attestations."
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.db :as db]
            [datom.store.durable :as disk]
            [vc.schema :as schema]
            [vc.store :as obj]
            [vc.internal.git.refs :as refs]
            [vc.bridge.git :as git-bridge]
            [vc.proto :as proto]
            [vc.dag :as dag]
            [vc.merge :as m]
            [vc.worktree :as wt]))

;; ── Repo Discovery & Lifecycle ──────────────────────────────────────────────

(defn- normalize-path [p]
  (let [s (str (ec.io.files/expand-path (or p ".")))]
    (if (and (> (count s) 1) (str/ends-with? s "/"))
      (subs s 0 (dec (count s)))
      s)))

(defn find-repo-root
  "Walk upward from `start-dir` looking for `.evc` or `.git`."
  [start-dir]
  (loop [dir (normalize-path start-dir)]
    (cond
      (or (ec.io.files/dir? (str dir "/.evc"))
          (ec.io.files/dir? (str dir "/.git")))
      dir

      (or (empty? dir) (= dir "/"))
      nil

      :else
      (let [idx (str/last-index-of dir "/")]
        (if (or (nil? idx) (zero? idx))
          (if (= dir "/") nil (recur "/"))
          (recur (subs dir 0 idx)))))))

(defn- op-tx-meta
  "Operation log metadata attached directly to `:db/current-tx`."
  [kind summary actor args]
  {:db/id :db/current-tx
   :op/kind kind
   :op/summary summary
   :op/actor (or actor "evc")
   :op/args (or args {})})

(defn- current-actor [root]
  (let [{:keys [name email]} (refs/git-config-identity root)]
    (str name " <" email ">")))

(defn- new-signature [root]
  (let [{:keys [name email]} (refs/git-config-identity root)]
    (obj/default-signature name email)))

(defn- open-datom-conn [evc-dir]
  (ec.io.files/mkdir-p evc-dir)
  (let [store (disk/open (str evc-dir "/db") {:layout :paged-ranges})]
    (d/connect-with store schema/schema)))

(defn close! [repo]
  (when-let [c (:conn repo)]
    (d/close! c))
  true)

(def ^:private MAX-CHANGED-PATHS
  "Git Commit-Graph v2 cap (512): skip per-file `:commit/changed-paths` indexing
   on massive root/bulk-import commits so takeover of 5,000+ file repos stays O(N)."
  512)

(defn- cap-changed-paths [paths]
  (when (and (seq paths) (<= (count paths) MAX-CHANGED-PATHS))
    paths))

(defn- def-tx-ops-for-tree
  "Extract `:def/*` structural index ops for Enchant/Lisp and polyglot source files in `paths`."
  [store commit-id commit-oid files-map paths]
  (let [next-tid (atom -50000)]
    (vec (mapcat (fn [p]
                   (when (wt/structural-file? p)
                     (when-let [oid (:oid (get files-map p))]
                       (when-let [src (obj/read-blob-string store oid)]
                         (mapv (fn [{:keys [ns name kind hash]}]
                                 (let [tid (swap! next-tid dec)]
                                   {:db/id tid
                                    :def/key (str commit-oid ":" p ":" ns "/" name)
                                    :def/commit commit-id
                                    :def/path p
                                    :def/ns ns
                                    :def/name name
                                    :def/kind kind
                                    :def/hash hash}))
                               (wt/extract-file-defs p src))))))
                 paths))))

;; ── Opt-In Git Boundary Bridge (`sync-git!`, `export-git!`) ─────────────────

(defn import-from-git!
  "Opt-in Git boundary import: ingest commits, trees, blobs, and refs from `.git/`
   into Datom's native SHA-256 store. Never called on everyday hot-path commands."
  ([repo] (import-from-git! repo {:max-commits 2000 :op-kind :import-git}))
  ([repo opts]
   (git-bridge/import-from-git! repo
     (assoc opts :actor (current-actor (:root repo))))))

(defn sync-git!
  "Explicitly import any new commits or refs created externally in `.git/`."
  ([repo] (sync-git! repo {:max-commits 2000 :op-kind :git-sync}))
  ([repo opts] (import-from-git! repo opts)))

(defn export-git!
  "Opt-in Git boundary export: synthesize bit-exact Git SHA-1 objects & `.git/refs/heads/*`
   for all local bookmarks so standard `git pull` / `git clone` / `git push` / `git fsck`
   clients work seamlessly. Creates `.git/` on demand if this is a pure `evc` repo."
  ([repo] (git-bridge/export-to-git! repo (:git-dir repo) {}))
  ([repo opts]
   (if (string? opts)
     (git-bridge/export-to-git! repo opts {})
     (git-bridge/export-to-git! repo (or (:git-dir opts) (:git-dir repo)) opts))))

;; ── Core Working-Copy Helpers ───────────────────────────────────────────────

(defn current-wc [database wc-id]
  (when-let [we (ffirst (d/q '[:find ?w :in $ ?wid :where [?w :wc/id ?wid]] database wc-id))]
    (let [ent (d/entity database we)
          ch-id (:wc/change ent)
          ch (d/entity database ch-id)
          c-id (:change/commit ch)
          c (d/entity database c-id)]
      {:wc-eid we
       :wc-id wc-id
       :root (:wc/root ent)
       :change-eid ch-id
       :change-id (:change/id ch)
       :conflict? (boolean (:change/conflict? ch))
       :conflicts (or (:change/conflicts ch) {})
       :commit-eid c-id
       :commit-oid (:commit/oid c)
       :tree-oid (:commit/tree c)
       :message (or (:commit/message c) "")
       :parent-oids (or (:commit/parent-oids c) [])})))

(defn- create-working-change!
  "Create a new working-copy change on top of `parent-cids` (may be empty for root),
   pointing workspace `wc-id` at it."
  [repo wc-id parent-cids tree-oid message op-kind op-summary]
  (let [conn (:conn repo)
        store (:store repo)
        database (d/db conn)
        parent-oids (mapv #(db/attr-value database % :commit/oid) parent-cids)
        parent-gens (mapv #(dag/commit-gen database %) parent-cids)
        gen (if (seq parent-gens) (inc (apply max parent-gens)) 1)
        sig (new-signature (:root repo))
        c-oid (obj/write-commit! store {:tree tree-oid
                                        :parents parent-oids
                                        :author sig
                                        :committer sig
                                        :message (or message "")})
        ch-id (schema/new-change-id)
        p0-tree (when (seq parent-cids) (db/attr-value database (first parent-cids) :commit/tree))
        changed (cap-changed-paths
                  (wt/changed-paths-between-trees store p0-tree tree-oid))
        c-map (cond-> {:db/id -1
                       :commit/oid c-oid
                       :commit/tree tree-oid
                       :commit/parent-oids parent-oids
                       :commit/author sig
                       :commit/committer sig
                       :commit/time (quot (ec.core.time/system-time :millisecond) 1000)
                       :commit/message (or message "")
                       :commit/gen gen}
                (seq parent-cids) (assoc :commit/parents parent-cids)
                (seq changed) (assoc :commit/changed-paths changed))
        ch-map {:db/id -2
                :change/id ch-id
                :change/commit -1
                :change/abandoned? false
                :change/conflict? false}
        wc-map {:db/id -3
                :wc/id wc-id
                :wc/root (:root repo)
                :wc/change -2}
        rep (d/transact! conn [c-map ch-map wc-map
                               (op-tx-meta op-kind op-summary (current-actor (:root repo)) {:change ch-id :oid c-oid})])]
    {:change-id ch-id :commit-oid c-oid :commit-eid (get (:tempids rep) -1) :change-eid (get (:tempids rep) -2) :wc-eid (get (:tempids rep) -3)}))

;; ── Repo Init & Takeover ────────────────────────────────────────────────────

(defn init!
  "Initialize `evc` in `dir` with pure Datom-native SHA-256 internals (`.evc/`).
   - Default (`{:git? false :bare? false}`): creates ZERO `.git/` files — pure `evc`!
   - Bare (`{:bare? true}`): creates a bare Datom-native SHA-256 repository directly
     in `dir` (ideal for remote SSH folders like `user@host:/srv/repos/app.evc` and `evchub`!).
   - Takeover (when `.git/` already exists): ingests Git commits/trees/blobs/refs
     into Datom's native SHA-256 store once, seeds the sharded stat cache from
     `.git/index` (zero re-hashing), and never touches `.git/` on the hot path.
   - Opt-in Git (`{:git? true}` or later `evc export-git`): synthesizes `.git/`
     at the boundary for `git pull` / `git clone` / `git push` clients."
  ([dir] (init! dir {}))
  ([dir {:keys [git? bare? max-commits] :or {git? false bare? false max-commits 2000}}]
   (let [root (normalize-path dir)]
     (ec.io.files/mkdir-p root)
     (if bare?
       (let [store (obj/open root)
             conn (open-datom-conn root)
             repo {:root root :git-dir (str root "/git-mirror") :evc-dir root
                   :store store :conn conn :wc-id "default" :bare? true}]
         {:repo repo :bare? true :took-over? false :imported-commits 0 :imported-refs 0})
       (let [git-dir (str root "/.git")
             evc-dir (str root "/.evc")
             existing-git? (ec.io.files/dir? git-dir)
             store (obj/open evc-dir)
             conn (open-datom-conn evc-dir)
             repo {:root root :git-dir git-dir :evc-dir evc-dir :store store :conn conn :wc-id "default"}
             imported (if existing-git?
                        (import-from-git! repo {:max-commits max-commits :op-kind :takeover})
                        {:imported-commits 0 :imported-refs 0 :head nil :git->evc {}})
             database (d/db conn)]
         (when-not (current-wc database "default")
           (let [head-evc-oid (get-in imported [:head :evc-oid])
                 head-cid (when head-evc-oid (dag/commit-by-oid database head-evc-oid))
                 head-tree (when head-cid (db/attr-value database head-cid :commit/tree))
                 seed-cache (when (and existing-git? head-tree)
                              (git-bridge/seed-cache-from-git-index git-dir (:git->evc imported)))
                 snap (wt/snapshot-worktree! store database "default" root nil head-tree seed-cache)
                 wc-info (create-working-change! repo "default"
                           (if head-cid [head-cid] [])
                           (:tree-oid snap)
                           ""
                           (if existing-git? :takeover :init)
                           (if existing-git?
                             (str "Took over Git repository (" (:imported-commits imported) " commits, " (:imported-refs imported) " refs)")
                             "Initialized new evc repository"))]
             ;; Persist sharded per-directory stat cache & structural defs
             (let [struct-paths (filterv wt/structural-file? (keys (:files snap)))
                   def-ops (if (seq struct-paths)
                             (def-tx-ops-for-tree store (:commit-eid wc-info) (:commit-oid wc-info)
                               (:files snap) struct-paths)
                             [])
                   extra (into def-ops (:stat-tx-ops snap))]
               (when (seq extra)
                 (d/transact! conn extra)))))
         (when (and git? (not existing-git?))
           (export-git! repo))
         (assoc imported :repo repo :took-over? existing-git?))))))

(defn open
  "Open an existing `evc` repo (searching upward from `dir`). Pure Datom-native
   by default (`sync-git?` defaults to `false` — zero `.git/` I/O on everyday work).
   Pass `{:sync-git? true}` or call `sync-git!` explicitly to opt in to `.git/` sync."
  ([dir] (open dir {}))
  ([dir {:keys [wc-id sync-git?] :or {wc-id "default" sync-git? false}}]
   (let [root (or (find-repo-root dir)
                  (throw (ex-info (str "Not an evc or git repository: " dir) {:dir dir})))
         evc-dir (str root "/.evc")
         git-dir (str root "/.git")]
     (when-not (ec.io.files/dir? evc-dir)
       (throw (ex-info (str "Git repository at " root " is not initialized with ec vc yet. Run `ec vc takeover` (or `ec vc init`) to take over!")
                       {:root root :git-only? true})))
     (let [repo {:root root :git-dir git-dir :evc-dir evc-dir
                 :store (obj/open evc-dir)
                 :conn (open-datom-conn evc-dir)
                 :wc-id wc-id}]
       (when (and sync-git? (ec.io.files/dir? git-dir))
         (sync-git! repo {:max-commits 500 :op-kind :git-sync}))
       repo))))

;; ── Auto-Rebase Descendants (JJ's Superpower!) ──────────────────────────────

(defn- rewrite-change-tx!
  "Rewrite `change-eid` to point at `new-commit-oid` / `new-tree-oid`, then
   automatically rebase every active descendant commit onto the rewritten parent
   inside ONE atomic Datom transaction! Updates any bookmarks pointing at rewritten commits."
  [repo change-eid new-parent-cids new-tree-oid new-message conflicts-map op-kind op-summary]
  (let [conn (:conn repo)
        store (:store repo)
        database (d/db conn)
        ch-ent (d/entity database change-eid)
        old-cid (:change/commit ch-ent)
        old-c (d/entity database old-cid)
        sig (new-signature (:root repo))
        ;; Build rewritten commit for target change
        p-oids (mapv #(db/attr-value database % :commit/oid) new-parent-cids)
        p-gens (mapv #(dag/commit-gen database %) new-parent-cids)
        new-gen (if (seq p-gens) (inc (apply max p-gens)) 1)
        new-oid (obj/write-commit! store {:tree new-tree-oid
                                          :parents p-oids
                                          :author (or (:commit/author old-c) sig)
                                          :committer sig
                                          :message (if (some? new-message) new-message (or (:commit/message old-c) ""))})
        p0-tree (when (seq new-parent-cids) (db/attr-value database (first new-parent-cids) :commit/tree))
        changed (cap-changed-paths
                  (wt/changed-paths-between-trees store p0-tree new-tree-oid))
        c-tid -1
        sexp-changed (filterv wt/structural-file? changed)
        def-ops (if (seq sexp-changed)
                  (def-tx-ops-for-tree store c-tid new-oid (obj/walk-tree store new-tree-oid) sexp-changed)
                  [])
        base-ops (into [(cond-> {:db/id c-tid
                                 :commit/oid new-oid
                                 :commit/tree new-tree-oid
                                 :commit/parent-oids p-oids
                                 :commit/author (or (:commit/author old-c) sig)
                                 :commit/committer sig
                                 :commit/time (quot (ec.core.time/system-time :millisecond) 1000)
                                 :commit/message (if (some? new-message) new-message (or (:commit/message old-c) ""))
                                 :commit/gen new-gen}
                          (seq new-parent-cids) (assoc :commit/parents new-parent-cids)
                          (seq changed) (assoc :commit/changed-paths changed))
                        {:db/id change-eid
                         :change/commit c-tid
                         :change/conflict? (boolean (seq conflicts-map))
                         :change/conflicts (or conflicts-map {})}]
                       def-ops)
        ;; Find all active descendants (excluding old-cid itself), oldest first!
        desc-all (disj (dag/descendants database [old-cid]) old-cid)
        desc-ordered (dag/topo-sort-oldest-first database desc-all)
        ;; Rebase each descendant in topological order
        [all-ops remap-eid remap-oid _remap-gen rebased-count conflict-count]
        (reduce
          (fn [[ops r-eid r-oid r-gen rcnt ccnt] d-cid]
            (let [d-ent (d/entity database d-cid)
                  d-ch (dag/active-change-for-commit database d-cid)
                  old-ps (dag/commit-parents database d-cid)
                  new-ps (mapv #(get r-eid % %) old-ps)
                  new-poids (mapv #(or (get r-oid %) (db/attr-value database % :commit/oid)) old-ps)
                  ;; 3-way merge: base = old first parent tree, ours = new first parent tree, theirs = d-ent tree
                  old-p0-tree (when (seq old-ps) (db/attr-value database (first old-ps) :commit/tree))
                  new-p0-oid (first new-poids)
                  new-p0-tree (when new-p0-oid (:tree (obj/read-commit store new-p0-oid)))
                  merged (m/merge-trees! store old-p0-tree new-p0-tree (:commit/tree d-ent))
                  d-tree (:tree-oid merged)
                  d-confs (:conflicts merged)
                  d-gen (inc (apply max 0 (mapv #(or (get r-gen %) (dag/commit-gen database %)) old-ps)))
                  d-new-oid (obj/write-commit! store {:tree d-tree
                                                      :parents new-poids
                                                      :author (:commit/author d-ent)
                                                      :committer sig
                                                      :message (or (:commit/message d-ent) "")})
                  d-changed (cap-changed-paths
                              (wt/changed-paths-between-trees store new-p0-tree d-tree))
                  dtid (- -10 rcnt)
                  c-op (cond-> {:db/id dtid
                                :commit/oid d-new-oid
                                :commit/tree d-tree
                                :commit/parent-oids new-poids
                                :commit/author (:commit/author d-ent)
                                :commit/committer sig
                                :commit/time (quot (ec.core.time/system-time :millisecond) 1000)
                                :commit/message (or (:commit/message d-ent) "")
                                :commit/gen d-gen}
                         (seq new-ps) (assoc :commit/parents new-ps)
                         (seq d-changed) (assoc :commit/changed-paths d-changed))
                  ch-op (when d-ch
                          {:db/id d-ch
                           :change/commit dtid
                           :change/conflict? (boolean (seq d-confs))
                           :change/conflicts (or d-confs {})})]
              [(cond-> (conj ops c-op) ch-op (conj ch-op))
               (assoc r-eid d-cid dtid)
               (assoc r-oid d-cid d-new-oid)
               (assoc r-gen d-cid d-gen)
               (inc rcnt)
               (+ ccnt (count d-confs))]))
          [base-ops {old-cid c-tid} {old-cid new-oid} {old-cid new-gen} 0 (count conflicts-map)]
          desc-ordered)
        ;; Advance any local bookmarks pointing at rewritten commits (pure Datom)!
        ref-ops
        (reduce (fn [ops [r-eid _rname target-cid]]
                  (if-let [new-target (get remap-eid target-cid)]
                    (conj ops [:db/add r-eid :ref/target new-target])
                    ops))
                []
                (d/q '[:find ?r ?n ?t :where [?r :ref/name ?n] [?r :ref/kind :bookmark] [?r :ref/target ?t]] database))
        final-ops (conj (into all-ops ref-ops)
                        (op-tx-meta op-kind op-summary (current-actor (:root repo))
                                    {:change (:change/id ch-ent) :old-oid (:commit/oid old-c) :new-oid new-oid
                                     :rebased rebased-count :conflicts conflict-count}))]
    (d/transact! conn final-ops)
    {:change-id (:change/id ch-ent)
     :old-oid (:commit/oid old-c)
     :new-oid new-oid
     :rebased rebased-count
     :conflicts conflict-count}))

;; ── Working-Copy Auto-Snapshot (Working-Copy-As-A-Commit) ───────────────────

(defn snapshot!
  "Snapshot the working copy into `@`'s commit if any files changed (stat-cached:
   O(dirty files), zero hashing & zero tree rebuilds for clean files!)."
  [repo]
  (let [conn (:conn repo)
        store (:store repo)
        wc-id (:wc-id repo)
        database (d/db conn)
        wc (current-wc database wc-id)
        snap (wt/snapshot-worktree! store database wc-id (:root repo) (:wc-eid wc) (:tree-oid wc))]
    (if (= (:tree-oid snap) (:tree-oid wc))
      (do
        (when (seq (:stat-tx-ops snap))
          (d/transact! conn (:stat-tx-ops snap)))
        {:changed? false :wc wc :hashed (:hashed-count snap) :total (:total-files snap)})
      (let [parent-cids (dag/commit-parents database (:commit-eid wc))
            ;; Check if previously conflicted files still have conflict markers
            remaining-conflicts
            (into {}
              (filter (fn [[path _]]
                        (when-let [oid (:oid (get (:files snap) path))]
                          (when-let [s (obj/read-blob-string store oid)]
                            (str/includes? s "<<<<<<< Conflict"))))
                      (:conflicts wc)))
            res (rewrite-change-tx! repo (:change-eid wc) parent-cids (:tree-oid snap) nil
                  remaining-conflicts :snapshot
                  (str "Snapshot working copy (" (:hashed-count snap) " file(s) hashed)"))
            db2 (d/db conn)
            wc2 (current-wc db2 wc-id)
            p0-tree (when (seq parent-cids) (db/attr-value db2 (first parent-cids) :commit/tree))
            changed-paths (wt/changed-paths-between-trees store p0-tree (:tree-oid snap))
            def-ops (def-tx-ops-for-tree store (:commit-eid wc2) (:commit-oid wc2) (:files snap) changed-paths)
            extra (into (:stat-tx-ops snap) def-ops)]
        (when (seq extra)
          (d/transact! conn extra))
        {:changed? true :wc wc2 :rewrite res :hashed (:hashed-count snap) :total (:total-files snap)}))))

;; ── Public Commands ─────────────────────────────────────────────────────────

(defn status
  "Return structured status of `@`: current change, parent, modified/added/deleted files,
   active conflicts, and bookmarks."
  [repo]
  (let [snap-res (snapshot! repo)
        database (d/db (:conn repo))
        store (:store repo)
        wc (current-wc database (:wc-id repo))
        parent-cids (dag/commit-parents database (:commit-eid wc))
        p0-tree (when (seq parent-cids) (db/attr-value database (first parent-cids) :commit/tree))
        ;; O(1) fast path when working tree equals parent tree!
        diff (if (= p0-tree (:tree-oid wc))
               {:added [] :modified [] :deleted []}
               (wt/diff-trees (obj/walk-tree store p0-tree)
                              (obj/walk-tree store (:tree-oid wc))))
        bookmarks (mapv first (d/q '[:find ?n :in $ ?c :where [?r :ref/name ?n] [?r :ref/target ?c]]
                                   database (:commit-eid wc)))]
    {:workspace (:wc-id repo)
     :change-id (:change-id wc)
     :commit-oid (:commit-oid wc)
     :message (:message wc)
     :parents (mapv #(db/attr-value database % :commit/oid) parent-cids)
     :bookmarks bookmarks
     :conflict? (:conflict? wc)
     :conflicts (vec (keys (:conflicts wc)))
     :changes diff
     :hashed-files (:hashed snap-res)
     :total-files (:total snap-res)}))

(defn log
  "Return ordered log entries for revset `revset-expr` (default `all()`, newest first)."
  ([repo] (log repo "all()" 30))
  ([repo revset-expr] (log repo revset-expr 30))
  ([repo revset-expr limit]
   (snapshot! repo)
   (let [database (d/db (:conn repo))
         wc (current-wc database (:wc-id repo))
         cids (dag/eval-revset database (or revset-expr "all()") (:wc-id repo))
         ordered (take (or limit 30) (dag/topo-sort database cids))
         ;; Index bookmarks & proofs once
         bm-by-c (reduce (fn [m [c n]]
                           (let [short (cond
                                         (str/starts-with? n "refs/heads/") (subs n 11)
                                         (str/starts-with? n "refs/remotes/") (subs n 13)
                                         (str/starts-with? n "refs/tags/") (str "tag:" (subs n 10))
                                         :else n)]
                             (update m c (fnil conj []) short)))
                         {}
                         (d/q '[:find ?c ?n :where [?r :ref/name ?n] [?r :ref/target ?c]] database))
         proofs-by-c (reduce (fn [m [c k st]]
                               (update m c (fnil conj []) [k st]))
                             {}
                             (d/q '[:find ?c ?k ?st
                                    :where [?p :proof/commit ?c]
                                           [?p :proof/kind ?k]
                                           [?p :proof/status ?st]]
                                  database))]
     (mapv (fn [cid]
             (let [c (d/entity database cid)
                   ch-eid (dag/active-change-for-commit database cid)
                   ch (when ch-eid (d/entity database ch-eid))]
               {:commit-eid cid
                :oid (:commit/oid c)
                :change-id (or (:change/id ch) (subs (:commit/oid c) 0 12))
                :working-copy? (= cid (:commit-eid wc))
                :conflict? (boolean (:change/conflict? ch))
                :conflicts (vec (keys (or (:change/conflicts ch) {})))
                :bookmarks (vec (sort (get bm-by-c cid [])))
                :proofs (get proofs-by-c cid [])
                :author (:commit/author c)
                :time (:commit/time c)
                :message (or (:commit/message c) "")
                :parents (or (:commit/parent-oids c) [])
                :gen (or (:commit/gen c) 1)}))
           ordered))))

(defn diff
  "Compute unified text diff + structural `.ec` def diff for revision `rev` (default `@`)
   against its first parent, or between `from-rev` and `to-rev`."
  ([repo] (diff repo "@"))
  ([repo rev]
   (snapshot! repo)
   (let [database (d/db (:conn repo))
         cid (dag/resolve-single database rev (:wc-id repo))
         p0 (first (dag/commit-parents database cid))]
     (diff repo p0 cid :by-eid)))
  ([repo from-ref to-ref mode]
   (let [database (d/db (:conn repo))
         store (:store repo)
         c-from (if (= mode :by-eid) from-ref (dag/resolve-single database from-ref (:wc-id repo)))
         c-to   (if (= mode :by-eid) to-ref   (dag/resolve-single database to-ref (:wc-id repo)))
         t-from (when c-from (db/attr-value database c-from :commit/tree))
         t-to   (when c-to   (db/attr-value database c-to :commit/tree))
         f-from (obj/walk-tree store t-from)
         f-to   (obj/walk-tree store t-to)
         summary (wt/diff-trees f-from f-to)
         changed (sort (concat (:added summary) (:modified summary) (:deleted summary)))
         patches (mapv (fn [p]
                         (let [old-s (when-let [o (:oid (get f-from p))] (obj/read-blob-string store o))
                               new-s (when-let [o (:oid (get f-to p))]   (obj/read-blob-string store o))
                               def-changes
                               (when (wt/structural-file? p)
                                 (let [od (into {} (map (fn [d] [(str (:ns d) "/" (:name d)) (:hash d)]) (wt/extract-file-defs p old-s)))
                                       nd (into {} (map (fn [d] [(str (:ns d) "/" (:name d)) (:hash d)]) (wt/extract-file-defs p new-s)))
                                       ks (sort (distinct (concat (keys od) (keys nd))))]
                                   (vec (keep (fn [k]
                                                (let [a (get od k) b (get nd k)]
                                                  (cond
                                                    (nil? a) {:op :added :def k}
                                                    (nil? b) {:op :removed :def k}
                                                    (not= a b) {:op :modified :def k}
                                                    :else nil)))
                                              ks))))]
                           {:path p
                            :unified (m/format-unified-diff p old-s new-s)
                            :def-changes (or def-changes [])}))
                       changed)]
     {:summary summary :patches patches})))

(defn describe!
  "Set the description/message of `rev` (default `@`), auto-rebasing any descendants."
  ([repo message] (describe! repo "@" message))
  ([repo rev message]
   (snapshot! repo)
   (let [database (d/db (:conn repo))
         cid (dag/resolve-single database rev (:wc-id repo))
         ch-eid (or (dag/active-change-for-commit database cid)
                    (throw (ex-info "Target commit has no active change" {:rev rev})))
         ch (d/entity database ch-eid)
         c (d/entity database cid)
         parent-cids (dag/commit-parents database cid)]
     (rewrite-change-tx! repo ch-eid parent-cids (:commit/tree c) message
       (:change/conflicts ch) :describe
       (str "Describe " (:change/id ch) ": " (first (str/split (or message "") "\n")))))))

(defn- refresh-stat-cache! [repo]
  (let [conn (:conn repo)
        database (d/db conn)
        wc (current-wc database (:wc-id repo))
        snap (wt/snapshot-worktree! (:store repo) database (:wc-id repo) (:root repo) (:wc-eid wc) (:tree-oid wc))]
    (when (seq (:stat-tx-ops snap))
      (d/transact! conn (:stat-tx-ops snap)))))

(defn new!
  "Create a new empty working-copy change on top of `parent-revs` (default `[\"@\"]`).
   Passing multiple parent revs creates a clean merge commit with 3-way structural merge!"
  ([repo] (new! repo ["@"] ""))
  ([repo parent-revs] (new! repo parent-revs ""))
  ([repo parent-revs message]
   (snapshot! repo)
   (let [database (d/db (:conn repo))
         store (:store repo)
         wc (current-wc database (:wc-id repo))
         p-revs (if (seq parent-revs) parent-revs ["@"])
         parent-cids (mapv #(dag/resolve-single database % (:wc-id repo)) p-revs)
         [target-tree conflicts]
         (if (= 1 (count parent-cids))
           [(db/attr-value database (first parent-cids) :commit/tree) {}]
           (let [p0 (first parent-cids)
                 p1 (second parent-cids)
                 base (dag/lca database p0 p1)
                 res (m/merge-trees! store
                       (when base (db/attr-value database base :commit/tree))
                       (db/attr-value database p0 :commit/tree)
                       (db/attr-value database p1 :commit/tree))]
             [(:tree-oid res) (:conflicts res)]))
         res (create-working-change! repo (:wc-id repo) parent-cids target-tree message
               :new (str "Create new change on " (str/join ", " p-revs)))]
     (when (seq conflicts)
       (d/transact! (:conn repo)
         [{:db/id (:change-eid res) :change/conflict? true :change/conflicts conflicts}]))
     (when (not= target-tree (:tree-oid wc))
       (let [cur-files (obj/walk-tree store (:tree-oid wc))]
         (wt/materialize-tree! store (:root repo) cur-files target-tree))
       (refresh-stat-cache! repo))
     (assoc res :conflicts (vec (keys conflicts))))))

(defn bookmark-set!
  "Create or move a local bookmark `name` to `rev` (default `@`) in Datom."
  ([repo bm-name] (bookmark-set! repo bm-name "@" true))
  ([repo bm-name rev] (bookmark-set! repo bm-name rev true))
  ([repo bm-name rev snap?]
   (when snap? (snapshot! repo))
   (let [conn (:conn repo)
         database (d/db conn)
         cid (dag/resolve-single database rev (:wc-id repo))
         oid (db/attr-value database cid :commit/oid)
         rname (if (str/starts-with? bm-name "refs/") bm-name (str "refs/heads/" bm-name))]
     (d/transact! conn
       [{:db/id -1 :ref/name rname :ref/target cid :ref/kind :bookmark :ref/remote ""}
        (op-tx-meta :bookmark-set (str "Set bookmark " bm-name " -> " (subs oid 0 10))
                    (current-actor (:root repo)) {:bookmark bm-name :oid oid})])
     {:bookmark bm-name :ref rname :oid oid})))

(defn bookmark-delete! [repo bm-name]
  (let [conn (:conn repo)
        database (d/db conn)
        rname (if (str/starts-with? bm-name "refs/") bm-name (str "refs/heads/" bm-name))
        reid (ffirst (d/q '[:find ?r :in $ ?n :where [?r :ref/name ?n]] database rname))]
    (when-not reid
      (throw (ex-info (str "Unknown bookmark: " bm-name) {:bookmark bm-name})))
    (d/transact! conn
      [[:db/retractEntity reid]
       (op-tx-meta :bookmark-delete (str "Delete bookmark " bm-name)
                   (current-actor (:root repo)) {:bookmark bm-name})])
    {:deleted bm-name}))

(defn bookmarks [repo]
  (let [database (d/db (:conn repo))]
    (vec (sort-by :name
           (mapv (fn [[rname kind oid]]
                   {:name (cond
                            (str/starts-with? rname "refs/heads/") (subs rname 11)
                            (str/starts-with? rname "refs/remotes/") (subs rname 13)
                            (str/starts-with? rname "refs/tags/") (subs rname 10)
                            :else rname)
                    :ref rname
                    :kind kind
                    :oid oid})
                 (d/q '[:find ?n ?k ?oid
                        :where [?r :ref/name ?n]
                               [?r :ref/kind ?k]
                               [?r :ref/target ?c]
                               [?c :commit/oid ?oid]]
                      database))))))

(defn commit!
  "Describe `@` with `message`, advance the active default branch bookmark (`main`,
   or `.git/HEAD`'s symbolic branch if present) when it points at `@-`, and start a
   fresh `@` change on top — zero `.git/` I/O on the hot path!"
  [repo message]
  (let [desc (describe! repo "@" message)
        database (d/db (:conn repo))
        wc (current-wc database (:wc-id repo))
        p-cids (set (dag/commit-parents database (:commit-eid wc)))
        head-sym (when (ec.io.files/file? (str (:git-dir repo) "/HEAD"))
                   (:symbolic (refs/read-head (:git-dir repo))))
        active-ref (if (and head-sym (str/starts-with? head-sym "refs/heads/"))
                     head-sym
                     "refs/heads/main")
        active-target (ffirst (d/q '[:find ?t
                                     :in $ ?n
                                     :where [?r :ref/name ?n]
                                            [?r :ref/target ?t]]
                                   database active-ref))]
    ;; Advance active branch ONLY if it doesn't exist yet OR sits directly on `@-`!
    ;; Never hijack pinned bookmarks (e.g. `fork`, `base`, `v1`) when branching off them.
    (when (or (nil? active-target) (contains? p-cids active-target))
      (bookmark-set! repo active-ref "@" false))
    ;; Create fresh `@` on top without redundantly re-scanning the entire working tree!
    (let [db2 (d/db (:conn repo))
          wc2 (current-wc db2 (:wc-id repo))
          nxt (create-working-change! repo (:wc-id repo) [(:commit-eid wc2)] (:tree-oid wc2) ""
                :new "Create new change after commit")]
      {:committed (:new-oid desc)
       :change-id (:change-id desc)
       :next-change (:change-id nxt)})))

(defn edit!
  "Switch working copy `@` to edit existing revision `rev`, updating only changed files on disk."
  [repo rev]
  (snapshot! repo)
  (let [conn (:conn repo)
        store (:store repo)
        database (d/db conn)
        wc (current-wc database (:wc-id repo))
        target-cid (dag/resolve-single database rev (:wc-id repo))
        target-ch (or (dag/active-change-for-commit database target-cid)
                      (throw (ex-info "Revision has no active change" {:rev rev})))
        target-tree (db/attr-value database target-cid :commit/tree)
        cur-files (obj/walk-tree store (:tree-oid wc))]
    (d/transact! conn
      [[:db/add (:wc-eid wc) :wc/change target-ch]
       (op-tx-meta :edit (str "Edit change " rev) (current-actor (:root repo)) {:rev rev})])
    (when (not= target-tree (:tree-oid wc))
      (wt/materialize-tree! store (:root repo) cur-files target-tree)
      (refresh-stat-cache! repo))
    {:editing (db/attr-value (d/db conn) target-ch :change/id)
     :oid (db/attr-value (d/db conn) target-cid :commit/oid)}))

(defn squash!
  "Squash `from-rev` (default `@`) into its first parent (or `into-rev`), auto-rebasing descendants."
  ([repo] (squash! repo "@" nil))
  ([repo from-rev into-rev]
   (snapshot! repo)
   (let [conn (:conn repo)
         store (:store repo)
         database (d/db conn)
         from-cid (dag/resolve-single database from-rev (:wc-id repo))
         from-ch (dag/active-change-for-commit database from-cid)
         from-c (d/entity database from-cid)
         p0-cid (first (dag/commit-parents database from-cid))
         dst-cid (if into-rev (dag/resolve-single database into-rev (:wc-id repo)) p0-cid)
         _ (when-not dst-cid (throw (ex-info "Cannot squash: revision has no parent" {:rev from-rev})))
         dst-ch (dag/active-change-for-commit database dst-cid)
         dst-c (d/entity database dst-cid)
         base-tree (when p0-cid (db/attr-value database p0-cid :commit/tree))
         merged (m/merge-trees! store base-tree (:commit/tree dst-c) (:commit/tree from-c))
         combined-msg (str/trim (str/join "\n\n" (remove str/blank? [(:commit/message dst-c) (:commit/message from-c)])))
         dst-parents (dag/commit-parents database dst-cid)
         ;; Rewrite destination with squashed tree
         rw (rewrite-change-tx! repo dst-ch dst-parents (:tree-oid merged) combined-msg
              (:conflicts merged) :squash
              (str "Squash " from-rev " into " (or into-rev "@-")))
         ;; If we squashed @ into its parent, reset @ to a clean new change on top of destination
         db2 (d/db conn)
         wc (current-wc db2 (:wc-id repo))]
     (when (= from-ch (:change-eid wc))
       (d/transact! conn [[:db/add from-ch :change/abandoned? true]])
       (let [new-dst-cid (db/attr-value db2 dst-ch :change/commit)]
         (create-working-change! repo (:wc-id repo) [new-dst-cid] (:tree-oid merged) ""
           :squash-finish "Fresh working copy after squash")))
     rw)))

(defn abandon!
  "Abandon `rev`, reparenting every active direct child (and auto-rebasing their
   descendants!) onto `rev`'s parents, and updating bookmarks & working copy."
  [repo rev]
  (snapshot! repo)
  (let [conn (:conn repo)
        store (:store repo)
        database (d/db conn)
        wc-before (current-wc database (:wc-id repo))
        cur-files (obj/walk-tree store (:tree-oid wc-before))
        cid (dag/resolve-single database rev (:wc-id repo))
        ch-eid (or (dag/active-change-for-commit database cid)
                   (throw (ex-info "Revision has no active change" {:rev rev})))
        parent-cids (dag/commit-parents database cid)
        p0-cid (first parent-cids)
        p0-tree (when p0-cid (db/attr-value database p0-cid :commit/tree))
        abandoned-tree (db/attr-value database cid :commit/tree)
        ch-id (db/attr-value database ch-eid :change/id)
        active (dag/active-commits database)
        direct-children (filterv active (dag/commit-children database cid))]
    ;; Mark target change abandoned
    (d/transact! conn
      [[:db/add ch-eid :change/abandoned? true]
       (op-tx-meta :abandon (str "Abandon change " ch-id) (current-actor (:root repo)) {:change ch-id})])
    ;; Reparent each active direct child onto `parent-cids` (removing abandoned commit's delta!)
    (doseq [child-cid direct-children]
      (let [db-now (d/db conn)
            child-ch (dag/active-change-for-commit db-now child-cid)]
        (when child-ch
          (let [child-ent (d/entity db-now child-cid)
                old-ps (dag/commit-parents db-now child-cid)
                new-ps (vec (distinct (mapcat (fn [p] (if (= p cid) parent-cids [p])) old-ps)))
                merged (m/merge-trees! store abandoned-tree p0-tree (:commit/tree child-ent))]
            (rewrite-change-tx! repo child-ch new-ps (:tree-oid merged) nil (:conflicts merged)
              :abandon-reparent (str "Reparent child after abandoning " ch-id))))))
    ;; If `@` itself was abandoned, create fresh `@` on parent; else materialize if `@` was rebased!
    (if (= ch-eid (:change-eid wc-before))
      (let [new-tree (or p0-tree (obj/write-tree! store []))]
        (create-working-change! repo (:wc-id repo) (if p0-cid [p0-cid] []) new-tree ""
          :abandon-wc "Switch working copy to parent after abandon")
        (wt/materialize-tree! store (:root repo) cur-files new-tree))
      (let [wc-after (current-wc (d/db conn) (:wc-id repo))]
        (when (not= (:tree-oid wc-before) (:tree-oid wc-after))
          (wt/materialize-tree! store (:root repo) cur-files (:tree-oid wc-after))
          (refresh-stat-cache! repo))))
    {:abandoned ch-id :reparented (count direct-children)}))

(defn rebase!
  "Rebase `source-rev` (and all its active descendants!) onto `dest-rev`.
   NEVER aborts on conflict: algebraic conflicts are recorded in Datom and materialized
   cleanly. Pass `:dry-run? true` to rehearse completely in memory using `datom/with`!"
  ([repo source-rev dest-rev] (rebase! repo source-rev dest-rev {}))
  ([repo source-rev dest-rev {:keys [dry-run?] :or {dry-run? false}}]
   (snapshot! repo)
   (let [conn (:conn repo)
         store (:store repo)
         database (d/db conn)
         src-cid (dag/resolve-single database source-rev (:wc-id repo))
         dst-cid (dag/resolve-single database dest-rev (:wc-id repo))
         src-ch (or (dag/active-change-for-commit database src-cid)
                    (throw (ex-info "Source revision has no active change" {:source source-rev})))
         _ (when (dag/ancestor? database src-cid dst-cid)
             (throw (ex-info "Cannot rebase a revision onto its own descendant" {:source source-rev :dest dest-rev})))
         src-c (d/entity database src-cid)
         old-p0 (first (dag/commit-parents database src-cid))
         old-p0-tree (when old-p0 (db/attr-value database old-p0 :commit/tree))
         dst-tree (db/attr-value database dst-cid :commit/tree)
         merged (m/merge-trees! store old-p0-tree dst-tree (:commit/tree src-c))]
     (if dry-run?
       ;; Speculative dry-run via Datom `with` — ZERO commit, ZERO disk writes!
       (let [desc-all (disj (dag/descendants database [src-cid]) src-cid)
             spec-report (d/with conn [{:db/id src-ch
                                        :change/conflict? (boolean (seq (:conflicts merged)))
                                        :change/conflicts (:conflicts merged)}])]
         {:dry-run? true
          :source (db/attr-value database src-ch :change/id)
          :dest (db/attr-value database dst-cid :commit/oid)
          :would-rebase (inc (count desc-all))
          :conflict-paths (vec (keys (:conflicts merged)))
          :clean? (empty? (:conflicts merged))
          :speculative-basis (d/basis-t (:db-after spec-report))})
       (let [wc-before (current-wc database (:wc-id repo))
             cur-files (obj/walk-tree store (:tree-oid wc-before))
             rw (rewrite-change-tx! repo src-ch [dst-cid] (:tree-oid merged) nil
                  (:conflicts merged) :rebase
                  (str "Rebase " source-rev " onto " dest-rev))
             wc-after (current-wc (d/db conn) (:wc-id repo))]
         (when (not= (:tree-oid wc-before) (:tree-oid wc-after))
           (wt/materialize-tree! store (:root repo) cur-files (:tree-oid wc-after))
           (refresh-stat-cache! repo))
         (assoc rw :conflict-paths (vec (keys (:conflicts merged)))))))))

(defn merge!
  "3-way structural + line merge of `other-rev` into `@` (creating a 2-parent merge commit)."
  [repo other-rev]
  (snapshot! repo)
  (let [database (d/db (:conn repo))
        store (:store repo)
        wc (current-wc database (:wc-id repo))
        other-cid (dag/resolve-single database other-rev (:wc-id repo))
        base-cid (dag/lca database (:commit-eid wc) other-cid)
        base-tree (when base-cid (db/attr-value database base-cid :commit/tree))
        other-tree (db/attr-value database other-cid :commit/tree)
        res (m/merge-trees! store base-tree (:tree-oid wc) other-tree)
        cur-files (obj/walk-tree store (:tree-oid wc))
        parent-cids (vec (distinct (conj (dag/commit-parents database (:commit-eid wc)) other-cid)))
        rw (rewrite-change-tx! repo (:change-eid wc) parent-cids (:tree-oid res)
             (if (str/blank? (:message wc)) (str "Merge " other-rev) (:message wc))
             (:conflicts res) :merge (str "Merge " other-rev " into @"))]
    (when (not= (:tree-oid res) (:tree-oid wc))
      (wt/materialize-tree! store (:root repo) cur-files (:tree-oid res))
      (refresh-stat-cache! repo))
    (assoc rw :conflict-paths (vec (keys (:conflicts res))))))

;; ── Operation Log & Time-Travel Undo (Powered by Datom `as-of`!) ────────────

(defn op-log
  "List Datom operation transactions (`:op/kind` on `:db/current-tx`), newest first."
  ([repo] (op-log repo 25))
  ([repo limit]
   (let [database (d/db (:conn repo))
         rows (d/q '[:find ?tx ?kind ?summary ?actor ?at
                     :where [?tx :op/kind ?kind]
                            [?tx :op/summary ?summary]
                            [?tx :op/actor ?actor]
                            [?tx :db/txInstant ?at]]
                   database)]
     (vec (take (or limit 25)
            (mapv (fn [[tx kind summary actor at]]
                    {:tx tx :kind kind :summary summary :actor actor :at at})
                  (sort-by #(- (first %)) rows)))))))

(defn op-restore!
  "Restore the entire repository state (changes, bookmarks, working copy) to Datom
   transaction `target-tx` using `datom/as-of` — non-destructive (itself recorded in op log!)."
  [repo target-tx]
  (let [conn (:conn repo)
        store (:store repo)
        now-db (d/db conn)
        past-db (d/as-of now-db target-tx)
        wc-now (current-wc now-db (:wc-id repo))
        wc-past (or (current-wc past-db (:wc-id repo))
                    (throw (ex-info (str "No workspace state exists at tx " target-tx) {:tx target-tx})))
        ;; Reconstruct change pointers & bookmark targets from past-db
        past-changes (d/q '[:find ?ch ?cid ?ab ?cf
                            :where [?ch :change/commit ?cid]
                                   [?ch :change/abandoned? ?ab]
                                   [?ch :change/conflict? ?cf]]
                          past-db)
        ch-ops (vec (mapcat (fn [[ch cid ab cf]]
                              (let [confs (or (db/attr-value past-db ch :change/conflicts) {})]
                                [[:db/add ch :change/commit cid]
                                 [:db/add ch :change/abandoned? ab]
                                 [:db/add ch :change/conflict? cf]
                                 [:db/add ch :change/conflicts confs]]))
                            past-changes))
        ;; Restore bookmarks
        past-bms (into {} (d/q '[:find ?n ?c :where [?r :ref/name ?n] [?r :ref/kind :bookmark] [?r :ref/target ?c]] past-db))
        now-bms  (into {} (d/q '[:find ?n ?r :where [?r :ref/name ?n] [?r :ref/kind :bookmark]] now-db))
        bm-ops (reduce (fn [ops [rname reid]]
                         (if-let [pc (get past-bms rname)]
                           (conj ops [:db/add reid :ref/target pc])
                           (conj ops [:db/retractEntity reid])))
                       []
                       (seq now-bms))
        bm-add-ops (reduce (fn [ops [rname pc]]
                             (if (contains? now-bms rname)
                               ops
                               (conj ops {:db/id (- -900 (count ops)) :ref/name rname :ref/target pc :ref/kind :bookmark :ref/remote ""})))
                           bm-ops
                           (seq past-bms))
        wc-op [:db/add (:wc-eid wc-now) :wc/change (:change-eid wc-past)]
        all-ops (conj (into (conj ch-ops wc-op) bm-add-ops)
                      (op-tx-meta :op-restore (str "Restore repository to tx " target-tx)
                                  (current-actor (:root repo)) {:target-tx target-tx}))]
    (d/transact! conn all-ops)
    ;; Materialize restored working tree
    (let [cur-files (obj/walk-tree store (:tree-oid wc-now))]
      (when (not= (:tree-oid wc-now) (:tree-oid wc-past))
        (wt/materialize-tree! store (:root repo) cur-files (:tree-oid wc-past))
        (refresh-stat-cache! repo)))
    {:restored-to target-tx
     :change-id (:change-id wc-past)
     :commit-oid (:commit-oid wc-past)}))

(defn undo!
  "Undo the most recent mutating operation using Datom's native operation log."
  [repo]
  (let [ops (remove #(= :snapshot (:kind %)) (op-log repo 20))]
    (when (< (count ops) 2)
      (throw (ex-info "Nothing to undo (at initial operation)" {})))
    (let [prev-tx (:tx (second ops))]
      (op-restore! repo prev-tx))))

;; ── Multi-Agent / Multi-Workspace Support ───────────────────────────────────

(defn workspace-add!
  "Create an additional independent workspace `ws-id` at directory `ws-dir` starting
   at `rev` (default `@-`), sharing the same Datom graph & Git object store!"
  ([repo ws-id ws-dir] (workspace-add! repo ws-id ws-dir "@"))
  ([repo ws-id ws-dir rev]
   (snapshot! repo)
   (let [conn (:conn repo)
         store (:store repo)
         database (d/db conn)
         abs-dir (normalize-path ws-dir)
         parent-cid (dag/resolve-single database rev (:wc-id repo))
         tree-oid (db/attr-value database parent-cid :commit/tree)]
     (ec.io.files/mkdir-p abs-dir)
     (wt/materialize-tree! store abs-dir {} tree-oid)
     (let [ws-repo (assoc repo :root abs-dir :wc-id ws-id)
           res (create-working-change! ws-repo ws-id [parent-cid] tree-oid ""
                 :workspace-add (str "Add workspace " ws-id " at " abs-dir))]
       (assoc res :workspace ws-id :root abs-dir)))))

(defn workspace-list [repo]
  (let [database (d/db (:conn repo))]
    (vec (sort-by :id
           (mapv (fn [[wid root ch-id oid]]
                   {:id wid :root root :change-id ch-id :oid oid})
                 (d/q '[:find ?wid ?root ?chid ?oid
                        :where [?w :wc/id ?wid]
                               [?w :wc/root ?root]
                               [?w :wc/change ?ch]
                               [?ch :change/id ?chid]
                               [?ch :change/commit ?c]
                               [?c :commit/oid ?oid]]
                      database))))))

;; ── Verification Attestations & Datalog Queries ─────────────────────────────

(defn attest!
  "Attach a structured verification/proof fact (`:tests`, `:verify-deep`, `:smell`, `:review`)
   directly onto commit `rev` (default `@`) in Datom."
  ([repo kind status] (attest! repo "@" kind status ""))
  ([repo rev kind status detail]
   (snapshot! repo)
   (let [conn (:conn repo)
         database (d/db conn)
         cid (dag/resolve-single database rev (:wc-id repo))
         oid (db/attr-value database cid :commit/oid)
         k (keyword (str/replace (name kind) #"^:" ""))
         st (keyword (str/replace (name status) #"^:" ""))
         pkey (str oid ":" (name k))]
     (d/transact! conn
       [{:db/id -1
         :proof/key pkey
         :proof/commit cid
         :proof/kind k
         :proof/status st
         :proof/detail (or detail "")}
        (op-tx-meta :attest (str "Attest " (name k) "=" (name st) " on " (subs oid 0 10))
                    (current-actor (:root repo)) {:oid oid :kind k :status st})])
     {:oid oid :kind k :status st :detail detail})))

;; ── Native Remotes (Local Bare, Plain SSH Folder, HTTP `evchub`, Opt-In Git)

(defn remote-add!
  "Register or update a named remote (`origin`, `hub`, etc.) in Datom."
  [repo rname url]
  (let [spec (proto/parse-remote-url url)
        kind (if (= :git (:transport spec)) :git :evc)]
    (d/transact! (:conn repo)
      [{:db/id -1
        :remote/name rname
        :remote/url (str url)
        :remote/kind kind}
       (op-tx-meta :remote-add (str "Set remote " rname " -> " url)
                   (current-actor (:root repo)) {:name rname :url url :kind kind})])
    {:name rname :url (str url) :kind kind :transport (:transport spec)}))

(defn remote-remove! [repo rname]
  (let [database (d/db (:conn repo))
        reid (ffirst (d/q '[:find ?r :in $ ?n :where [?r :remote/name ?n]] database rname))]
    (when-not reid
      (throw (ex-info (str "Unknown remote: " rname) {:remote rname})))
    (d/transact! (:conn repo)
      [[:db/retractEntity reid]
       (op-tx-meta :remote-remove (str "Remove remote " rname)
                   (current-actor (:root repo)) {:name rname})])
    {:removed rname}))

(defn remotes [repo]
  (let [database (d/db (:conn repo))]
    (vec (sort-by :name
           (mapv (fn [[n u k]] {:name n :url u :kind k})
                 (d/q '[:find ?n ?u ?k
                        :where [?r :remote/name ?n]
                               [?r :remote/url ?u]
                               [?r :remote/kind ?k]]
                      database))))))

(defn- resolve-remote [repo name-or-url]
  (let [database (d/db (:conn repo))
        target (or name-or-url "origin")
        found (ffirst (d/q '[:find ?u :in $ ?n :where [?r :remote/name ?n] [?r :remote/url ?u]] database target))]
    (if found
      {:name target :url found :spec (proto/parse-remote-url found)}
      (if (some? name-or-url)
        {:name "origin" :url name-or-url :spec (proto/parse-remote-url name-or-url)}
        nil))))

(defn clone!
  "Clone a native `evc` remote (local folder, plain SSH folder `user@host:/path`,
   or `evchub` HTTP URL) into `dest-dir` — pure Datom SHA-256, zero `.git/`!"
  ([url dest-dir] (clone! url dest-dir {}))
  ([url dest-dir _opts]
   (let [res (init! dest-dir {:git? false})
         r (:repo res)]
     (remote-add! r "origin" url)
     (let [fetched (proto/fetch-from-remote! r "origin" url)
           database (d/db (:conn r))
           refs (:refs fetched)
           ;; Create local bookmarks matching remote `refs/heads/*`
           head-ref (or (when (contains? refs "refs/heads/main") "refs/heads/main")
                        (first (sort (filter #(str/starts-with? % "refs/heads/") (keys refs)))))]
       (doseq [[rname oid] (seq refs)]
         (when (str/starts-with? rname "refs/heads/")
           (when-let [cid (dag/commit-by-oid database oid)]
             (d/transact! (:conn r)
               [{:db/id -1 :ref/name rname :ref/target cid :ref/kind :bookmark :ref/remote ""}]))))
       (when head-ref
         (let [tip-oid (get refs head-ref)
               db2 (d/db (:conn r))
               old-wc (current-wc db2 "default")
               tip-cid (dag/commit-by-oid db2 tip-oid)
               tip-tree (db/attr-value db2 tip-cid :commit/tree)]
           (when old-wc
             (d/transact! (:conn r) [[:db/add (:change-eid old-wc) :change/abandoned? true]]))
           (create-working-change! r "default" [tip-cid] tip-tree ""
             :clone (str "Cloned " url " at " head-ref))
           (wt/materialize-tree! (:store r) (:root r) {} tip-tree)
           (refresh-stat-cache! r)))
       (assoc fetched :repo r :root (:root r) :head-ref head-ref)))))

(defn fetch!
  "Fetch from a native `evc` remote (local bare folder, plain SSH folder, or HTTP `evchub`)
   by default; falls back to opt-in Git wire transport when `:git? true` or remote is Git."
  ([repo] (fetch! repo []))
  ([repo args] (fetch! repo args {}))
  ([repo args {:keys [git?] :or {git? false}}]
   (let [rem (when-not git? (resolve-remote repo (first args)))]
     (if (and rem (not= :git (get-in rem [:spec :transport])))
       (proto/fetch-from-remote! repo (:name rem) (:url rem))
       (let [r (refs/git-transport! (:root repo) "fetch" args)]
         (if (:ok r)
           (assoc (import-from-git! repo {:max-commits 2000 :op-kind :fetch}) :ok true :stdout (:stdout r))
           r))))))

(defn pull!
  "Fetch from remote and advance `@` + `main` (fast-forward or 3-way structural merge!)."
  ([repo] (pull! repo []))
  ([repo args] (pull! repo args {}))
  ([repo args opts]
   (let [fetched (fetch! repo args opts)
         rem (when-not (:git? opts) (resolve-remote repo (first args)))
         rname (or (:name rem) "origin")
         track-ref (str "refs/remotes/" rname "/main")
         database (d/db (:conn repo))
         remote-cid (ffirst (d/q '[:find ?t :in $ ?n :where [?r :ref/name ?n] [?r :ref/target ?t]] database track-ref))]
     (if-not remote-cid
       fetched
       (let [wc (current-wc database (:wc-id repo))
             p0 (first (dag/commit-parents database (:commit-eid wc)))
             clean-wc? (and p0 (= (:tree-oid wc) (db/attr-value database p0 :commit/tree)))
             local-main (ffirst (d/q '[:find ?t :where [?r :ref/name "refs/heads/main"] [?r :ref/target ?t]] database))]
         (cond
           ;; Already up to date
           (= local-main remote-cid)
           (assoc fetched :action :up-to-date)

           ;; Clean fast-forward
           (and clean-wc? (or (nil? local-main) (dag/ancestor? database local-main remote-cid)))
           (let [r-tree (db/attr-value database remote-cid :commit/tree)
                 cur-files (obj/walk-tree (:store repo) (:tree-oid wc))]
             (d/transact! (:conn repo)
               [{:db/id -1 :ref/name "refs/heads/main" :ref/target remote-cid :ref/kind :bookmark :ref/remote ""}])
             (create-working-change! repo (:wc-id repo) [remote-cid] r-tree ""
               :pull-ff (str "Fast-forward main to " track-ref))
             (wt/materialize-tree! (:store repo) (:root repo) cur-files r-tree)
             (refresh-stat-cache! repo)
             (assoc fetched :action :fast-forward :oid (db/attr-value database remote-cid :commit/oid)))

           ;; Diverged -> 3-way structural merge into `@`!
           :else
           (let [mres (merge! repo track-ref)]
             (assoc fetched :action :merged :merge mres))))))))

(defn push!
  "Push bookmarks natively via Datom-to-Datom `vc.proto` (local, plain SSH folder,
   or `evchub` HTTP) with automatic conflict-free merging; uses opt-in Git wire
   transport when `:git? true` or remote is a Git URL."
  ([repo] (push! repo []))
  ([repo args] (push! repo args {}))
  ([repo args {:keys [git?] :or {git? false}}]
   (snapshot! repo)
   (let [rem (when-not git? (resolve-remote repo (first args)))]
     (if (and rem (not= :git (get-in rem [:spec :transport])))
       (let [bms (if (seq (rest args)) (vec (rest args)) [])]
         (proto/push-to-remote! repo (:name rem) (:url rem) bms))
       (do
         (export-git! repo)
         (refs/git-transport! (:root repo) "push" args))))))
