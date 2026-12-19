(ns vc.proto
  "Native Datom-to-Datom replication wire protocol (`vc.proto`).

   Speaks ONE clean zlib-compressed `term-encode` packet protocol across three
   identical transports (zero Git SHA-1 translation when both sides speak `evc`):

     1. Local bare/working folder (`/srv/repos/app.evc` or `file:///...`)
     2. Plain SSH folder (`user@host:/path/to/repo` or `ssh://user@host[:port]/path`)
        — invokes `ssh host \"evc upload-pack <path>\"` / `evc receive-pack <path>`,
        exactly like Git over SSH with ZERO daemon required on the remote server!
     3. HTTP `evchub` server (`http://host:port/<repo>` / `https://...`)
        — `POST /<repo>/evc-upload-pack` & `POST /<repo>/evc-receive-pack`.

   Replicates SHA-256 commits, trees, blobs, bookmarks, stable JJ Change IDs,
   AND Datom `:proof/*` verification attestations natively — with automatic
   conflict-free structural merging on concurrent pushes!"
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.db :as db]
            [datom.store.durable :as disk]
            [vc.schema :as schema]
            [vc.store :as store]
            [vc.dag :as dag]
            [vc.merge :as m]
            [vc.worktree :as wt]))

;; ── Wire Framing (zlib + Base64 over term-encode) ───────────────────────────

(def ^:private WIRE-PREFIX "EVC1:")

(defn encode-packet
  "Encode an Enchant map `payload` into a compact, binary-safe wire string."
  [payload]
  (let [raw (ec.data.bytes/term-encode payload)
        compressed (ec.data.bytes/zlib-compress raw)]
    (str WIRE-PREFIX (Base/encode64 compressed))))

(defn decode-packet
  "Decode a framed `EVC1:` wire string back into an Enchant map."
  [s]
  (let [trimmed (str/trim (str (or s "")))]
    (when-not (str/starts-with? trimmed WIRE-PREFIX)
      (throw (ex-info (str "Invalid evc wire packet (expected EVC1: prefix, got: "
                           (subs trimmed 0 (min 80 (count trimmed))) ")")
                      {:raw (subs trimmed 0 (min 200 (count trimmed)))})))
    (let [b64 (subs trimmed (count WIRE-PREFIX))
          compressed (Base/decode64! b64)
          raw (ec.data.bytes/zlib-uncompress compressed)]
      (ec.data.bytes/term-decode raw))))

;; ── Remote URL Parsing (Local, SSH, HTTP `evchub`, Legacy Git) ──────────────

(defn parse-remote-url
  "Classify `url` into `{:transport :local | :ssh | :http | :git ...}`."
  [url]
  (let [u (str/trim (str url))]
    (cond
      (str/starts-with? u "git+")
      {:transport :git :url (subs u 4)}

      (or (str/starts-with? u "http://") (str/starts-with? u "https://"))
      (if (str/ends-with? u ".git")
        {:transport :git :url u}
        {:transport :http :url (if (str/ends-with? u "/") (subs u 0 (dec (count u))) u)})

      (str/starts-with? u "ssh://")
      (let [rest-u (subs u 6)
            sl (str/index-of rest-u "/")
            host-part (if sl (subs rest-u 0 sl) rest-u)
            path-part (if sl (subs rest-u sl) "/")
            colon (str/last-index-of host-part ":")
            [host port] (if colon
                          [(subs host-part 0 colon) (subs host-part (inc colon))]
                          [host-part nil])]
        (if (str/ends-with? path-part ".git")
          {:transport :git :url u}
          {:transport :ssh :host host :port port :path path-part :url u}))

      (str/starts-with? u "file://")
      (let [p (subs u 7)]
        (if (str/ends-with? p ".git")
          {:transport :git :url u}
          {:transport :local :path p :url u}))

      ;; SCP-style SSH folder: `user@host:/path/to/repo` or `host:path/to/repo`
      (and (str/includes? u ":")
           (not (str/starts-with? u "/"))
           (not (str/starts-with? u "./"))
           (not (str/starts-with? u "../")))
      (let [idx (str/index-of u ":")
            host (subs u 0 idx)
            path (subs u (inc idx))]
        (if (str/ends-with? path ".git")
          {:transport :git :url u}
          {:transport :ssh :host host :port nil :path path :url u}))

      :else
      (if (and (ec.io.files/dir? (str u "/objects"))
               (ec.io.files/file? (str u "/HEAD"))
               (not (ec.io.files/dir? (str u "/.evc")))
               (not (ec.io.files/dir? (str u "/db"))))
        {:transport :git :url u}
        {:transport :local :path u :url u}))))

(defn- shell-quote [s]
  (str "'" (str/replace (str s) "'" "'\"'\"'") "'"))

;; ── Repo Directory Resolution (supports both bare & non-bare `.evc/` repos) ─

(defn resolve-evc-dir
  "Return the `.evc` storage directory for either a bare repo (`dir/db`) or
   a regular repo (`dir/.evc`)."
  [dir]
  (let [p (str (ec.io.files/expand-path dir))
        p (if (and (> (count p) 1) (str/ends-with? p "/")) (subs p 0 (dec (count p))) p)]
    (cond
      (ec.io.files/dir? (str p "/.evc")) (str p "/.evc")
      (or (ec.io.files/dir? (str p "/db"))
          (ec.io.files/dir? (str p "/blobs"))) p
      :else (str p "/.evc"))))

(defn open-raw-repo
  "Open bare or non-bare `evc` Datom + native SHA-256 store at `dir`."
  [dir]
  (let [evc-dir (resolve-evc-dir dir)]
    (when-not (ec.io.files/dir? (str evc-dir "/db"))
      (throw (ex-info (str "Not an evc repository: " dir) {:dir dir :evc-dir evc-dir})))
    {:root dir
     :evc-dir evc-dir
     :store (store/open evc-dir)
     :conn (d/connect-with (disk/open (str evc-dir "/db") {:layout :paged-ranges}) schema/schema)}))

(defn close-raw-repo! [r]
  (when-let [c (:conn r)] (d/close! c))
  true)

;; ── Pack / Unpack Helpers (Native SHA-256 Objects + Datom Change IDs & Proofs)

(defn list-local-refs
  "Return `{ref-name commit-oid}` for all local bookmarks and tags in `database`."
  [database]
  (into {}
        (d/q '[:find ?n ?oid
               :where [?r :ref/name ?n]
                      [?r :ref/kind ?k]
                      [(contains? #{:bookmark :tag} ?k)]
                      [?r :ref/target ?c]
                      [?c :commit/oid ?oid]]
             database)))

(defn- collect-tree-and-blobs!
  "Recursively collect all tree entries & raw blobs under `tree-oid` not already in `seen-trees`."
  [st tree-oid seen-trees-atom trees-atom blobs-atom]
  (when (and tree-oid (not (contains? @seen-trees-atom tree-oid)))
    (swap! seen-trees-atom conj tree-oid)
    (let [entries (or (store/read-tree st tree-oid) [])]
      (swap! trees-atom assoc tree-oid entries)
      (doseq [{:keys [type oid]} entries]
        (if (= type :tree)
          (collect-tree-and-blobs! st oid seen-trees-atom trees-atom blobs-atom)
          (when-not (contains? @blobs-atom oid)
            (when-let [raw (store/read-blob st oid)]
              (swap! blobs-atom assoc oid raw))))))))

(defn pack-delta
  "Build a native Datom delta pack containing all commits reachable from `tip-oids`
   not present in `have-oids` (a set of 64-char SHA-256 commit OIDs), plus their
   trees, blobs, stable Change IDs, and `:proof/*` verification attestations."
  [database st tip-oids have-oids]
  (let [have (set (or have-oids #{}))
        ;; Also mark trees already present in `have` commits as seen so we skip unchanged subtrees!
        seen-trees (atom (reduce (fn [acc hoid]
                                   (if-let [cid (dag/commit-by-oid database hoid)]
                                     (if-let [toid (db/attr-value database cid :commit/tree)]
                                       (conj acc toid)
                                       acc)
                                     acc))
                                 #{}
                                 have))
        ;; BFS from tip-oids stopping at `have`
        missing-cids (loop [q (vec (keep #(dag/commit-by-oid database %) (distinct (remove nil? tip-oids))))
                            vis #{}
                            out []]
                       (if (empty? q)
                         out
                         (let [cid (peek q) q2 (pop q)
                               oid (when cid (db/attr-value database cid :commit/oid))]
                           (if (or (nil? cid) (contains? vis cid) (contains? have oid))
                             (recur q2 (conj vis cid) out)
                             (let [ps (dag/commit-parents database cid)]
                               (recur (into q2 (remove vis ps)) (conj vis cid) (conj out cid)))))))
        ordered (dag/topo-sort-oldest-first database missing-cids)
        trees-atom (atom {})
        blobs-atom (atom {})
        commits (mapv (fn [cid]
                        (let [c (d/entity database cid)
                              ch-eid (dag/active-change-for-commit database cid)
                              ch-id (when ch-eid (db/attr-value database ch-eid :change/id))]
                          (collect-tree-and-blobs! st (:commit/tree c) seen-trees trees-atom blobs-atom)
                          {:oid (:commit/oid c)
                           :tree (:commit/tree c)
                           :parents (vec (or (:commit/parent-oids c) []))
                           :author (or (:commit/author c) "")
                           :committer (or (:commit/committer c) "")
                           :time (or (:commit/time c) 0)
                           :message (or (:commit/message c) "")
                           :change-id ch-id}))
                      ordered)
        cid-set (set ordered)
        proofs (if (empty? cid-set)
                 []
                 (vec (keep (fn [[c k st-kw detail]]
                              (when (contains? cid-set c)
                                {:commit-oid (db/attr-value database c :commit/oid)
                                 :kind k
                                 :status st-kw
                                 :detail (or detail "")}))
                            (d/q '[:find ?c ?k ?st ?d
                                   :where [?p :proof/commit ?c]
                                          [?p :proof/kind ?k]
                                          [?p :proof/status ?st]
                                          [?p :proof/detail ?d]]
                                 database))))]
    {:commits commits
     :trees @trees-atom
     :blobs @blobs-atom
     :proofs proofs}))

(defn- ingest-pack!
  "Write blobs/trees/commits/changes/proofs from a wire pack into `conn` + `st`
   in ONE atomic Datom transaction. Returns `{:imported-commits n :oid->cid map}`."
  [conn st {:keys [commits trees blobs proofs]}]
  ;; 1. Persist native blobs & trees into content-addressed store
  (doseq [[_oid raw] (seq blobs)]
    (store/write-blob! st raw))
  (doseq [[_toid entries] (seq trees)]
    (store/write-tree! st entries))
  ;; 2. Persist commit objects & transact missing commits + changes + proofs into Datom
  (let [database (d/db conn)
        [commit-ops oid->id _oid->gen imported-cnt]
        (reduce
          (fn [[ops o2id o2gen cnt] c]
            (let [oid (:oid c)]
              (if-let [existing (or (get o2id oid) (dag/commit-by-oid database oid))]
                [ops (assoc o2id oid existing) o2gen cnt]
                (let [_ (store/write-commit! st {:tree (:tree c)
                                                 :parents (:parents c)
                                                 :author (:author c)
                                                 :committer (:committer c)
                                                 :time (:time c)
                                                 :message (:message c)})
                      tid (- -10 cnt)
                      p-ids (vec (keep #(or (get o2id %) (dag/commit-by-oid database %)) (:parents c)))
                      p-gens (mapv (fn [p]
                                     (or (get o2gen p)
                                         (when-let [pe (dag/commit-by-oid database p)]
                                           (dag/commit-gen database pe))
                                         0))
                                   (:parents c))
                      gen (if (seq p-gens) (inc (apply max p-gens)) 1)
                      p0-tree (when-let [p0 (first (:parents c))]
                                (when-let [pc (store/read-commit st p0)] (:tree pc)))
                      raw-ch (wt/changed-paths-between-trees st p0-tree (:tree c))
                      changed (when (and (seq raw-ch) (<= (count raw-ch) 512)) raw-ch)
                      ch-id (or (:change-id c) (schema/change-id-for-oid oid))
                      existing-ch (ffirst (d/q '[:find ?ch :in $ ?cid :where [?ch :change/id ?cid]] database ch-id))
                      ch-tid (or existing-ch (- -100000 cnt))
                      c-map (cond-> {:db/id tid
                                     :commit/oid oid
                                     :commit/tree (:tree c)
                                     :commit/parent-oids (vec (:parents c))
                                     :commit/author (or (:author c) "")
                                     :commit/committer (or (:committer c) "")
                                     :commit/time (or (:time c) 0)
                                     :commit/message (or (:message c) "")
                                     :commit/gen gen}
                              (seq p-ids) (assoc :commit/parents p-ids)
                              (seq changed) (assoc :commit/changed-paths changed))
                      ch-map {:db/id ch-tid
                              :change/id ch-id
                              :change/commit tid
                              :change/abandoned? false
                              :change/conflict? false}
                      struct-paths (filterv wt/structural-file? (or changed []))
                      def-ops (if (seq struct-paths)
                                (let [files (store/walk-tree st (:tree c))
                                      dtid (atom (- -200000 (* cnt 1000)))]
                                  (vec (mapcat (fn [p]
                                                 (when-let [boid (:oid (get files p))]
                                                   (when-let [src (store/read-blob-string st boid)]
                                                     (mapv (fn [{:keys [ns name kind hash]}]
                                                             {:db/id (swap! dtid dec)
                                                              :def/key (str oid ":" p ":" ns "/" name)
                                                              :def/commit tid
                                                              :def/path p
                                                              :def/ns ns
                                                              :def/name name
                                                              :def/kind kind
                                                              :def/hash hash})
                                                           (wt/extract-file-defs p src)))))
                                               struct-paths)))
                                [])]
                  [(into (conj ops c-map ch-map) def-ops)
                   (assoc o2id oid tid)
                   (assoc o2gen oid gen)
                   (inc cnt)]))))
          [[] {} {} 0]
          (or commits []))
        proof-ops
        (vec (keep-indexed
               (fn [i {:keys [commit-oid kind status detail]}]
                 (when-let [cid (or (get oid->id commit-oid) (dag/commit-by-oid database commit-oid))]
                   {:db/id (- -500000 i)
                    :proof/key (str commit-oid ":" (name kind))
                    :proof/commit cid
                    :proof/kind kind
                    :proof/status status
                    :proof/detail (or detail "")}))
               (or proofs [])))
        all-ops (into commit-ops proof-ops)]
    (when (seq all-ops)
      (d/transact! conn all-ops))
    {:imported-commits imported-cnt
     :imported-proofs (count proof-ops)}))

;; ── Server-Side Handlers (`upload-pack` & `receive-pack`) ───────────────────

(defn handle-upload-pack
  "Handle a native `evc` `:upload-pack` (or `:ls-refs`) request against open `repo`."
  [repo req]
  (let [database (d/db (:conn repo))
        st (:store repo)
        refs (list-local-refs database)]
    (if (= :ls-refs (:op req))
      {:v 1 :ok true :refs refs}
      (let [wants (:wants req)
            tip-oids (if (or (nil? wants) (= wants :all))
                       (vec (vals refs))
                       (vec (keep #(get refs %) wants)))
            pack (pack-delta database st tip-oids (:have req))]
        (assoc pack :v 1 :ok true :refs refs)))))

(defn handle-receive-pack
  "Handle a native `evc` `:receive-pack` push request against open `repo`.
   Supports fast-forward AND automatic conflict-free 3-way structural merging
   when another pusher advanced the same branch concurrently!"
  [repo req]
  (let [conn (:conn repo)
        st (:store repo)
        ing (ingest-pack! conn st req)
        updates (or (:updates req) {})
        database (d/db conn)
        results
        (reduce
          (fn [acc [rname {:keys [new old]}]]
            (let [new-cid (dag/commit-by-oid database new)
                  cur-ref-eid (ffirst (d/q '[:find ?r :in $ ?n :where [?r :ref/name ?n]] database rname))
                  cur-cid (when cur-ref-eid (db/attr-value database cur-ref-eid :ref/target))
                  cur-oid (when cur-cid (db/attr-value database cur-cid :commit/oid))
                  kind (if (str/starts-with? rname "refs/tags/") :tag :bookmark)]
              (cond
                (nil? new-cid)
                (assoc acc rname {:status :error :reason (str "Commit missing from pack: " new)})

                ;; Fast-forward or brand-new branch!
                (or (nil? cur-cid)
                    (= cur-oid new)
                    (dag/ancestor? database cur-cid new-cid))
                (do
                  (d/transact! conn
                    [(if cur-ref-eid
                       [:db/add cur-ref-eid :ref/target new-cid]
                       {:db/id -1 :ref/name rname :ref/target new-cid :ref/kind kind :ref/remote ""})
                     {:db/id :db/current-tx
                      :op/kind :receive-pack
                      :op/summary (str "Receive push " rname " -> " (subs new 0 10))
                      :op/actor "evc-remote"
                      :op/args {:ref rname :oid new}}])
                  (assoc acc rname {:status :ok :oid new}))

                ;; Concurrent push on same branch -> attempt automatic conflict-free structural merge!
                :else
                (let [base-cid (dag/lca database cur-cid new-cid)
                      base-tree (when base-cid (db/attr-value database base-cid :commit/tree))
                      cur-tree (db/attr-value database cur-cid :commit/tree)
                      new-tree (db/attr-value database new-cid :commit/tree)
                      merged (m/merge-trees! st base-tree cur-tree new-tree)]
                  (if (seq (:conflicts merged))
                    (assoc acc rname {:status :conflict
                                      :current-oid cur-oid
                                      :paths (vec (keys (:conflicts merged)))})
                    (let [sig (store/default-signature "evc-merge" "merge@evc")
                          p-oids [cur-oid new]
                          m-oid (store/write-commit! st
                                  {:tree (:tree-oid merged)
                                   :parents p-oids
                                   :author sig
                                   :committer sig
                                   :message (str "Auto-merge concurrent push to " rname)})
                          gen (inc (max (dag/commit-gen database cur-cid) (dag/commit-gen database new-cid)))
                          raw-ch (wt/changed-paths-between-trees st cur-tree (:tree-oid merged))
                          changed (when (and (seq raw-ch) (<= (count raw-ch) 512)) raw-ch)
                          c-map (cond-> {:db/id -1
                                         :commit/oid m-oid
                                         :commit/tree (:tree-oid merged)
                                         :commit/parents [cur-cid new-cid]
                                         :commit/parent-oids p-oids
                                         :commit/author sig
                                         :commit/committer sig
                                         :commit/time (quot (ec.core.time/system-time :millisecond) 1000)
                                         :commit/message (str "Auto-merge concurrent push to " rname)
                                         :commit/gen gen}
                                  (seq changed) (assoc :commit/changed-paths changed))
                          ch-map {:db/id -2
                                  :change/id (schema/new-change-id)
                                  :change/commit -1
                                  :change/abandoned? false
                                  :change/conflict? false}]
                      (d/transact! conn
                        [c-map ch-map
                         [:db/add cur-ref-eid :ref/target -1]
                         {:db/id :db/current-tx
                          :op/kind :receive-pack-merge
                          :op/summary (str "Auto-merged concurrent push on " rname " -> " (subs m-oid 0 10))
                          :op/actor "evc-remote"
                          :op/args {:ref rname :oid m-oid :parents p-oids}}])
                      (assoc acc rname {:status :auto-merged :oid m-oid})))))))
          {}
          (seq updates))
        all-ok? (every? #(contains? #{:ok :auto-merged} (:status (val %))) results)]
    {:v 1
     :ok all-ok?
     :imported-commits (:imported-commits ing)
     :imported-proofs (:imported-proofs ing)
     :results results
     :refs (list-local-refs (d/db conn))}))

;; ── Stdin/Stdout Subprocess Entrypoints (`evc upload-pack` / `evc receive-pack`)

(defn serve-stdio!
  "Process one framed wire packet on stdin and emit the framed response on stdout.
   Used directly by SSH remotes (`ssh host \"evc upload-pack /path\"`)."
  [op repo-dir]
  (let [raw-in (ec.data.bytes/to-string (ec.io.files/read "/dev/stdin"))
        req (decode-packet raw-in)
        r (open-raw-repo repo-dir)]
    (try
      (let [resp (case op
                   :upload-pack  (handle-upload-pack r req)
                   :receive-pack (handle-receive-pack r req)
                   (throw (ex-info (str "Unknown stdio proto op: " op) {:op op})))]
        (println (encode-packet resp)))
      (finally (close-raw-repo! r)))))

;; ── Client Transport RPC (Local, SSH, HTTP `evchub`) ────────────────────────

(defn rpc-call!
  "Send `req` to parsed remote `spec` for `op` (`:upload-pack` or `:receive-pack`)
   over local folder, plain SSH folder, or HTTP `evchub`."
  [spec op req]
  (case (:transport spec)
    :local
    (let [r (open-raw-repo (:path spec))]
      (try
        (case op
          :upload-pack  (handle-upload-pack r req)
          :receive-pack (handle-receive-pack r req))
        (finally (close-raw-repo! r))))

    :ssh
    (let [ssh-cmd (or (ec.sys/env "EC_VC_SSH_COMMAND") (ec.sys/env "EVC_SSH_COMMAND") "ssh")
          evc-remote-bin (or (ec.sys/env "EC_VC_REMOTE_CMD") (ec.sys/env "EVC_REMOTE_BIN") "ec vc")
          subcmd (if (= op :upload-pack) "upload-pack" "receive-pack")
          remote-cmd (str evc-remote-bin " " subcmd " " (shell-quote (:path spec)))
          args (cond-> []
                 (:port spec) (into ["-p" (str (:port spec))])
                 true (into [(:host spec) remote-cmd]))
          wire-in (str (encode-packet req) "\n")
          [out code] (ec.sys/cmd ssh-cmd args {:stdin wire-in})]
      (when-not (zero? code)
        (throw (ex-info (str "SSH transport failed (" ssh-cmd " " (:host spec) "): " out)
                        {:exit code :out out :spec spec})))
      (decode-packet out))

    :http
    (let [endpoint (str (:url spec) (if (= op :upload-pack) "/evc-upload-pack" "/evc-receive-pack"))
          resp (ec.http/request {:method "POST"
                                 :url endpoint
                                 :headers {"content-type" "text/plain"}
                                 :body (encode-packet req)})]
      (when-not (= 200 (:status resp))
        (throw (ex-info (str "HTTP evchub error " (:status resp) " from " endpoint ": " (:body resp))
                        {:status (:status resp) :body (:body resp)})))
      (decode-packet (:body resp)))

    (throw (ex-info (str "Unsupported native evc transport: " (:transport spec)) {:spec spec}))))

;; ── High-Level Client Fetch & Push (Native Datom-to-Datom) ──────────────────

(defn fetch-from-remote!
  "Fetch missing commits, trees, blobs, Change IDs, and `:proof/*` attestations
   from native remote `url` under remote tracking prefix `remote-name` (default \"origin\")."
  [repo remote-name url]
  (let [spec (parse-remote-url url)
        conn (:conn repo)
        st (:store repo)
        database (d/db conn)
        have-oids (set (mapv first (d/q '[:find ?oid :where [?c :commit/oid ?oid]] database)))
        resp (rpc-call! spec :upload-pack {:v 1 :op :upload-pack :have have-oids :wants :all})]
    (when-not (:ok resp)
      (throw (ex-info "Remote upload-pack failed" resp)))
    (let [ing (ingest-pack! conn st resp)
          db2 (d/db conn)
          rname-prefix (str "refs/remotes/" remote-name "/")
          ref-ops
          (reduce
            (fn [ops [rname oid]]
              (if-let [cid (dag/commit-by-oid db2 oid)]
                (let [track-name (cond
                                   (str/starts-with? rname "refs/heads/")
                                   (str rname-prefix (subs rname 11))
                                   (str/starts-with? rname "refs/tags/")
                                   rname
                                   :else (str rname-prefix rname))
                      kind (if (str/starts-with? rname "refs/tags/") :tag :remote)
                      existing (ffirst (d/q '[:find ?r :in $ ?n :where [?r :ref/name ?n]] db2 track-name))]
                  (conj ops (if existing
                              [:db/add existing :ref/target cid]
                              {:db/id (- -700000 (count ops))
                               :ref/name track-name
                               :ref/target cid
                               :ref/kind kind
                               :ref/remote remote-name})))
                ops))
            []
            (seq (:refs resp)))]
      (when (seq ref-ops)
        (d/transact! conn
          (conj ref-ops {:db/id :db/current-tx
                         :op/kind :fetch-native
                         :op/summary (str "Fetched " (:imported-commits ing) " commit(s), "
                                          (count ref-ops) " ref(s) from " remote-name)
                         :op/actor "evc"
                         :op/args {:remote remote-name :url url :commits (:imported-commits ing)}})))
      {:ok true
       :transport (:transport spec)
       :imported-commits (:imported-commits ing)
       :imported-proofs (:imported-proofs ing)
       :imported-refs (count ref-ops)
       :refs (:refs resp)})))

(defn push-to-remote!
  "Push local bookmarks `bm-names` (or all local bookmarks when empty) to native
   remote `url` via Datom-to-Datom `receive-pack`. Automatically pulls back any
   server-side auto-merged commits if concurrent pushers raced on the same branch!"
  [repo remote-name url bm-names]
  (let [spec (parse-remote-url url)
        conn (:conn repo)
        st (:store repo)
        database (d/db conn)
        ;; 1. Ask remote for its current refs so we only send missing delta commits/objects!
        ls-resp (rpc-call! spec :upload-pack {:v 1 :op :ls-refs})
        remote-refs (or (:refs ls-resp) {})
        local-refs (list-local-refs database)
        selected (if (seq bm-names)
                   (into {} (keep (fn [b]
                                    (let [full (if (str/starts-with? b "refs/") b (str "refs/heads/" b))]
                                      (when-let [oid (get local-refs full)]
                                        [full oid])))
                                  bm-names))
                   local-refs)]
    (when (empty? selected)
      (throw (ex-info "No local bookmarks to push" {:requested bm-names})))
    (let [have-oids (set (vals remote-refs))
          pack (pack-delta database st (vals selected) have-oids)
          updates (into {} (map (fn [[rname oid]]
                                  [rname {:new oid :old (get remote-refs rname)}])
                                selected))
          resp (rpc-call! spec :receive-pack (assoc pack :v 1 :op :receive-pack :updates updates))
          ;; If any ref was auto-merged on the remote, fetch the merge commit back cleanly!
          any-merged? (some #(= :auto-merged (:status (val %))) (:results resp))]
      (when any-merged?
        (fetch-from-remote! repo remote-name url))
      ;; Update local remote-tracking refs for accepted pushes
      (let [db2 (d/db conn)
            track-ops
            (reduce (fn [ops [rname {:keys [status oid]}]]
                      (if (and (contains? #{:ok :auto-merged} status)
                               (str/starts-with? rname "refs/heads/"))
                        (if-let [cid (dag/commit-by-oid db2 oid)]
                          (let [tname (str "refs/remotes/" remote-name "/" (subs rname 11))
                                existing (ffirst (d/q '[:find ?r :in $ ?n :where [?r :ref/name ?n]] db2 tname))]
                            (conj ops (if existing
                                        [:db/add existing :ref/target cid]
                                        {:db/id (- -750000 (count ops))
                                         :ref/name tname
                                         :ref/target cid
                                         :ref/kind :remote
                                         :ref/remote remote-name})))
                          ops)
                        ops))
                    []
                    (seq (:results resp)))]
        (when (seq track-ops)
          (d/transact! conn track-ops)))
      {:ok (:ok resp)
       :transport (:transport spec)
       :pushed-commits (count (:commits pack))
       :results (:results resp)})))
