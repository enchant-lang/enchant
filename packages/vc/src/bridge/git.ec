(ns vc.bridge.git
  "Git Interface Boundary Bridge (`vc.bridge.git`).

   `evc` uses 100% Datom-native SHA-256 internals (zero SHA-1, zero `.git/objects`,
   zero `.git/refs/*.lock` on the hot path!). Git compatibility lives strictly at the
   edge in this module:

     - `import-from-git!`: Take over an existing Git repo or ingest `git fetch`
       objects into Datom's native SHA-256 store (caching `git-sha1 <-> evc-sha256`).
     - `export-to-git!`: Synthesize bit-exact Git SHA-1 blobs, canonical trees,
       commits, and refs ONLY for newly created commits not yet exported — passing
       `git fsck --full` so `git push`, `git pull`, GitHub, and GitLab work seamlessly!"
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.db :as db]
            [vc.schema :as schema]
            [vc.store :as store]
            [vc.internal.git.objects :as git-obj]
            [vc.internal.git.refs :as git-refs]
            [vc.dag :as dag]))

(def ^:private MAX-CHANGED-PATHS 512)

;; ── Bijection Cache (Git SHA-1 <-> Native SHA-256) in `.evc/gitmap.bin` ─────
;; Stored strictly outside Datom's hot WAL as a compact term-encoded binary sidecar
;; so cold CLI `status`/`commit` NEVER pay to replay thousands of Git SHA-1 mappings!

(defn- gitmap-path [evc-dir]
  (str evc-dir "/gitmap.bin"))

(defn- load-gitmap [evc-dir]
  (let [p (gitmap-path evc-dir)]
    (if (ec.io.files/file? p)
      (or (try (ec.data.bytes/term-decode (ec.io.files/read p)) (catch _ nil))
          {:g2e {} :e2g {}})
      {:g2e {} :e2g {}})))

(defn- save-gitmap! [evc-dir g2e e2g]
  (let [p (gitmap-path evc-dir)
        tmp (str p ".tmp." (ec.sys/pid) "." (ec.sys/unique-id))]
    (ec.io.files/mkdir-p evc-dir)
    (ec.io.files/write tmp (ec.data.bytes/term-encode {:g2e g2e :e2g e2g}))
    (ec.io.files/rename tmp p)))

(defn commit-by-git-oid [database git-oid]
  (ffirst (d/q '[:find ?c :in $ ?g :where [?c :commit/git-oid ?g]] database git-oid)))

(defn- ref-kind-and-remote [ref-name]
  (cond
    (str/starts-with? ref-name "refs/heads/")   {:kind :bookmark :remote ""}
    (str/starts-with? ref-name "refs/tags/")    {:kind :tag      :remote ""}
    (str/starts-with? ref-name "refs/remotes/")
    (let [rest-s (subs ref-name 13)
          sl (str/index-of rest-s "/")]
      {:kind :remote :remote (if sl (subs rest-s 0 sl) "")})
    :else {:kind :other :remote ""}))

;; ── 1. Git -> Datom-Native SHA-256 Importer (Takeover & Fetch) ──────────────

(defn- import-git-blob!
  "Ingest a Git SHA-1 blob into Datom-native SHA-256 store (memoized in `g2e-atom`)."
  [evc-store gstore g2e-atom new-maps-atom git-oid]
  (if-let [hit (get @g2e-atom git-oid)]
    hit
    (let [raw (or (git-obj/read-blob gstore git-oid) (ec.data.bytes/from-iolist []))
          evc-oid (store/write-blob! evc-store raw)]
      (swap! g2e-atom assoc git-oid evc-oid)
      (swap! new-maps-atom conj [git-oid evc-oid :blob])
      evc-oid)))

(defn- import-git-tree!
  "Recursively translate a Git SHA-1 tree into a native SHA-256 tree (memoized
   by Git tree OID so shared subtrees across commits are converted ONLY ONCE!)."
  [evc-store gstore g2e-atom new-maps-atom git-tree-oid]
  (if (nil? git-tree-oid)
    store/EMPTY-TREE-OID
    (if-let [hit (get @g2e-atom git-tree-oid)]
      hit
      (let [entries (or (git-obj/read-tree gstore git-tree-oid) [])
            native-entries
            (mapv (fn [{:keys [mode name oid type]}]
                    (if (= type :tree)
                      {:mode "40000" :name name :type :tree
                       :oid (import-git-tree! evc-store gstore g2e-atom new-maps-atom oid)}
                      {:mode mode :name name :type :blob
                       :oid (import-git-blob! evc-store gstore g2e-atom new-maps-atom oid)}))
                  entries)
            evc-oid (store/write-tree! evc-store native-entries)]
        (swap! g2e-atom assoc git-tree-oid evc-oid)
        (swap! new-maps-atom conj [git-tree-oid evc-oid :tree])
        evc-oid))))

(defn- collect-missing-git-commits [gstore database tip-oids max-commits]
  (loop [queue (vec (distinct (remove nil? tip-oids)))
         visited #{}
         found {}]
    (if (or (empty? queue) (>= (count found) max-commits))
      found
      (let [goid (first queue)
            rest-q (subvec queue 1)]
        (cond
          (or (nil? goid) (contains? visited goid) (some? (commit-by-git-oid database goid)))
          (recur rest-q (conj visited goid) found)

          :else
          (if-let [c (git-obj/read-commit gstore goid)]
            (let [ps (:parents c)
                  next-q (into rest-q (remove #(or (contains? visited %) (contains? found %)) ps))]
              (recur next-q (conj visited goid) (assoc found goid c)))
            (recur rest-q (conj visited goid) found)))))))

(defn- topo-order-commit-maps [found]
  (let [vis (atom #{})
        out (atom [])]
    (letfn [(visit [oid]
              (when (and (contains? found oid) (not (contains? @vis oid)))
                (swap! vis conj oid)
                (doseq [p (:parents (get found oid))]
                  (visit p))
                (swap! out conj (get found oid))))]
      (doseq [oid (keys found)]
        (visit oid))
      @out)))

(defn- changed-paths-between-native-trees
  ([evc-store tree-a tree-b] (changed-paths-between-native-trees evc-store "" tree-a tree-b))
  ([evc-store prefix tree-a tree-b]
   (if (= tree-a tree-b)
     []
     (let [am (into {} (map (fn [e] [(:name e) e]) (or (when tree-a (store/read-tree evc-store tree-a)) [])))
           bm (into {} (map (fn [e] [(:name e) e]) (or (when tree-b (store/read-tree evc-store tree-b)) [])))
           names (sort (distinct (concat (keys am) (keys bm))))]
       (reduce
         (fn [acc nm]
           (if (> (count acc) MAX-CHANGED-PATHS)
             acc
             (let [ea (get am nm) eb (get bm nm)
                   p (if (empty? prefix) nm (str prefix "/" nm))]
               (cond
                 (= (:oid ea) (:oid eb)) acc
                 (and (or (nil? ea) (= :tree (:type ea)))
                      (or (nil? eb) (= :tree (:type eb))))
                 (into acc (changed-paths-between-native-trees evc-store p (:oid ea) (:oid eb)))
                 :else (conj acc p)))))
         []
         names)))))

(defn import-from-git!
  "Ingest Git commits, trees, blobs, and refs from `git-dir` into Datom's native
   SHA-256 store. Once imported, `evc` never needs `.git/` during everyday work!"
  ([repo] (import-from-git! repo {:max-commits 2000 :op-kind :import-git}))
  ([repo {:keys [max-commits op-kind actor] :or {max-commits 2000 op-kind :import-git actor "evc"}}]
   (let [conn (:conn repo)
         evc-store (:store repo)
         git-dir (:git-dir repo)]
     (if-not (and git-dir (ec.io.files/dir? git-dir))
       {:imported-commits 0 :imported-refs 0 :head nil :git->evc {}}
       (let [gstore (git-obj/open-store git-dir)
             database (d/db conn)
             saved-gm (load-gitmap (:evc-dir repo))
             g2e-atom (atom (:g2e saved-gm))
             new-maps-atom (atom [])
             head-info (git-refs/read-head git-dir)
             git-refs-map (git-refs/read-all-refs git-dir)
             tip-oids (distinct (remove nil? (cons (:oid head-info) (vals git-refs-map))))
             missing (collect-missing-git-commits gstore database tip-oids max-commits)
             ordered (topo-order-commit-maps missing)
             [commit-ops goid->tid goid->evc-oid goid->evc-tree goid->gen]
             (reduce
               (fn [[ops g2tid g2eoid g2etree g2gen] gc]
                 (let [goid (:oid gc)
                       tid (- -10 (count g2tid))
                       evc-tree (import-git-tree! evc-store gstore g2e-atom new-maps-atom (:tree gc))
                       parent-tids (vec (keep (fn [p] (or (get g2tid p) (commit-by-git-oid database p))) (:parents gc)))
                       parent-eoids (vec (keep (fn [p]
                                                 (or (get g2eoid p)
                                                     (when-let [pe (commit-by-git-oid database p)]
                                                       (db/attr-value database pe :commit/oid))))
                                               (:parents gc)))
                       parent-gens (mapv (fn [p]
                                           (or (get g2gen p)
                                               (when-let [pe (commit-by-git-oid database p)]
                                                 (dag/commit-gen database pe))
                                               0))
                                         (:parents gc))
                       gen (if (seq parent-gens) (inc (apply max parent-gens)) 1)
                       evc-oid (store/write-commit! evc-store
                                 {:tree evc-tree
                                  :parents parent-eoids
                                  :author (:author gc)
                                  :committer (:committer gc)
                                  :time (:time gc)
                                  :message (:message gc)})
                       p0-evc-tree (when-let [p0 (first (:parents gc))]
                                     (or (get g2etree p0)
                                         (when-let [pe (commit-by-git-oid database p0)]
                                           (db/attr-value database pe :commit/tree))))
                       raw-changed (changed-paths-between-native-trees evc-store p0-evc-tree evc-tree)
                       changed (when (and (seq raw-changed) (<= (count raw-changed) MAX-CHANGED-PATHS)) raw-changed)
                       ch-tid (- -100000 (count g2tid))
                       c-map (cond-> {:db/id tid
                                      :commit/oid evc-oid
                                      :commit/git-oid goid
                                      :commit/tree evc-tree
                                      :commit/parent-oids parent-eoids
                                      :commit/author (or (:author gc) "")
                                      :commit/committer (or (:committer gc) "")
                                      :commit/time (or (:time gc) 0)
                                      :commit/message (or (:message gc) "")
                                      :commit/gen gen}
                               (seq parent-tids) (assoc :commit/parents parent-tids)
                               (seq changed) (assoc :commit/changed-paths changed))
                       ch-map {:db/id ch-tid
                               :change/id (schema/change-id-for-oid goid)
                               :change/commit tid
                               :change/abandoned? false
                               :change/conflict? false}]
                   [(conj ops c-map ch-map)
                    (assoc g2tid goid tid)
                    (assoc g2eoid goid evc-oid)
                    (assoc g2etree goid evc-tree)
                    (assoc g2gen goid gen)]))
               [[] {} {} {} {}]
               ordered)
             ;; Sync refs
             ref-ops
             (reduce
               (fn [ops [rname groid]]
                 (if-let [target-id (or (get goid->tid groid) (commit-by-git-oid database groid))]
                   (let [existing-target (ffirst (d/q '[:find ?t :in $ ?n :where [?r :ref/name ?n] [?r :ref/target ?t]] database rname))
                         existing-goid (when existing-target (db/attr-value database existing-target :commit/git-oid))]
                     (if (= existing-goid groid)
                       ops
                       (let [{:keys [kind remote]} (ref-kind-and-remote rname)
                             tid (- -300000 (count ops))]
                         (conj ops {:db/id tid
                                    :ref/name rname
                                    :ref/target target-id
                                    :ref/kind kind
                                    :ref/remote remote}))))
                   ops))
               []
               (seq git-refs-map))
             ;; Persist tree/blob bijection cache into `.evc/gitmap.bin` (zero Datom WAL bloat!)
             all-ops (into commit-ops ref-ops)]
         (when (seq @new-maps-atom)
           (let [e2g (reduce (fn [m [g e _]] (assoc m e g)) (:e2g saved-gm) @new-maps-atom)]
             (save-gitmap! (:evc-dir repo) @g2e-atom e2g)))
         (when (seq all-ops)
           (d/transact! conn
             (conj all-ops {:db/id :db/current-tx
                            :op/kind op-kind
                            :op/summary (str "Imported " (count ordered) " commit(s) and " (count ref-ops) " ref(s) from Git")
                            :op/actor actor
                            :op/args {:commits (count ordered) :refs (count ref-ops)}})))
         {:imported-commits (count ordered)
          :imported-refs (count ref-ops)
          :head (when head-info
                  (assoc head-info :evc-oid (or (get goid->evc-oid (:oid head-info))
                                                (when-let [ce (commit-by-git-oid (d/db conn) (:oid head-info))]
                                                  (db/attr-value (d/db conn) ce :commit/oid)))))
          :git->evc @g2e-atom})))))

;; ── 2. Datom-Native SHA-256 -> Git Exporter (Push / Export-Git / Serving Git) ─

(defn- ensure-git-skeleton! [git-dir]
  (ec.io.files/mkdir-p (str git-dir "/objects/info"))
  (ec.io.files/mkdir-p (str git-dir "/objects/pack"))
  (ec.io.files/mkdir-p (str git-dir "/refs/heads"))
  (ec.io.files/mkdir-p (str git-dir "/refs/tags"))
  (when-not (ec.io.files/file? (str git-dir "/HEAD"))
    (git-refs/set-head-symbolic! git-dir "refs/heads/main"))
  (when-not (ec.io.files/file? (str git-dir "/config"))
    (ec.io.files/write (str git-dir "/config")
      "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n\tlogallrefupdates = true\n")))

(defn- export-native-blob! [evc-store gstore e2g-atom new-maps-atom evc-oid]
  (if-let [hit (get @e2g-atom evc-oid)]
    hit
    (let [raw (or (store/read-blob evc-store evc-oid) (ec.data.bytes/from-iolist []))
          git-oid (git-obj/write-blob! gstore raw)]
      (swap! e2g-atom assoc evc-oid git-oid)
      (swap! new-maps-atom conj [git-oid evc-oid :blob])
      git-oid)))

(defn- export-native-tree! [evc-store gstore e2g-atom new-maps-atom evc-tree-oid]
  (if-let [hit (get @e2g-atom evc-tree-oid)]
    hit
    (let [entries (or (store/read-tree evc-store evc-tree-oid) [])
          git-entries
          (mapv (fn [{:keys [mode name oid type]}]
                  (if (= type :tree)
                    {:mode "40000" :name name :type :tree
                     :oid (export-native-tree! evc-store gstore e2g-atom new-maps-atom oid)}
                    {:mode mode :name name :type :blob
                     :oid (export-native-blob! evc-store gstore e2g-atom new-maps-atom oid)}))
                entries)
          git-oid (git-obj/write-tree! gstore git-entries)]
      (swap! e2g-atom assoc evc-tree-oid git-oid)
      (swap! new-maps-atom conj [git-oid evc-tree-oid :tree])
      git-oid)))

(defn export-to-git!
  "Export all local bookmarks (and their unexported ancestor commits) from Datom's
   native SHA-256 store into bit-exact Git SHA-1 objects & `.git/refs/heads/*`.
   Cached via `:commit/git-oid` & `:gitmap/*` so each commit/subtree is converted ONLY ONCE!
   Passing `target-git-dir` lets you export either to `.git/` OR a standalone bare mirror.
   Opt-in: `evc` never creates or touches `.git/` until you call `export-to-git!` / `push!`."
  ([repo] (export-to-git! repo (:git-dir repo) {}))
  ([repo target-git-dir] (export-to-git! repo target-git-dir {}))
  ([repo target-git-dir {:keys [include-wc?] :or {include-wc? false}}]
   (let [git-dir (or target-git-dir (str (:root repo) "/.git"))
         fresh-git? (not (ec.io.files/dir? (str git-dir "/objects")))]
     (ensure-git-skeleton! git-dir)
     (let [conn (:conn repo)
           evc-store (:store repo)
           gstore (git-obj/open-store git-dir)
           database (d/db conn)
           ;; If exporting into a brand-new .git dir (e.g. pure evc repo opting in for the first time
           ;; or exporting to a separate mirror), do not assume prior git objects exist there!
           saved-gm (if fresh-git? {:g2e {} :e2g {}} (load-gitmap (:evc-dir repo)))
           e2g-atom (atom (:e2g saved-gm))
           new-maps-atom (atom [])
           bms (vec (d/q '[:find ?n ?c
                           :where [?r :ref/name ?n]
                                  [?r :ref/kind :bookmark]
                                  [?r :ref/target ?c]]
                         database))
           wc-cids (if include-wc?
                     (vec (mapv first (d/q '[:find ?c
                                             :where [?w :wc/change ?ch]
                                                    [?ch :change/commit ?c]]
                                           database)))
                     [])
           tip-cids (vec (distinct (concat (mapv second bms) wc-cids)))
           already-exported? (fn [c]
                               (when-not fresh-git?
                                 (when-let [goid (db/attr-value database c :commit/git-oid)]
                                   (some? (git-obj/read-commit gstore goid)))))
           ;; Walk ancestors of all tips that aren't yet in target-git-dir!
           to-export (loop [queue tip-cids seen #{} need []]
                       (if (empty? queue)
                         need
                         (let [c (peek queue) q2 (pop queue)]
                           (if (or (nil? c) (contains? seen c) (already-exported? c))
                             (recur q2 (conj seen c) need)
                             (let [ps (dag/commit-parents database c)]
                               (recur (into q2 (remove seen ps)) (conj seen c) (conj need c)))))))
           ordered (dag/topo-sort-oldest-first database to-export)
           [cid->goid commit-ops]
           (reduce
             (fn [[c2g ops] cid]
               (let [ent (d/entity database cid)
                     git-tree (export-native-tree! evc-store gstore e2g-atom new-maps-atom (:commit/tree ent))
                     p-goids (mapv (fn [p] (or (get c2g p) (db/attr-value database p :commit/git-oid)))
                                   (dag/commit-parents database cid))
                     git-oid (git-obj/write-commit! gstore
                               {:tree git-tree
                                :parents (vec (remove nil? p-goids))
                                :author (:commit/author ent)
                                :committer (:commit/committer ent)
                                :message (:commit/message ent)})]
                 [(assoc c2g cid git-oid)
                  (conj ops [:db/add cid :commit/git-oid git-oid])]))
             [{} []]
             ordered)
           all-ops commit-ops]
       (when (and (seq @new-maps-atom) (= git-dir (:git-dir repo)))
         (let [g2e (reduce (fn [m [g e _]] (assoc m g e)) (:g2e saved-gm) @new-maps-atom)]
           (save-gitmap! (:evc-dir repo) g2e @e2g-atom)))
       (when (seq all-ops)
         (d/transact! conn all-ops))
       ;; Update all local bookmark refs in target-git-dir
       (let [db2 (d/db conn)
             exported-refs
             (reduce (fn [acc [rname cid]]
                       (if-let [goid (or (get cid->goid cid) (db/attr-value db2 cid :commit/git-oid))]
                         (do (git-refs/update-ref! git-dir rname goid)
                             (assoc acc rname goid))
                         acc))
                     {}
                     bms)
             ;; Ensure HEAD points to an exported branch if present (e.g. refs/heads/main)
             head-info (git-refs/read-head git-dir)
             _ (when (and (nil? (:oid head-info)) (seq exported-refs))
                 (let [chosen (or (when (contains? exported-refs "refs/heads/main") "refs/heads/main")
                                  (first (sort (keys exported-refs))))]
                   (when chosen
                     (git-refs/set-head-symbolic! git-dir chosen))))]
         {:exported-commits (count ordered)
          :exported-refs (count exported-refs)
          :refs exported-refs
          :cid->git-oid cid->goid})))))

(defn seed-cache-from-git-index
  "Translate `.git/index` entries (`{path [mtime size mode git-oid]}`) into native
   SHA-256 stat-cache entries (`{path [mtime size mode evc-sha256]}`) using the
   `git->evc` bijection map from `import-from-git!` — ZERO re-hashing of clean files!"
  [git-dir git->evc]
  (when-let [idx (git-obj/read-git-index git-dir)]
    (reduce (fn [m [path [mt sz md goid]]]
              (if-let [eoid (get git->evc goid)]
                (assoc m path [mt sz md eoid])
                m))
            {}
            (seq idx))))
