;; dev.mcp.workbench — Polyglot Living Workspace for `dev.mcp.server`.
;;
;; Attached when `ec mcp --workbench` runs (zero `env.ec` required).
;; Exposes 7 domain-first Enchanted verbs over one living realm & ECR2 Datom DB:
;;   1. `inspect`    — File outline, structural symbol slice, repo auto-index, warm LSP refs/hover
;;   2. `change`     — Atomic WAL multi-file structural edits with auto-detected verify & rollback + undo
;;   3. `remember`   — Durable ECR2 bitemporal knowledge with human ISO effective dates
;;   4. `recall`     — Filter or Datalog-join facts, symbols, diagnostics, changes, and audit log (2D time-travel)
;;   5. `verify`     — Certified proofs, exact optimization, uKanren search, and capability-sealed sandbox
;;   6. `scratchpad` — ~12 ms living REPL (captured stdout, CL restarts, #json/#d/#time, auto .ec.org log)
;;   7. `board`      — Launch/inspect/stop the live human-friendly Workbench web UI

(ns ^:native dev.mcp.workbench
  "Domain-first polyglot cognitive workbench attached to dev.mcp.server."
  (:require [clojure.edn :as edn]
            [clojure.string :as str]
            [datom]
            [datom.store.durable :as durable]
            [datom.time :as dtime]
            [dev.mcp.workbench.env :as wb-env]
            [dev.mcp.workbench.lsp :as wb-lsp]
            [dev.mcp.workbench.view :as wb-view]
            [dev.notebook :as book]
            [dev.review :as review]
            [dev.source.change :as ch]
            [dev.source.polyglot :as poly]
            [dev.source.transaction :as tx]
            [dev.source.treesitter :as ts]
            [logic]
            [logic.proof :as proof]
            [logic.proof.query :as pquery]
            [logic.proof.term :as pterm]
            [logic.proof.value :as pval]))

;; ── Helpers ──────────────────────────────────────────────────────────────────

(defn- now-ms [] (ec.core.time/system-time :millisecond))

(defn- gen-id [prefix]
  (str prefix "-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6))))

(defn- default-state-dir [root]
  (let [home (or (try (ec.sys/env "HOME") (catch _ nil)) "/tmp")
        h (subs (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str (or root ".")))) 0 12)]
    (str home "/.cache/enchant/workbench/" h)))

(defn- resolve-under-root
  "Resolve `rel-or-abs` strictly inside `root` (fails closed on path escape)."
  [root rel-or-abs]
  (let [r-abs (ec.io.files/expand-path (or root ".") (ec.sys/cwd))
        p-str (str (or rel-or-abs ""))
        p-abs (if (str/starts-with? p-str "/")
                (ec.io.files/expand-path p-str "/")
                (ec.io.files/expand-path p-str r-abs))
        prefix (if (str/ends-with? r-abs "/") r-abs (str r-abs "/"))]
    (when-not (or (= p-abs r-abs) (str/starts-with? p-abs prefix))
      (throw (ex-info (str "path escapes workspace root: " p-str) {:path p-str :root r-abs})))
    p-abs))

(defn- parse-valid-time [v]
  (cond
    (nil? v) nil
    (int? v) v
    (string? v)
    (let [s (str/trim v)]
      (if (str/blank? s)
        nil
        (* 1000 (:from (dtime/read-iso8601 s)))))
    :else (throw (ex-info (str "invalid date/valid-time value: " (pr-str v)) {:value v}))))

(defn- build-diff-lines
  "Compute concise unified before/after diff lines for `before` -> `after`."
  [before after]
  (let [a (vec (str/split-lines (or before "")))
        b (vec (str/split-lines (or after "")))
        na (count a) nb (count b)
        pre (loop [i 0]
              (if (and (< i na) (< i nb) (= (nth a i) (nth b i)))
                (recur (inc i))
                i))
        suf (loop [i 0]
              (if (and (< (+ pre i) na) (< (+ pre i) nb)
                       (= (nth a (- na 1 i)) (nth b (- nb 1 i))))
                (recur (inc i))
                i))
        del-lines (subvec a pre (- na suf))
        add-lines (subvec b pre (- nb suf))
        ctx-before (when (> pre 0) [(str "  " (nth a (dec pre)))])
        ctx-after  (when (> suf 0) [(str "  " (nth a (- na suf)))])]
    (vec (concat [(str "@@ line " (inc pre) " @@")]
                 ctx-before
                 (mapv #(str "- " %) del-lines)
                 (mapv #(str "+ " %) add-lines)
                 ctx-after))))

;; ── Durable ECR2 Bitemporal Datom Graph (Knowledge + Code + Changes) ────────

(def ^:private workbench-schema
  [;; Knowledge facts
   {:db/ident :wb.fact/id         :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :wb.fact/entity     :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :wb.fact/attr       :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :wb.fact/value      :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/tags       :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/source     :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/confidence :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/at         :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   ;; Polyglot code graph (populated by warm LSP or dev.source.polyglot CST)
   {:db/ident :code.sym/key       :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :code.sym/file      :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :code.sym/lang      :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/name      :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :code.sym/kind      :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/line      :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/start     :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/end       :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/basis     :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/source    :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   ;; File content basis + per-file Tree-sitter call/import edges (1 datom/file, zero truncation)
   {:db/ident :wb.file/path       :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :wb.file/basis      :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.file/engine     :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.file/edges      :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   ;; Live LSP diagnostics
   {:db/ident :code.diag/key      :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :code.diag/file     :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :code.diag/line     :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :code.diag/col      :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :code.diag/severity :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :code.diag/message  :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :code.diag/source   :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   ;; Atomic multi-file change receipts (committed, blocked/auto-rolled-back, undone)
   {:db/ident :wb.tx/id           :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :wb.tx/label        :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/files        :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/status       :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/diff         :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/verify-cmd   :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/verify-out   :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/at           :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}])

(defn- open-memory! [dir memory-only?]
  (let [store (when (and (not memory-only?) (string? dir) (> (count dir) 0))
                (ec.io.files/mkdir-p dir)
                ;; Explicit :layout :paged-ranges enables true ECR2 persistent page directories.
                (durable/open dir {:layout :paged-ranges}))
        conn (if store (datom/connect-with store) (datom/connect))]
    (datom/install-schema! conn workbench-schema)
    {:conn conn :store store :dir (when store dir) :layout (if store :paged-ranges :memory)}))

(defn- close-memory! [mem]
  (when mem
    (when (:store mem)
      (durable/checkpoint! (:store mem)))
    (when (:conn mem)
      (datom/close! (:conn mem)))))

(defn- fact-row->map [ent]
  {"id"         (:wb.fact/id ent)
   "entity"     (:wb.fact/entity ent)
   "attr"       (:wb.fact/attr ent)
   "value"      (:wb.fact/value ent)
   "tags"       (vec (or (:wb.fact/tags ent) []))
   "source"     (:wb.fact/source ent)
   "confidence" (:wb.fact/confidence ent)
   "at"         (:wb.fact/at ent)})

;; ── `remember` & `recall` ────────────────────────────────────────────────────

(defn- remember-facts! [wb args]
  (let [mem (:memory wb)
        conn (:conn mem)
        raw-facts (cond
                    (vector? (get args "facts")) (get args "facts")
                    (or (get args "entity") (get args "topic") (get args "attr") (get args "key")) [args]
                    :else [])]
    (if (empty? raw-facts)
      {:ok false :error "provide 'facts' array or 'entity'+'attr'+'value'"}
      (try
        (let [now (now-ms)
              vf (parse-valid-time (or (get args "valid_from") (get args "from")))
              vt (parse-valid-time (or (get args "valid_to") (get args "to")))
              ids (atom [])
              fact-tx (vec (map-indexed
                            (fn [idx f]
                              (let [fid (or (get f "id") (gen-id "fact"))
                                    tags (vec (map str (or (get f "tags") [])))
                                    conf (let [c (get f "confidence")] (if (number? c) c 1))]
                                (swap! ids conj fid)
                                {:db/id (- -1 idx)
                                 :wb.fact/id fid
                                 :wb.fact/entity (str (or (get f "entity") (get f "topic") "general"))
                                 :wb.fact/attr (str (or (get f "attr") (get f "key") "note"))
                                 :wb.fact/value (get f "value")
                                 :wb.fact/tags tags
                                 :wb.fact/source (str (or (get f "source") "agent"))
                                 :wb.fact/confidence conf
                                 :wb.fact/at now}))
                            raw-facts))
              tx-data (if (or (some? vf) (some? vt))
                        (conj fact-tx (cond-> {:db/id :db/current-tx}
                                        (some? vf) (assoc :db.valid/from vf)
                                        (some? vt) (assoc :db.valid/to vt)))
                        fact-tx)]
          (datom/transact! conn tx-data)
          (when (:store mem) (durable/sync! (:store mem)))
          (wb-view/notify! wb)
          {:ok true
           :count (count fact-tx)
           :fact_ids @ids
           :step (datom/basis-t (datom/db conn))
           :basis_t (datom/basis-t (datom/db conn))
           :valid_from vf
           :valid_to vt
           :layout (name (:layout mem))})
        (catch e
          {:ok false :error (str e)})))))

(defn- transcript-summary [wb]
  (let [txt (if-let [p (:transcript-path wb)]
              (if (ec.io.files/exists? p) (ec.io.files/read p) @(:transcript-buf wb))
              @(:transcript-buf wb))
        doc (book/document txt)]
    {:ok true
     :kind "transcript"
     :path (:transcript-path wb)
     :basis (:basis doc)
     :cells_count (count (:cells doc))
     :cells (mapv (fn [c] {:id (:explicit-id c) :line (inc (:code-from c))
                           :defs (vec (sort (:defs c))) :balanced? (:balanced? c)})
                  (:cells doc))}))

(defn- recall-memory [wb args]
  (try
    (let [kind (str (or (get args "kind") "facts"))]
      (if (= kind "transcript")
        (transcript-summary wb)
        (let [base-db (datom/db (:conn (:memory wb)))
              as-of-t (or (get args "as_of") (get args "step"))
              valid-t (parse-valid-time (or (get args "on") (get args "valid_at")))
              db1 (if (int? as-of-t) (datom/as-of base-db as-of-t) base-db)
              db (if (some? valid-t) (datom/valid-at db1 valid-t) db1)
              raw-q (or (get args "datalog") (get args "query"))]
          (cond
            (and (string? raw-q) (> (count (str/trim raw-q)) 0))
            (let [rows (vec (datom/q (edn/read-string raw-q) db))]
              {:ok true :mode "datalog" :step (datom/basis-t db) :basis_t (datom/basis-t db)
               :valid_at valid-t :count (count rows) :rows rows})

            (= kind "stats")
            (let [file-eids (mapv first (datom/q '[:find ?e :where [?e :wb.file/path _]] db))
                  sym-eids  (mapv first (datom/q '[:find ?e :where [?e :code.sym/key _]] db))
                  fact-eids (mapv first (datom/q '[:find ?e :where [?e :wb.fact/id _]] db))
                  tx-eids   (mapv first (datom/q '[:find ?e :where [?e :wb.tx/id _]] db))
                  diag-eids (mapv first (datom/q '[:find ?e :where [?e :code.diag/key _]] db))
                  langs     (frequencies (map second (datom/q '[:find ?e ?l :where [?e :code.sym/lang ?l]] db)))]
              {:ok true :kind "stats" :step (datom/basis-t db)
               :files_count (count file-eids)
               :symbols_count (count sym-eids)
               :facts_count (count fact-eids)
               :changes_count (count tx-eids)
               :diagnostics_count (count diag-eids)
               :languages langs})

            (= kind "symbols")
            (let [q (when-let [s (get args "search")] (str/lower-case (str s)))
                  f-filter (get args "file")
                  lim (let [l (get args "limit")] (if (and (int? l) (> l 0)) l 200))
                  exact-file? (and (string? f-filter) (seq f-filter) (not (str/ends-with? f-filter "/")))
                  pulled (if exact-file?
                           (let [eids (vec (datom/eids-by db :code.sym/file f-filter))]
                             (if (seq eids) (datom/pull-many db '[*] eids) []))
                           (wb-view/pull-all db :code.sym/key))
                  rows (->> pulled
                            (filter (fn [r]
                                      (and (cond
                                             (not (and (string? f-filter) (seq f-filter))) true
                                             exact-file? (= f-filter (:code.sym/file r))
                                             :else (str/starts-with? (str (:code.sym/file r)) f-filter))
                                           (if (seq q)
                                             (str/includes? (str/lower-case (str (:code.sym/file r) " " (:code.sym/name r) " " (:code.sym/kind r))) q)
                                             true))))
                            (sort-by (fn [r] [(:code.sym/file r) (or (:code.sym/line r) 0)]))
                            vec)
                  total (count rows)
                  page (vec (take lim rows))]
              {:ok true :kind "symbols" :step (datom/basis-t db)
               :count (count page) :total total :truncated? (> total (count page))
               :symbols (mapv (fn [r] {"file" (:code.sym/file r) "name" (:code.sym/name r)
                                       "kind" (:code.sym/kind r) "lang" (:code.sym/lang r)
                                       "line" (:code.sym/line r) "source" (:code.sym/source r)
                                       "basis" (:code.sym/basis r)})
                              page)})

            (= kind "diagnostics")
            (let [rows (vec (sort-by (fn [r] [(:code.diag/file r) (or (:code.diag/line r) 0)])
                                     (wb-view/pull-all db :code.diag/key)))]
              {:ok true :kind "diagnostics" :step (datom/basis-t db) :count (count rows)
               :diagnostics (mapv (fn [r] {"file" (:code.diag/file r) "line" (:code.diag/line r)
                                           "severity" (:code.diag/severity r) "message" (:code.diag/message r)
                                           "source" (:code.diag/source r)})
                                  rows)})

            (= kind "changes")
            (let [rows (vec (reverse (sort-by #(or (:wb.tx/at %) 0) (wb-view/pull-all db :wb.tx/id))))]
              {:ok true :kind "changes" :step (datom/basis-t db) :count (count rows)
               :changes (mapv (fn [r] {"id" (:wb.tx/id r) "label" (:wb.tx/label r)
                                       "status" (:wb.tx/status r) "files" (vec (or (:wb.tx/files r) []))
                                       "verify_cmd" (:wb.tx/verify-cmd r) "verify_out" (:wb.tx/verify-out r)})
                              rows)})

            :else
            (let [ent-f (or (get args "entity") (get args "topic"))
                  attr-f (or (get args "attr") (get args "key"))
                  tag-f (get args "tag")
                  search-f (when-let [s (get args "search")] (str/lower-case (str s)))
                  lim (or (get args "limit") 100)
                  eids (cond
                         (and (string? ent-f) (seq ent-f)) (vec (datom/eids-by db :wb.fact/entity ent-f))
                         (and (string? attr-f) (seq attr-f)) (vec (datom/eids-by db :wb.fact/attr attr-f))
                         :else (mapv first (datom/q '[:find ?e :where [?e :wb.fact/id _]] db)))
                  pulled (if (seq eids) (datom/pull-many db '[*] eids) [])
                  filtered
                  (->> pulled
                       (filter (fn [r]
                                 (and (if (and (string? ent-f) (seq ent-f)) (= ent-f (:wb.fact/entity r)) true)
                                      (if (and (string? attr-f) (seq attr-f)) (= attr-f (:wb.fact/attr r)) true)
                                      (if (and (string? tag-f) (seq tag-f))
                                        (boolean (some #(= tag-f %) (or (:wb.fact/tags r) [])))
                                        true)
                                      (if (and search-f (seq search-f))
                                        (str/includes?
                                         (str/lower-case
                                          (str (:wb.fact/entity r) " " (:wb.fact/attr r) " "
                                               (pr-str (:wb.fact/value r)) " " (:wb.fact/source r)))
                                         search-f)
                                        true))))
                       (sort-by #(or (:wb.fact/at %) 0))
                       vec)
                  trimmed (if (and (int? lim) (> lim 0) (> (count filtered) lim))
                            (subvec filtered (- (count filtered) lim))
                            filtered)]
              {:ok true :kind "facts" :mode "filter" :step (datom/basis-t db) :basis_t (datom/basis-t db)
               :valid_at valid-t :count (count trimmed)
               :facts (mapv fact-row->map trimmed)})))))
    (catch e
      {:ok false :error (str e)})))

;; ── Append-Only Living `.ec.org` Audit Notebook ──────────────────────────────

(defn- clip-text [s max-len]
  (let [t (str (or s ""))]
    (if (> (count t) max-len)
      (str (subs t 0 max-len) "\n;; ... clipped (" (count t) " chars)")
      t)))

(defn- format-org-result [cid res]
  (let [out (str (or (:out res) ""))
        body (cond
               (not (:ok res)) (str out ";; error: " (or (:error res) (:status res)))
               (str/blank? out) (str (:value res))
               :else (str out (:value res)))
        clipped (clip-text body 4000)
        lines (str/split-lines clipped)]
    (str "#+RESULTS: " cid "\n"
         (str/join "\n" (map #(str ": " %) lines))
         "\n\n")))

(defn record-eval-cell!
  "Append one scratchpad evaluation cell + `#+RESULTS:` block to the living `.ec.org` transcript."
  [wb code res]
  (when (and wb (string? code) (not (str/blank? code)))
    (let [n (swap! (:cell-seq wb) inc)
          cid (str "c" n)
          block (str "#+begin_src enchant :id " cid "\n"
                     (str/trim-newline code)
                     "\n#+end_src\n\n"
                     (format-org-result cid res))]
      (swap! (:transcript-buf wb) str block)
      (when-let [p (:transcript-path wb)]
        (try (ec.io.files/append p block) (catch _ nil)))
      (wb-view/notify! wb)
      cid)))

;; ── `inspect` (Polyglot CST + Auto-Detected / Warm LSP -> Datom) ─────────────

(defn- resolve-lsp-argv [wb raw-lsp allow-nix?]
  (cond
    (and (vector? raw-lsp) (seq raw-lsp)) (mapv str raw-lsp)
    (= raw-lsp "auto")
    (let [st (wb-env/detect-stack (:root wb) {:allow-nix? allow-nix?})]
      (get-in st [:lsp :argv]))
    :else nil))

(defn- resolve-verify-spec [wb raw-verify allow-nix?]
  (cond
    (and (vector? raw-verify) (seq raw-verify)) {:argv (mapv str raw-verify) :source :explicit}
    (= raw-verify "auto")
    (let [st (wb-env/detect-stack (:root wb) {:allow-nix? allow-nix?})]
      (:verify st))
    :else nil))

(defn- sync-file-diagnostics! [wb rel-file diags]
  (let [conn (:conn (:memory wb))
        db (datom/db conn)
        old-eids (vec (datom/eids-by db :code.diag/file rel-file))
        retracts (mapv (fn [eid] [:db/retractEntity eid]) old-eids)
        adds (vec (map-indexed
                   (fn [idx d]
                     {:db/id (- -1 idx)
                      :code.diag/key (str rel-file "#" (:line d) "#" (:col d) "#" idx)
                      :code.diag/file rel-file
                      :code.diag/line (:line d)
                      :code.diag/col (:col d)
                      :code.diag/severity (:severity d)
                      :code.diag/message (:message d)
                      :code.diag/source (:source d)})
                   (or diags [])))
        tx-data (vec (concat retracts adds))]
    (when (seq tx-data)
      (datom/transact! conn tx-data)
      (when (:store (:memory wb)) (durable/sync! (:store (:memory wb)))))
    (count adds)))

(defn- file-edges [rel-file tree]
  (let [imp-rows (mapv (fn [im]
                         {:code.edge/kind "imports"
                          :code.edge/file rel-file
                          :code.edge/from rel-file
                          :code.edge/to (str (:module im))
                          :code.edge/line (or (:line im) 1)})
                       (or (:imports tree) []))
        call-rows (mapv (fn [cl]
                          {:code.edge/kind "calls"
                           :code.edge/file rel-file
                           :code.edge/from (str (:caller cl))
                           :code.edge/to (str (:callee cl))
                           :code.edge/line (or (:line cl) 1)})
                        (or (:calls tree) []))]
    (vec (concat imp-rows call-rows))))

(defn- index-file-into-datom!
  ([wb rel-file lsp-argv] (index-file-into-datom! wb rel-file lsp-argv {}))
  ([wb rel-file lsp-argv opts]
   (let [abs (resolve-under-root (:root wb) rel-file)
         src (ec.io.files/read abs)
         tree (poly/read-tree src rel-file opts)
         lang (:lang tree)
         file-basis (:basis tree)
         eng (name (or (:engine tree) :cst))
         syms-res (if (and (vector? lsp-argv) (seq lsp-argv))
                    (wb-lsp/sync-and-symbols! (:lsp-pool wb) (:root wb) lsp-argv abs rel-file lang file-basis src)
                    {:ok true :source eng :diagnostics []
                     :symbols (mapv (fn [nd]
                                      {:file rel-file :lang (name lang)
                                       :name (or (:qname nd) (:name nd))
                                       :kind (name (:kind nd)) :line (:line nd)
                                       :start (:start nd) :end (:end nd)
                                       :basis file-basis :source eng})
                                    (poly/outline tree))})]
     (if-not (:ok syms-res)
       syms-res
       (let [conn (:conn (:memory wb))
             db (datom/db conn)
             old-sym-eids (vec (datom/eids-by db :code.sym/file rel-file))
             retracts (mapv (fn [eid] [:db/retractEntity eid]) old-sym-eids)
             next-tid (atom -1)
             tx-rows (mapv (fn [s]
                             {:db/id (swap! next-tid dec)
                              :code.sym/key (str (:file s) "#" (:name s) "#" (:line s))
                              :code.sym/file (:file s)
                              :code.sym/lang (:lang s)
                              :code.sym/name (:name s)
                              :code.sym/kind (:kind s)
                              :code.sym/line (:line s)
                              :code.sym/start (:start s)
                              :code.sym/end (:end s)
                              :code.sym/basis (:basis s)
                              :code.sym/source (:source s)})
                           (:symbols syms-res))
             edges (file-edges rel-file tree)
             file-rec {:db/id (swap! next-tid dec)
                       :wb.file/path rel-file :wb.file/basis file-basis
                       :wb.file/engine eng :wb.file/edges edges}
             all-tx (vec (concat retracts tx-rows [file-rec]))
             diag-n (if (= "lsp" (:source syms-res))
                      (sync-file-diagnostics! wb rel-file (:diagnostics syms-res))
                      0)]
         (when (seq all-tx)
           (datom/transact! conn all-tx)
           (when (:store (:memory wb)) (durable/sync! (:store (:memory wb)))))
         (wb-view/notify! wb)
         {:ok true :file rel-file :lang (name lang) :basis file-basis :engine eng
          :source (:source syms-res) :warm? (boolean (:warm? syms-res))
          :symbols_count (count tx-rows) :edges_count (count edges) :diagnostics_count diag-n
          :symbols (:symbols syms-res) :diagnostics (or (:diagnostics syms-res) [])})))))

(defn- index-files-batch-cst!
  "Incrementally index `rel-files` (skipping files whose SHA-256 basis is
   unchanged in Datom) via Tree-sitter/CST in chunked atomic Datom transactions,
   populating symbols, call edges, and import edges."
  ([wb rel-files] (index-files-batch-cst! wb rel-files {}))
  ([wb rel-files opts]
   (let [conn (:conn (:memory wb))
         force? (boolean (:force? opts))
         chunk-sz (let [cs (:chunk-size opts)] (if (and (int? cs) (> cs 0)) cs 32))
         file-results (atom [])
         skipped (atom 0)
         chunks (loop [xs (vec rel-files) acc []]
                  (if (empty? xs)
                    acc
                    (recur (subvec xs (min chunk-sz (count xs)))
                           (conj acc (subvec xs 0 (min chunk-sz (count xs)))))))]
     (doseq [chunk chunks]
       (let [db (datom/db conn)
             tx-ops (atom [])
             next-tid (atom -1)]
         (doseq [rel chunk]
           (let [abs (resolve-under-root (:root wb) rel)
                 src (ec.io.files/read abs)
                 cur-basis (poly/basis src)
                 prev-ent (datom/entity db [:wb.file/path rel])]
             (if (and (not force?) prev-ent (= cur-basis (:wb.file/basis prev-ent)))
               (do
                 (swap! skipped inc)
                 (swap! file-results conj {:ok true :file rel :basis cur-basis :unchanged? true
                                           :engine (or (:wb.file/engine prev-ent) "cached")
                                           :source "cached" :symbols_count 0 :edges_count 0 :diagnostics_count 0}))
               (let [tree (poly/read-tree src rel opts)
                     lang (:lang tree)
                     eng (name (or (:engine tree) :cst))
                     outline (poly/outline tree)
                     old-eids (datom/eids-by db :code.sym/file rel)]
                 (doseq [eid old-eids]
                   (swap! tx-ops conj [:db/retractEntity eid]))
                 (doseq [nd outline]
                   (swap! tx-ops conj {:db/id (swap! next-tid dec)
                                       :code.sym/key (str rel "#" (or (:qname nd) (:name nd)) "#" (:line nd))
                                       :code.sym/file rel
                                       :code.sym/lang (name lang)
                                       :code.sym/name (or (:qname nd) (:name nd))
                                       :code.sym/kind (name (:kind nd))
                                       :code.sym/line (:line nd)
                                       :code.sym/start (:start nd)
                                       :code.sym/end (:end nd)
                                       :code.sym/basis cur-basis
                                       :code.sym/source eng}))
                 (let [edges (file-edges rel tree)]
                   (swap! tx-ops conj {:db/id (swap! next-tid dec)
                                       :wb.file/path rel :wb.file/basis cur-basis
                                       :wb.file/engine eng :wb.file/edges edges})
                   (swap! file-results conj {:ok true :file rel :lang (name lang) :basis cur-basis
                                             :engine eng :source eng :symbols_count (count outline)
                                             :edges_count (count edges) :diagnostics_count 0}))))))
         (when (seq @tx-ops)
           (datom/transact! conn @tx-ops)
           (when (:store (:memory wb)) (durable/sync! (:store (:memory wb)))))))
     (wb-view/notify! wb)
     {:results @file-results :skipped_unchanged @skipped})))

(defn- whispers-for
  "Pillar 4: retrieve durable institutional memory (human pins, auto-lessons from
   blocked edits, and facts) attached to `file` and/or `sym-name`."
  [wb file sym-name]
  (let [db (datom/db (:conn (:memory wb)))
        all-facts (wb-view/pull-all db :wb.fact/id)
        f-low (when (seq file) (str/lower-case (str file)))
        s-low (when (seq sym-name) (str/lower-case (str sym-name)))
        short-s (when (and s-low (str/includes? s-low "."))
                  (last (str/split s-low #"\.")))
        hits (filterv (fn [f]
                        (let [ent (str/lower-case (str (or (:wb.fact/entity f) "")))
                              src (str/lower-case (str (or (:wb.fact/source f) "")))
                              val (str/lower-case (pr-str (:wb.fact/value f)))]
                          (or (and f-low (or (= ent f-low) (str/includes? ent f-low) (str/includes? src f-low)))
                              (and s-low (or (= ent s-low) (str/includes? ent s-low)
                                             (and short-s (str/includes? ent short-s))
                                             (str/includes? val s-low))))))
                      all-facts)
        ranked (sort-by (fn [f]
                          (let [tags (set (or (:wb.fact/tags f) []))]
                            [(cond (contains? tags "human-pin") 0
                                   (contains? tags "auto-lesson") 1
                                   :else 2)
                             (- (or (:wb.fact/at f) 0))]))
                        hits)
        deduped (loop [xs ranked seen #{} acc []]
                  (if (or (empty? xs) (>= (count acc) 8))
                    acc
                    (let [f (first xs)
                          k [(:wb.fact/attr f) (:wb.fact/value f)]]
                      (if (contains? seen k)
                        (recur (rest xs) seen acc)
                        (recur (rest xs) (conj seen k) (conj acc f))))))]
    (mapv (fn [f]
            {"id" (:wb.fact/id f)
             "entity" (:wb.fact/entity f)
             "attr" (:wb.fact/attr f)
             "value" (:wb.fact/value f)
             "tags" (vec (or (:wb.fact/tags f) []))
             "source" (:wb.fact/source f)})
          deduped)))

(defn- edges-for-file [db file]
  (if-let [ent (datom/entity db [:wb.file/path file])]
    (vec (or (:wb.file/edges ent) []))
    []))

(defn- query-code-graph
  ([wb query target file] (query-code-graph wb query target file nil))
  ([wb query target file limit]
   (let [db (datom/db (:conn (:memory wb)))
         lim (if (and (int? limit) (> limit 0)) limit 200)
         single-file? (and (string? file) (seq file) (not (str/ends-with? file "/")))
         edges (if (and single-file? (contains? #{"callees" "imports"} query))
                 (edges-for-file db file)
                 (wb-view/all-edges db))
         t-str (str (or target ""))
         t-short (if (str/includes? t-str ".") (last (str/split t-str #"\.")) t-str)]
     (case query
       "callers"
       (let [hits (->> edges
                       (filter (fn [e]
                                 (and (= "calls" (:code.edge/kind e))
                                      (let [to (str (:code.edge/to e))]
                                        (or (= to t-str) (= to t-short)
                                            (str/ends-with? to (str "." t-short))
                                            (str/ends-with? to (str "::" t-short)))))))
                       (sort-by (fn [e] [(:code.edge/file e) (:code.edge/line e)]))
                       vec)
             page (vec (take lim hits))]
         {:ok true :query "callers" :target t-str
          :count (count page) :total (count hits) :truncated? (> (count hits) (count page))
          :callers (mapv (fn [e] {:file (:code.edge/file e) :caller (:code.edge/from e)
                                  :callee (:code.edge/to e) :line (:code.edge/line e)})
                         page)})

       "callees"
       (let [hits (->> edges
                       (filter (fn [e]
                                 (and (= "calls" (:code.edge/kind e))
                                      (or (nil? file) (str/blank? file) (= file (:code.edge/file e)))
                                      (let [fr (str (:code.edge/from e))]
                                        (or (= fr t-str) (= fr t-short)
                                            (str/ends-with? fr (str "." t-short)))))))
                       (sort-by (fn [e] [(:code.edge/file e) (:code.edge/line e)]))
                       vec)
             page (vec (take lim hits))]
         {:ok true :query "callees" :target t-str
          :count (count page) :total (count hits) :truncated? (> (count hits) (count page))
          :callees (mapv (fn [e] {:file (:code.edge/file e) :caller (:code.edge/from e)
                                  :callee (:code.edge/to e) :line (:code.edge/line e)})
                         page)})

       "imports"
       (let [hits (->> edges
                       (filter (fn [e]
                                 (and (= "imports" (:code.edge/kind e))
                                      (or (nil? file) (str/blank? file) (= file (:code.edge/file e))))))
                       (sort-by (fn [e] [(:code.edge/file e) (:code.edge/line e)]))
                       vec)
             page (vec (take lim hits))]
         {:ok true :query "imports" :file file
          :count (count page) :total (count hits) :truncated? (> (count hits) (count page))
          :imports (mapv (fn [e] {:file (:code.edge/file e) :module (:code.edge/to e) :line (:code.edge/line e)})
                         page)})

       "importers"
       (let [needle (str/lower-case (str (or target file "")))
             hits (->> edges
                       (filter (fn [e]
                                 (and (= "imports" (:code.edge/kind e))
                                      (str/includes? (str/lower-case (str (:code.edge/to e))) needle))))
                       (sort-by (fn [e] [(:code.edge/file e) (:code.edge/line e)]))
                       vec)
             page (vec (take lim hits))]
         {:ok true :query "importers" :target (or target file)
          :count (count page) :total (count hits) :truncated? (> (count hits) (count page))
          :importers (mapv (fn [e] {:file (:code.edge/file e) :module (:code.edge/to e) :line (:code.edge/line e)})
                           page)})

       {:ok false :error (str "unknown graph query: " query)}))))

(defn- resolve-target-files [wb file files max-files]
  (cond
    (and (vector? files) (seq files))
    (mapv str files)

    (and (string? file) (seq file))
    (let [abs (resolve-under-root (:root wb) file)]
      (if (ec.io.files/dir? abs)
        (let [pfx (if (str/ends-with? file "/") file (str file "/"))]
          (mapv #(str pfx %) (wb-env/discover-files abs {:max-files (or max-files 120)})))
        [file]))

    :else
    (wb-env/discover-files (:root wb) {:max-files (or max-files 60)})))

(defn- captures->map [caps]
  (cond
    (map? caps) caps
    (sequential? caps)
    (reduce (fn [m c]
              (let [k (or (:name c) (:capture c) (get c "name") (get c "capture"))
                    v (or (:text c) (get c "text"))]
                (if k (assoc m (str k) v) m)))
            {}
            caps)
    :else {}))

(defn- run-ts-query-workspace [wb scm-query file opts]
  (let [targets (resolve-target-files wb file (:files opts) (or (:max-files opts) 60))
        all-matches (atom [])
        max-total (or (:limit opts) 200)]
    (doseq [rel targets]
      (when (< (count @all-matches) max-total)
        (let [abs (resolve-under-root (:root wb) rel)
              src (try (ec.io.files/read abs) (catch _ ""))
              lang (poly/detect-lang rel)
              qr (ts/query lang src scm-query opts)]
          (when (:ok qr)
            (doseq [m (:matches qr)]
              (when (< (count @all-matches) max-total)
                (swap! all-matches conj (assoc m
                                               :file rel
                                               :lang (name lang)
                                               :captures_map (captures->map (:captures m))))))))))
    {:ok true :query "ts_query" :scm scm-query :files_scanned (count targets)
     :count (count @all-matches) :matches @all-matches}))

(defn- enclosing-symbol-for-line [outline-items ln]
  (let [cands (filter #(<= (:line %) ln) outline-items)]
    (when (seq cands)
      (let [best (last cands)]
        (or (:qname best) (:name best))))))

(defn- search-workspace [wb pattern opts]
  (let [needle (str/lower-case (str pattern))
        max-hits (or (:limit opts) 50)
        targets (resolve-target-files wb (:file opts) (:files opts) (or (:max-files opts) 80))
        hits (atom [])]
    (doseq [rel targets]
      (when (< (count @hits) max-hits)
        (let [abs (resolve-under-root (:root wb) rel)
              src (try (ec.io.files/read abs) (catch _ ""))]
          (when (str/includes? (str/lower-case src) needle)
            (let [tree (poly/read-tree src rel)
                  out (poly/outline tree)
                  lines (str/split-lines src)]
              (doseq [[idx line-txt] (map-indexed vector lines)]
                (when (and (< (count @hits) max-hits)
                           (str/includes? (str/lower-case line-txt) needle))
                  (let [ln (inc idx)]
                    (swap! hits conj {:file rel :line ln
                                      :symbol (enclosing-symbol-for-line out ln)
                                      :text (str/trim line-txt)})))))))))
    {:ok true :query pattern :files_scanned (count targets) :count (count @hits) :matches @hits}))

(defn- check-delimiter-balance
  "Fast delimiter balance scanner returning `{:ok true}` or pinpointing the exact
   unclosed opening delimiter line/column and enclosing top-level line."
  [src]
  (let [n (count src)]
    (loop [i 0 line 1 col 1 in-str? false esc? false in-cmt? false stack []]
      (if (>= i n)
        (if (empty? stack)
          {:ok true :balanced? true :unclosed []}
          {:ok false :balanced? false
           :unclosed (vec (take-last 5 stack))
           :hint (let [top (peek stack)]
                   (str "Unclosed '" (:ch top) "' opened at line " (:line top) ", col " (:col top)))})
        (let [ch (subs src i (inc i))]
          (cond
            (= ch "\n") (recur (inc i) (inc line) 1 in-str? false false stack)
            in-cmt?     (recur (inc i) line (inc col) false false true stack)
            in-str?
            (cond
              esc?       (recur (inc i) line (inc col) true false false stack)
              (= ch "\\") (recur (inc i) line (inc col) true true false stack)
              (= ch "\"") (recur (inc i) line (inc col) false false false stack)
              :else      (recur (inc i) line (inc col) true false false stack))
            (= ch ";")  (recur (inc i) line (inc col) false false true stack)
            (= ch "\"") (recur (inc i) line (inc col) true false false stack)
            (contains? #{"(" "[" "{"} ch)
            (recur (inc i) line (inc col) false false false (conj stack {:ch ch :line line :col col}))
            (contains? #{")" "]" "}"} ch)
            (let [want (case ch ")" "(" "]" "[" "}" "{")
                  top (peek stack)]
              (if (and top (= (:ch top) want))
                (recur (inc i) line (inc col) false false false (pop stack))
                {:ok false :balanced? false
                 :mismatch {:found ch :line line :col col :expected_open (:ch top) :opened_line (:line top)}}))
            :else
            (recur (inc i) line (inc col) false false false stack)))))))

(defn- handle-inspect! [wb args]
  (try
    (let [allow-nix? (boolean (get args "allow_nix"))
          lsp-argv (resolve-lsp-argv wb (or (get args "lsp") (get args "lsp_cmd")) allow-nix?)
          scope (get args "scope")
          query (get args "query")
          search-q (get args "search")
          file (get args "file")
          files (get args "files")
          node (get args "node")]
      (cond
        ;; Fast symbol-aware code search across repo, directory prefix, file list, or single file
        (and (string? search-q) (not (str/blank? search-q)))
        (search-workspace wb search-q {:file (when (and (string? file) (seq file)) file)
                                       :files (when (and (vector? files) (seq files)) files)
                                       :max-files (get args "max_files")
                                       :limit (get args "limit")})

        ;; Live Tree-sitter S-expression query across file, directory, file list, or repo
        (or (= query "ts_query") (and (string? (get args "ts_query")) (seq (get args "ts_query"))))
        (let [scm (str (or (get args "ts_query") ""))]
          (if (str/blank? scm)
            {:ok false :error "provide 'ts_query' Tree-sitter S-expression string"}
            (run-ts-query-workspace wb scm file {:allow-nix? allow-nix?
                                                 :files (when (and (vector? files) (seq files)) files)
                                                 :max-files (get args "max_files")
                                                 :limit (get args "limit")})))

        ;; Fast delimiter balance diagnostics (pinpoints exact unclosed line/col!)
        (and (= query "balance") (string? file) (seq file))
        (let [abs (resolve-under-root (:root wb) file)
              src (ec.io.files/read abs)]
          (assoc (check-delimiter-balance src) :file file :query "balance"))

        ;; Named Tree-sitter AST dump for a file
        (and (= query "ast") (string? file) (seq file))
        (let [abs (resolve-under-root (:root wb) file)
              src (ec.io.files/read abs)
              lang (poly/detect-lang file)]
          (ts/parse lang src {:allow-nix? allow-nix?
                              :max-depth (or (get args "max_depth") 12)
                              :max-nodes (or (get args "limit") 500)}))

        ;; Living Datom code-graph queries (callers / callees / imports / importers)
        (contains? #{"callers" "callees" "imports" "importers"} query)
        (query-code-graph wb query node file (get args "limit"))

        ;; Whole-repo auto-detect & incremental Tree-sitter index (single batched Datom tx)
        (= scope "repo")
        (let [stack (wb-env/detect-stack (:root wb) {:allow-nix? allow-nix?})
              max-f (or (get args "max_files") 40)
              discovered (if (and (vector? files) (seq files))
                           (mapv str files)
                           (wb-env/discover-files (:root wb) {:max-files max-f}))
              batch (if (seq lsp-argv)
                      {:results (mapv #(index-file-into-datom! wb % lsp-argv {:allow-nix? allow-nix?}) discovered)
                       :skipped_unchanged 0}
                      (index-files-batch-cst! wb discovered {:allow-nix? allow-nix?
                                                             :force? (boolean (get args "force"))}))
              results (:results batch)]
          {:ok (every? :ok results)
           :stack stack
           :treesitter (ts/status)
           :files_indexed (count (filter :ok results))
           :skipped_unchanged (:skipped_unchanged batch)
           :symbols_total (reduce + 0 (map #(or (:symbols_count %) 0) results))
           :edges_total (reduce + 0 (map #(or (:edges_count %) 0) results))
           :diagnostics_total (reduce + 0 (map #(or (:diagnostics_count %) 0) results))
           :files (mapv #(select-keys % [:file :lang :basis :engine :source :symbols_count :edges_count :unchanged? :diagnostics_count]) results)})

        ;; Explicit multi-file index
        (and (vector? files) (seq files))
        (let [results (mapv #(index-file-into-datom! wb (str %) lsp-argv {:allow-nix? allow-nix?}) files)]
          {:ok (every? :ok results)
           :files_indexed (count (filter :ok results))
           :symbols_total (reduce + 0 (map #(or (:symbols_count %) 0) results))
           :edges_total (reduce + 0 (map #(or (:edges_count %) 0) results))
           :files results})

        ;; Semantic LSP references / hover at a position
        (and (string? file) (contains? #{"references" "hover"} query))
        (if-not (seq lsp-argv)
          {:ok false :error "no LSP available for references/hover (pass lsp='auto' with allow_nix=true or explicit lsp argv)"}
          (let [abs (resolve-under-root (:root wb) file)
                src (ec.io.files/read abs)
                lang (poly/detect-lang file)
                ln (or (get args "line") 1)
                col (or (get args "character") 0)]
            (if (= query "references")
              (wb-lsp/references! (:lsp-pool wb) (:root wb) lsp-argv abs lang src ln col)
              (wb-lsp/hover! (:lsp-pool wb) (:root wb) lsp-argv abs lang src ln col))))

        ;; Single file outline, structural symbol slice, or LSP index (with automatic Pillar 4 whispers!)
        (and (string? file) (seq file))
        (let [abs (resolve-under-root (:root wb) file)
              src (ec.io.files/read abs)
              tree (poly/read-tree src file {:allow-nix? allow-nix?})]
          (cond
            (some? node)
            (let [matches (poly/find-matches tree node)]
              (if-let [nd (first matches)]
                (let [wh (whispers-for wb file (or (:qname nd) (:name nd)))]
                  (cond-> {:ok true :file file :lang (name (:lang tree))
                           :engine (name (or (:engine tree) :cst))
                           :basis (:basis tree)
                           :balanced? (poly/balanced? tree) :node nd
                           :text (ch/slice src (:start nd) (:end nd))}
                    (seq wh) (assoc :whispers wh)
                    (> (count matches) 1)
                    (assoc :other_matches
                           (mapv (fn [m] {:qname (:qname m) :kind (name (:kind m)) :line (:line m) :id (:id m)})
                                 (rest matches)))))
                {:ok false :error (str "symbol/node not found: " node) :file file :basis (:basis tree)}))

            (or (boolean (get args "index")) (seq lsp-argv))
            (index-file-into-datom! wb file lsp-argv {:allow-nix? allow-nix?})

            :else
            (let [wh (whispers-for wb file nil)]
              (cond-> {:ok true :file file :lang (name (:lang tree))
                       :engine (name (or (:engine tree) :cst))
                       :basis (:basis tree)
                       :balanced? (poly/balanced? tree) :errors (:errors tree)
                       :imports (:imports tree)
                       :outline (poly/outline tree)}
                (seq wh) (assoc :whispers wh)))))

        ;; Default: workspace stack + Tree-sitter summary
        :else
        (let [stack (wb-env/detect-stack (:root wb) {:allow-nix? allow-nix?})]
          {:ok true :stack stack
           :treesitter (ts/status)
           :files_sample (vec (take 25 (wb-env/discover-files (:root wb) {:max-files 25})))})))
    (catch e
      {:ok false :error (str e)})))

;; ── `change` (Atomic Multi-File Structural Edit + Verify + Auto-Rollback) ────

(defn- prepare-edit [root edit]
  (let [rel (str (or (get edit "file") ""))
        abs (resolve-under-root root rel)
        create? (boolean (get edit "create"))
        exists? (ec.io.files/exists? abs)
        allow-unbal? (boolean (get edit "allow_unbalanced"))]
    (if create?
      (let [_ (when exists?
                (throw (ex-info (str "file already exists (omit create=true to edit): " rel) {:file rel})))
            after (str (or (get edit "text") ""))
            at (poly/read-tree after rel)]
        {:file rel :abs abs :existed false :orig nil :after after
         :node-target nil :basis nil :after-basis (poly/basis after)
         :balanced? (or allow-unbal? (poly/balanced? at))
         :errors (if allow-unbal? [] (:errors at))
         :engine (name (or (:engine at) :cst))
         :diff (build-diff-lines "" after)})
      (let [orig (ec.io.files/read abs)
            cur-basis (poly/basis orig)
            req-basis (get edit "basis")
            _ (when (and (string? req-basis) (not= req-basis cur-basis))
                (throw (ex-info (str "stale basis for " rel)
                                {:error :stale-basis :file rel :expected req-basis :actual cur-basis})))
            tree (poly/read-tree orig rel)
            position (or (get edit "position") "replace")
            computed
            (cond
              (some? (get edit "node"))
              (let [r (poly/edit-node-change tree (get edit "node") (str (or (get edit "text") "")) position)]
                (when (:error r) (throw (ex-info (str "node edit failed: " (:error r)) r)))
                r)

              (vector? (get edit "changes"))
              (let [cs (mapv (fn [c] [(nth c 0) (nth c 1) (str (nth c 2))]) (get edit "changes"))
                    after (ch/apply-change orig cs)
                    inv (ch/invert orig cs)
                    _ (when-not (= orig (ch/apply-change after inv))
                        (throw (ex-info (str "non-invertible splice on " rel) {:file rel})))
                    at (poly/read-tree after (:lang tree))]
                {:basis cur-basis :after-basis (poly/basis after)
                 :change cs :inverse inv :after after
                 :balanced? (poly/balanced? at) :errors (:errors at)})

              :else
              (throw (ex-info (str "edit for " rel " requires 'node'+'text', 'changes', or 'create'+text") {:file rel})))]
        (assoc computed :file rel :abs abs :existed true :orig orig
               :node-target (or (get-in computed [:node :qname]) (get edit "node"))
               :balanced? (or allow-unbal? (:balanced? computed))
               :errors (if allow-unbal? [] (:errors computed))
               :engine (name (or (:engine tree) :cst))
               :diff (build-diff-lines orig (:after computed)))))))

(defn- format-syntax-errors [prepared]
  (let [bad (filter #(not (:balanced? %)) prepared)]
    (when (seq bad)
      (str/join "\n"
                (mapcat (fn [e]
                          (let [errs (or (:errors e) [])]
                            (if (seq errs)
                              (mapv (fn [er]
                                      (str (:file e) ":" (or (:line er) "?")
                                           " syntax error (" (or (:engine e) "parser") "): "
                                           (or (:text er) (:error er) "invalid syntax")))
                                    (take 5 errs))
                              [(str (:file e) ": syntax/delimiter error")])))
                        bad)))))

(defn- record-auto-lesson! [wb tid label prepared err-out]
  (try
    (let [now (now-ms)
          targets (distinct (remove str/blank?
                                    (mapcat (fn [e] [(:file e) (when-let [nt (:node-target e)] (str nt))])
                                            prepared)))
          summary (str "Blocked '" label "': " (clip-text (str/trim (or err-out "")) 220))]
      (when (seq targets)
        (datom/transact!
         (:conn (:memory wb))
         (vec (map-indexed
               (fn [idx tgt]
                 {:db/id (- -1 idx)
                  :wb.fact/id (str "lesson-" tid "-" idx)
                  :wb.fact/entity (str tgt)
                  :wb.fact/attr "blocked-lesson"
                  :wb.fact/value summary
                  :wb.fact/tags ["auto-lesson" "blocked-edit"]
                  :wb.fact/source (str "change:" tid)
                  :wb.fact/confidence 1
                  :wb.fact/at now})
               (take 3 targets))))
        (when (:store (:memory wb)) (durable/sync! (:store (:memory wb))))))
    (catch _ nil)))

(defn- record-tx-receipt! [wb tid label files status diffs vcmd vout]
  (datom/transact! (:conn (:memory wb))
                   [(cond-> {:db/id -1 :wb.tx/id tid :wb.tx/label label
                             :wb.tx/files files :wb.tx/status status
                             :wb.tx/diff diffs :wb.tx/at (now-ms)}
                      (seq vcmd) (assoc :wb.tx/verify-cmd vcmd)
                      (some? vout) (assoc :wb.tx/verify-out (clip-text vout 2000)))])
  (when (:store (:memory wb)) (durable/sync! (:store (:memory wb))))
  (wb-view/notify! wb))

(defn- execute-prepared-change!
  "Apply `prepared` atomically in WAL, run syntax/verify/LSP gates, and auto-rollback
   on any failure (distilling an institutional auto-lesson into ECR2)."
  [wb tid label prepared verify-spec verify-lsp opts]
  (let [diffs (mapv (fn [e] {:file (:file e) :lines (:diff e)}) prepared)
        file-names (mapv :file prepared)
        record? (not (:skip-record? opts))
        always-rollback? (boolean (:always-rollback? opts))
        t0 (now-ms)]
    ;; Pre-write Tree-sitter / CST syntax gate (blocks broken syntax before touching disk!)
    (if-let [syn-err (format-syntax-errors prepared)]
      (do
        (when record?
          (record-tx-receipt! wb tid label file-names "blocked" diffs "tree-sitter" syn-err)
          (record-auto-lesson! wb tid label prepared syn-err))
        {:ok false :tx_id tid :rolled_back true :status "blocked" :label label
         :verify_cmd "tree-sitter" :verify_exit 1 :verify_out syn-err
         :ms (- (now-ms) t0) :diffs diffs})
      (let [tx-root (or (:dir wb) (default-state-dir (:root wb)))
            tx0 (reduce (fn [t e]
                          (when-not (:existed e)
                            (ec.io.files/mkdir-p (ec.io.path/dirname (:abs e))))
                          (tx/stage-write t (:abs e) (:after e)
                                          (if (:existed e)
                                            {:existed true :content (:orig e)}
                                            {:existed false :content nil})))
                        (assoc (tx/begin-tx label) :root tx-root)
                        prepared)
            committed (tx/commit-tx! tx0)
            mat-verify (when verify-spec (wb-env/materialize-tool! verify-spec))
            exec-argv (:argv mat-verify)
            vcmd-str (when exec-argv (str/join " " exec-argv))
            verify-res (when exec-argv
                         (let [cmd-opts (cond-> {:stderr_to_stdout true :cd (:root wb)}
                                          (:env mat-verify) (assoc :env (:env mat-verify)))
                               [out code] (ec.sys/cmd (str (first exec-argv))
                                                      (mapv str (rest exec-argv))
                                                      cmd-opts)]
                           {:exit code :out out :source (when (:source mat-verify) (name (:source mat-verify)))}))
            lsp-diags (when verify-lsp
                        (vec (mapcat (fn [e]
                                       (let [r (wb-lsp/sync-and-symbols!
                                                (:lsp-pool wb) (:root wb) verify-lsp
                                                (:abs e) (:file e) (poly/detect-lang (:file e))
                                                (:after-basis e) (:after e))]
                                         (or (:diagnostics r) [])))
                                     prepared)))
            lsp-errors (filterv #(= "error" (:severity %)) (or lsp-diags []))
            failed? (or (and verify-res (not= 0 (:exit verify-res)))
                        (seq lsp-errors))]
        (if (or failed? always-rollback?)
          (do
            (tx/rollback-tx! committed)
            (when verify-lsp
              (doseq [e prepared]
                (try
                  (wb-lsp/sync-and-symbols! (:lsp-pool wb) (:root wb) verify-lsp
                                            (:abs e) (:file e) (poly/detect-lang (:file e))
                                            (:basis e) (:orig e))
                  (catch _ nil))))
            (let [err-out (or (when verify-res (:out verify-res))
                              (when (seq lsp-errors)
                                (str/join "\n" (map #(str (:file %) ":" (:line %) " " (:message %)) lsp-errors))))]
              (when (and failed? record?)
                (record-tx-receipt! wb tid label file-names "blocked" diffs
                                    (or vcmd-str (when verify-lsp (str/join " " verify-lsp)))
                                    err-out)
                (record-auto-lesson! wb tid label prepared err-out))
              {:ok (not failed?) :tx_id tid :rolled_back true
               :status (if failed? "blocked" "speculated-pass")
               :label label
               :verified? (and (not failed?) (boolean (or verify-res (some? verify-lsp))))
               :verify_cmd vcmd-str
               :verify_exit (when verify-res (:exit verify-res))
               :verify_out err-out
               :lsp_errors lsp-errors
               :ms (- (now-ms) t0)
               :diffs diffs}))
          (do
            (swap! (:tx-log wb) assoc tid committed)
            (when record?
              (record-tx-receipt! wb tid label file-names "committed" diffs
                                  (or vcmd-str (when verify-lsp (str/join " " verify-lsp)))
                                  (when verify-res (:out verify-res))))
            (doseq [f file-names] (try (index-file-into-datom! wb f nil) (catch _ nil)))
            {:ok true :tx_id tid :status "committed" :label label
             :verified? (boolean (or verify-res (some? verify-lsp)))
             :verify_cmd vcmd-str
             :verify_out (when verify-res (:out verify-res))
             :ms (- (now-ms) t0)
             :files (mapv #(select-keys % [:file :basis :after-basis :diff]) prepared)}))))))

(defn- review-workers
  ([wb] (review-workers wb nil))
  ([wb publish-out]
   {:prepare (fn [{:keys [proposal]}]
               {:ok true :candidate proposal :tokens 0})
    :check   (fn [_ {:keys [digest]}]
               {:ok true :digest digest :tokens 0})
    :verify  (fn [{:keys [digest]}]
               {:ok true :digest digest :tokens 0})
    :publish (fn [{:keys [id digest candidate]}]
               (let [allow-nix? (boolean (:allow-nix? candidate))
                     vspec (resolve-verify-spec wb (:verify candidate) allow-nix?)
                     vlsp (resolve-lsp-argv wb (:verify-lsp candidate) allow-nix?)
                     prepared (mapv #(prepare-edit (:root wb) %) (:raw-edits candidate))
                     res (execute-prepared-change! wb id (:label candidate) prepared vspec vlsp {})]
                 (when publish-out (reset! publish-out res))
                 {:ok (boolean (:ok res)) :digest digest :receipt res}))}))

(defn- approve-tx! [wb tid]
  (let [conn (:conn (:memory wb))
        q (review/view (datom/db conn) tid)]
    (if-not (and q (= :awaiting-approval (:status q)))
      {:ok false :error (str "no awaiting-approval review with id: " tid)}
      (try
        (let [ans (review/answer! conn q {:choice :approve :by "workbench-human"
                                          :digest (:digest q) :target (:target q)})]
          (if (:error ans)
            {:ok false :tx_id tid :error (str (:error ans))}
            (let [publish-out (atom nil)
                  done (review/run! conn {:id tid} (review-workers wb publish-out))
                  receipt (or (get-in done [:publish-result :receipt]) @publish-out)]
              (when (:store (:memory wb)) (durable/sync! (:store (:memory wb))))
              (if (map? receipt)
                (assoc receipt :review_token (:token q))
                {:ok (= :published (:status done)) :tx_id tid :status (name (:status done))}))))
        (catch e
          {:ok false :tx_id tid :status "blocked" :error (str e)})))))

(defn- reject-tx! [wb tid]
  (let [conn (:conn (:memory wb))
        q (review/view (datom/db conn) tid)]
    (if-not (and q (= :awaiting-approval (:status q)))
      {:ok false :error (str "no awaiting-approval review with id: " tid)}
      (let [ans (review/answer! conn q {:choice :abandon :by "workbench-human" :reason "rejected"})]
        (if (:error ans)
          {:ok false :tx_id tid :error (str (:error ans))}
          (do
            (datom/transact! conn [{:db/id -1 :wb.tx/id tid :wb.tx/status "rejected"}])
            (when (:store (:memory wb)) (durable/sync! (:store (:memory wb))))
            (wb-view/notify! wb)
            {:ok true :tx_id tid :status "rejected" :label (:goal q)}))))))

(defn- pin-constraint! [wb entity note]
  (if (or (str/blank? (str (or entity ""))) (str/blank? (str (or note ""))))
    {:ok false :error "provide entity and note"}
    (remember-facts! wb {"entity" (str entity)
                         "attr" "guardrail"
                         "value" (str note)
                         "tags" ["human-pin"]
                         "source" "workbench-ui"})))

(defn- speculate-candidates! [wb args]
  (let [cands (get args "candidates")
        allow-nix? (boolean (get args "allow_nix"))
        default-verify (resolve-verify-spec wb (get args "verify") allow-nix?)
        default-lsp (resolve-lsp-argv wb (get args "verify_lsp") allow-nix?)
        promote (str (or (get args "promote") "none"))
        spec-tid (gen-id "spec")
        results
        (vec (map-indexed
              (fn [idx c]
                (let [clabel (str (or (get c "label") (str "candidate-" (inc idx))))
                      cedits (get c "edits")
                      cv (if (contains? c "verify")
                           (resolve-verify-spec wb (get c "verify") allow-nix?)
                           default-verify)
                      clsp (if (contains? c "verify_lsp")
                             (resolve-lsp-argv wb (get c "verify_lsp") allow-nix?)
                             default-lsp)]
                  (try
                    (let [prep (mapv #(prepare-edit (:root wb) %) cedits)
                          r (execute-prepared-change! wb (str spec-tid "-" idx) clabel prep cv clsp
                                                      {:skip-record? true :always-rollback? true})]
                      (assoc r :index idx :raw-edits cedits :verify-spec cv :verify-lsp clsp))
                    (catch e
                      {:ok false :index idx :label clabel :status "error" :error (str e) :ms 0}))))
              cands))
        passing (filterv :ok results)
        winner (case promote
                 "best"  (first (sort-by #(or (:ms %) 999999999) passing))
                 "first" (first passing)
                 nil)
        summary (str/join "\n"
                          (mapv (fn [r]
                                  (str (if (:ok r) "PASS " "FAIL ")
                                       (:label r) " (" (or (:ms r) 0) " ms)"
                                       (when (and winner (= (:index r) (:index winner))) " [WINNER]")))
                                results))
        all-files (vec (distinct (mapcat #(map :file (:diffs %)) results)))]
    (record-tx-receipt! wb spec-tid
                        (str (or (get args "label") "Speculative comparison") " (" (count results) " candidates)")
                        all-files "speculated"
                        (vec (mapcat :diffs (take 1 (if winner [winner] results))))
                        "speculate" summary)
    (let [promoted (when winner
                     (let [prep (mapv #(prepare-edit (:root wb) %) (:raw-edits winner))]
                       (execute-prepared-change! wb (gen-id "chg") (:label winner) prep
                                                 (:verify-spec winner) (:verify-lsp winner) {})))]
      {:ok (boolean (or (nil? winner) (:ok promoted)))
       :mode "speculate"
       :spec_id spec-tid
       :candidates (mapv #(select-keys % [:index :label :ok :status :verified? :ms :verify_cmd :verify_out :error :diffs]) results)
       :winner (when winner (:label winner))
       :promoted promoted})))

(defn- undo-tx! [wb tid]
  (let [committed (get @(:tx-log wb) tid)]
    (if-not committed
      {:ok false :error (str "unknown change id: " tid)}
      (try
        (tx/rollback-tx! committed)
        (swap! (:tx-log wb) dissoc tid)
        (let [files (or (:wb.tx/files (datom/entity (datom/db (:conn (:memory wb))) [:wb.tx/id tid])) [])]
          (datom/transact! (:conn (:memory wb))
                           [{:db/id -1 :wb.tx/id tid :wb.tx/status "undone"}])
          (doseq [f files] (try (index-file-into-datom! wb f nil) (catch _ nil))))
        (when (:store (:memory wb)) (durable/sync! (:store (:memory wb))))
        (wb-view/notify! wb)
        {:ok true :tx_id tid :status "undone"}
        (catch e
          {:ok false :error (str e)})))))

(defn- handle-change! [wb args]
  (try
    (cond
      (get args "undo")
      (undo-tx! wb (str (get args "undo")))

      (get args "approve")
      (approve-tx! wb (str (get args "approve")))

      (get args "reject")
      (reject-tx! wb (str (get args "reject")))

      (and (vector? (get args "candidates")) (seq (get args "candidates")))
      (speculate-candidates! wb args)

      :else
      (let [label (str (or (get args "label") "workspace-change"))
            raw-edits (get args "edits")
            allow-nix? (boolean (get args "allow_nix"))
            verify-spec (resolve-verify-spec wb (get args "verify") allow-nix?)
            verify-lsp (resolve-lsp-argv wb (get args "verify_lsp") allow-nix?)
            dry-run? (boolean (get args "dry_run"))
            require-approval? (boolean (get args "require_approval"))]
        (if-not (and (vector? raw-edits) (seq raw-edits))
          {:ok false :error "provide 'edits' array, 'candidates', 'undo', 'approve', or 'reject'"}
          (let [prepared (mapv #(prepare-edit (:root wb) %) raw-edits)
                diffs (mapv (fn [e] {:file (:file e) :lines (:diff e)}) prepared)
                verify-argv (:argv verify-spec)]
            (cond
              dry-run?
              {:ok true :dry_run true :label label
               :verify_cmd (when verify-argv (str/join " " verify-argv))
               :syntax_errors (format-syntax-errors prepared)
               :files (mapv #(select-keys % [:file :basis :after-basis :balanced? :errors :diff]) prepared)}

              require-approval?
              (if-let [syn-err (format-syntax-errors prepared)]
                {:ok false :status "blocked" :verify_cmd "tree-sitter" :verify_out syn-err :diffs diffs}
                (let [tid (gen-id "apr")
                      file-names (mapv :file prepared)
                      conn (:conn (:memory wb))
                      rv (review/run! conn
                                      {:id tid :goal label :target (str/join "," file-names)
                                       :proposal {:label label :raw-edits raw-edits
                                                  :verify (get args "verify")
                                                  :verify-lsp (get args "verify_lsp")
                                                  :allow-nix? allow-nix?}
                                       :checks [:syntax]}
                                      (review-workers wb))]
                  (record-tx-receipt! wb tid label file-names "pending-approval" diffs
                                      (when verify-argv (str/join " " verify-argv))
                                      (str "Awaiting dev.review approval (token " (:token rv) ")"))
                  {:ok true :tx_id tid :status "pending-approval" :label label
                   :review_token (:token rv) :review_digest (:digest rv)
                   :files file-names :diffs diffs}))

              :else
              (execute-prepared-change! wb (gen-id "chg") label prepared verify-spec verify-lsp {}))))))
    (catch e
      {:ok false :error (str e)})))

;; ── `verify` (Certified Proofs, Exact Optimization, uKanren, Sealed Sandbox) ─

(defn- compile-proof-expr [env expr]
  (cond
    (boolean? expr) (pterm/bool expr)
    (int? expr)     (pterm/int expr)
    (symbol? expr)  (pterm/variable (name expr) (get env (name expr) pterm/Int))
    (sequential? expr)
    (let [op (first expr)
          args (mapv #(compile-proof-expr env %) (rest expr))]
      (case op
        +       (reduce (fn [a b] (pterm/app :add pterm/Int [a b] nil)) args)
        -       (if (= 1 (count args))
                  (pterm/app :neg pterm/Int args nil)
                  (reduce (fn [a b] (pterm/app :sub pterm/Int [a b] nil)) args))
        *       (reduce (fn [a b] (pterm/app :mul pterm/Int [a b] nil)) args)
        >=      (pterm/app :ge pterm/Bool args nil)
        <=      (pterm/app :le pterm/Bool args nil)
        >       (pterm/app :gt pterm/Bool args nil)
        <       (pterm/app :lt pterm/Bool args nil)
        =       (pterm/app :eq pterm/Bool args nil)
        not     (pterm/app :not pterm/Bool args nil)
        and     (pterm/app :and pterm/Bool args nil)
        or      (pterm/app :or pterm/Bool args nil)
        =>      (pterm/app :implies pterm/Bool args nil)
        implies (pterm/app :implies pterm/Bool args nil)
        (throw (ex-info (str "unsupported proof operator: " op) {:op op}))))
    :else (throw (ex-info (str "unsupported proof expression: " (pr-str expr)) {:expr expr}))))

(defn- compile-proof-statement [stmt]
  (if (:formal/query stmt)
    stmt
    (let [env (reduce-kv (fn [m k v]
                           (assoc m (if (keyword? k) (name k) (str k))
                                  (case v :bool pterm/Bool :int pterm/Int pterm/Int)))
                         {} (or (:vars stmt) {}))]
      (pquery/prove (pval/lift (compile-proof-expr env (:goal stmt)))
                    {:id (or (:id stmt) :wb-theorem)
                     :assumptions (mapv #(compile-proof-expr env %) (or (:assumptions stmt) []))}))))

(defn- lpt-pack [sorted k]
  (reduce (fn [bins item]
            (let [best-idx (loop [i 1 best 0 best-w (:total (nth bins 0))]
                             (if (>= i k)
                               best
                               (let [w (:total (nth bins i))]
                                 (if (< w best-w) (recur (inc i) i w) (recur (inc i) best best-w)))))
                  b (nth bins best-idx)]
              (assoc bins best-idx {:total (+ (:total b) (:weight item))
                                    :items (conj (:items b) item)})))
          (vec (repeat k {:total 0 :items []}))
          sorted))

(defn- exact-branch-and-bound [sorted k upper-bins]
  (let [n (count sorted)
        best-ms (atom (reduce max 0 (map :total upper-bins)))
        best-bins (atom upper-bins)
        total-w (reduce + 0 (map :weight sorted))
        lower-bound (max (:weight (first sorted)) (quot (+ total-w (dec k)) k))]
    (letfn [(dfs [idx loads assign]
              (when (< lower-bound @best-ms)
                (if (= idx n)
                  (let [ms (reduce max 0 loads)]
                    (when (< ms @best-ms)
                      (reset! best-ms ms)
                      (reset! best-bins
                              (reduce (fn [bs i]
                                        (let [bi (nth assign i)
                                              it (nth sorted i)]
                                          (update bs bi (fn [b] {:total (+ (:total b) (:weight it))
                                                                 :items (conj (:items b) it)}))))
                                      (vec (repeat k {:total 0 :items []}))
                                      (range n)))))
                  (let [w (:weight (nth sorted idx))]
                    (loop [bi 0 seen #{}]
                      (when (< bi k)
                        (let [cur (nth loads bi)
                              next-load (+ cur w)]
                          (when (and (not (contains? seen cur))
                                     (< next-load @best-ms))
                            (dfs (inc idx) (assoc loads bi next-load) (conj assign bi)))
                          (recur (inc bi) (conj seen cur)))))))))]
      (dfs 0 (vec (repeat k 0)) [])
      @best-bins)))

(defn- solve-partition [args t0]
  (let [k (let [kr (get args "bins")] (if (and (int? kr) (> kr 0)) kr 2))
        raw-items (cond
                    (vector? (get args "items"))
                    (map-indexed
                     (fn [i it]
                       (if (map? it)
                         {:name (str (or (get it "name") (get it "id") (str "item-" i)))
                          :weight (or (get it "weight") (get it "ms") (get it "cost") 0)}
                         {:name (str "item-" i) :weight it}))
                     (get args "items"))
                    (vector? (get args "weights"))
                    (map-indexed (fn [i w] {:name (str "item-" i) :weight w}) (get args "weights"))
                    :else nil)]
    (if (empty? raw-items)
      {:ok false :mode "optimize" :error "provide 'items' or 'weights'" :ms (- (now-ms) t0)}
      (let [all-int? (every? #(int? (:weight %)) raw-items)
            sorted (vec (sort-by #(- (:weight %)) raw-items))
            lpt (lpt-pack sorted k)
            exact? (and all-int? (<= (count sorted) 14) (<= k 6))
            packed (if exact? (exact-branch-and-bound sorted k lpt) lpt)
            totals (mapv :total packed)
            total-sum (reduce + 0 totals)
            makespan (reduce max 0 totals)
            ideal (if (> k 0) (/ total-sum k) 0)]
        {:ok true :mode "optimize"
         :algorithm (if exact? "branch-and-bound" "lpt")
         :optimality (if exact? "exact" "heuristic")
         :bins_count k :items_count (count sorted)
         :total_weight total-sum :ideal_per_bin (pr-str ideal)
         :makespan makespan :totals totals
         :bins (mapv (fn [idx b]
                       {"bin" idx "total" (:total b)
                        "items" (mapv #(hash-map "name" (:name %) "weight" (:weight %)) (:items b))})
                     (range k) packed)
         :ms (- (now-ms) t0)}))))

(defn- handle-verify! [args fork-fn]
  (let [mode (str (or (get args "mode") "prove"))
        t0 (now-ms)]
    (case mode
      ("optimize" "partition") (solve-partition args t0)
      "prove"
      (try
        (let [stmt-raw (get args "statement")
              stmt (if (string? stmt-raw) (edn/read-string stmt-raw) stmt-raw)
              q (compile-proof-statement stmt)
              opts (cond-> {}
                     (int? (get args "nodes")) (assoc :nodes (get args "nodes"))
                     (int? (get args "rows"))  (assoc :rows (get args "rows")))
              res (proof/produce q opts)]
          {:ok (= :checked (:status res)) :mode "prove"
           :status (name (:status res)) :reason (when (:reason res) (name (:reason res)))
           :nodes (get-in res [:search :nodes]) :result (pr-str res) :ms (- (now-ms) t0)})
        (catch e
          {:ok false :mode "prove" :error (str e) :ms (- (now-ms) t0)}))
      "search"
      (let [code (str (or (get args "code") ""))]
        (if (str/blank? code)
          {:ok false :mode "search" :error "provide 'code' with (run n q ...)" :ms (- (now-ms) t0)}
          (let [wrapped (str "(do (require '[logic :refer [run fresh conde === numbero symbolo booleo stringo]]) "
                             "(let [== logic/===] " code "))")
                r (ec.eval/eval-captured "user" wrapped)]
            (if (:ok r)
              (let [sols (:value r)]
                {:ok true :mode "search"
                 :count (if (sequential? sols) (count sols) 1)
                 :solutions (pr-str sols) :out (:out r) :ms (- (now-ms) t0)})
              {:ok false :mode "search" :error (:error r)
               :hint "Use `(run n q goal...)` with symbol `q` (not `[q]`)." :ms (- (now-ms) t0)}))))
      "sandbox"
      (if fork-fn
        (fork-fn (str (or (get args "code") "nil")))
        {:ok false :mode "sandbox" :error "sandbox fork unavailable"})
      {:ok false :mode mode :error (str "unknown verify mode: " mode)})))

;; ── Prelude & Public Workbench Lifecycle ─────────────────────────────────────

(def ^:private active-wb (atom nil))

(def ^:private workbench-prelude
  "(require '[clojure.string :as str] '[clojure.set :as set]
            '[datom] '[datom.time :as dtime] '[logic] '[logic.proof :as proof]
            '[dev.source.polyglot :as poly] '[dev.source.change :as ch])
   (def *data-readers*
     (merge (or *data-readers* {})
            {'json ec.data.json/decode
             'time datom.time/read-iso8601
             'd    (fn [q]
                     (when-not (and (vector? q) (some #{:find} q) (some #{:where} q))
                       (throw \"#d[...] expects a Datalog vector with :find and :where\"))
                     q)}))
   (defn slurp [src]
     (let [s (str src)]
       (if (or (ec.str/starts-with? s \"http://\") (ec.str/starts-with? s \"https://\"))
         (:body (ec.http/request {:method \"GET\" :url s :timeout-ms 15000}))
         (ec.io.files/read s))))
   (defn spit [path content & opts]
     (let [m (if (seq opts) (apply hash-map opts) {})]
       (if (:append m)
         (ec.io.files/append (str path) (str content))
         (ec.io.files/write (str path) (str content)))
       nil))
   (defn read-json [path] (ec.data.json/decode (slurp path)))
   (defn parse-json [s] (ec.data.json/decode s))
   (defn to-json [v] (ec.data.json/encode v))
   (defn read-lines [path] (vec (clojure.string/split-lines (slurp path))))
   (defn ls [dir] (ec.io.files/ls (str dir)))
   (defn glob [pat] (ec.io.files/glob (str pat)))
   (defn sh [prog & args]
     (let [[out code] (ec.sys/cmd (str prog) (mapv str args) {:stderr_to_stdout true})]
       {:exit code :out out}))
   (defn wb-db [] (dev.mcp.workbench/current-db))
   (defn wb-q [query] (datom/q query (wb-db)))
   (defn wb-edges
     ([] (dev.mcp.workbench/current-edges nil))
     ([file] (dev.mcp.workbench/current-edges file)))
   (defn wb-symbols
     ([] (dev.mcp.workbench/current-symbols nil))
     ([file] (dev.mcp.workbench/current-symbols file)))")

(defn current-db
  "Return the current Datom DB value of the active workbench."
  []
  (when-let [wb @active-wb]
    (datom/db (:conn (:memory wb)))))

(defn current-edges
  "Return indexed Tree-sitter call/import edges (for one file or whole repo)."
  [file]
  (when-let [db (current-db)]
    (if (and (string? file) (seq file))
      (edges-for-file db file)
      (wb-view/all-edges db))))

(defn current-symbols
  "Return indexed Tree-sitter symbols (for one file or whole repo)."
  [file]
  (when-let [db (current-db)]
    (if (and (string? file) (seq file))
      (let [eids (vec (datom/eids-by db :code.sym/file file))]
        (if (seq eids) (datom/pull-many db '[*] eids) []))
      (wb-view/pull-all db :code.sym/key))))

(def tool-specs
  [{:name        "inspect"
    :description "Tree-sitter-powered understanding of ANY language (25+ built-in + 100+ via zero-link Nix). Pass scope='repo' to incrementally index symbols, call graphs, and import graphs into Datom; pass file (+ optional node like Class.method or impl:Type) to read exact AST outlines/bodies with automatic institutional whispers (human pins & past blocked lessons); pass query='callers'|'callees'|'imports'|'importers' for instant graph traversal; pass query='ts_query' + ts_query='(...)' to run live Tree-sitter S-expression queries; pass search='...' for symbol-enriched grep; or pass lsp='auto' for warm LSP."
    :inputSchema {:type "object"
                  :properties {"scope"     {:type "string" :enum ["repo"]}
                               "file"      {:type "string"}
                               "files"     {:type "array" :items {:type "string"}}
                               "node"      {:description "Symbol name, qualified name (Class.method), kind:name (impl:Buffer), name:line, or node id"}
                               "search"    {:type "string" :description "Fast case-insensitive search across repo/file returning line + enclosing symbol"}
                               "query"     {:type "string" :enum ["callers" "callees" "imports" "importers" "ts_query" "ast" "balance" "references" "hover"]}
                               "ts_query"  {:type "string" :description "Tree-sitter S-expression pattern like '(function_item name: (identifier) @fn)'"}
                               "limit"     {:type "integer"}
                               "force"     {:type "boolean" :description "Force re-index unchanged files on scope='repo'"}
                               "index"     {:type "boolean" :description "Store discovered symbols & call/import edges in workspace memory"}
                               "line"      {:type "integer"}
                               "character" {:type "integer"}
                               "lsp"       {:description "'auto' or explicit LSP argv"}
                               "allow_nix" {:type "boolean" :description "Allow zero-link persistent Nix provisioning for Tree-sitter grammars or LSPs"}
                               "max_files" {:type "integer"}}}}

   {:name        "change"
    :description "Transactional Tree-sitter structural edits in ANY language. Supports replacing/inserting (position: replace|before|after|append_inside), creating files (create=true), speculative competing candidates (candidates + promote: best|first|none), human approval gates (require_approval=true, approve, reject), and one-click undo. Pre-validates syntax with Tree-sitter before touching disk, runs verify ('auto' with persistent Nix cache or argv) + verify_lsp inside a WAL transaction (zero repo pollution), auto-rolls back on failure, and distills blocked attempts into institutional memory lessons."
    :inputSchema {:type "object"
                  :properties {"label"            {:type "string" :description "Human-readable description of this change"}
                               "edits"            {:type "array" :description "Array of {file, basis?, node+text+position?(replace|before|after|append_inside) | changes:[[from to text]] | create:true+text}"}
                               "candidates"       {:type "array" :description "Speculative what-if candidates [{label, edits, verify?}] evaluated & rolled back cleanly"}
                               "promote"          {:type "string" :enum ["none" "first" "best"] :description "Automatically apply winning speculative candidate"}
                               "verify"           {:description "'auto' (persistent Nix-cached tsc/ruff/py_compile/cargo/go) or explicit argv vector"}
                               "verify_lsp"       {:description "'auto' or explicit LSP argv; any error diagnostic triggers auto-rollback"}
                               "allow_nix"        {:type "boolean" :description "Allow zero-link persistent Nix provisioning for verifier/LSP"}
                               "dry_run"          {:type "boolean" :description "Preview unified diffs and Tree-sitter syntax check without writing disk"}
                               "require_approval" {:type "boolean" :description "Stage validated diff as pending-approval for human Approve/Reject in UI"}
                               "approve"          {:type "string" :description "Approve and apply a pending-approval change ID"}
                               "reject"           {:type "string" :description "Reject a pending-approval change ID"}
                               "undo"             {:type "string" :description "Committed change ID (tx_id) to roll back bit-for-bit"}}}}

   {:name        "remember"
    :description "Persist structured facts, decisions, owners, or pricing rules into durable bitemporal workspace memory (survives restarts and context compactions). Accepts human ISO dates for valid_from/valid_to (e.g. '2025-01-01')."
    :inputSchema {:type "object"
                  :properties {"entity"     {:type "string"}
                               "attr"       {:type "string"}
                               "value"      {}
                               "tags"       {:type "array" :items {:type "string"}}
                               "source"     {:type "string"}
                               "confidence" {:type "number"}
                               "facts"      {:type "array"}
                               "valid_from" {:description "Effective start date (ISO-8601 like '2025-01-01' or epoch ms)"}
                               "valid_to"   {:description "Effective end date (ISO-8601 like '2026-01-01' or epoch ms)"}}}}

   {:name        "recall"
    :description "Query durable workspace memory across facts, code symbols, codebase stats, diagnostics, past changes, or the living audit transcript. Supports plain filters, file/directory prefixes, human effective dates (on='2025-06-15'), step time-travel (as_of=N), or raw Datalog joins."
    :inputSchema {:type "object"
                  :properties {"kind"    {:type "string" :enum ["facts" "symbols" "stats" "diagnostics" "changes" "transcript"]}
                               "entity"  {:type "string"}
                               "attr"    {:type "string"}
                               "tag"     {:type "string"}
                               "file"    {:type "string"}
                               "search"  {:type "string"}
                               "on"      {:description "Effective real-world date (ISO-8601 like '2025-06-15' or epoch ms)"}
                               "as_of"   {:type "integer" :description "Historical step number for time-travel"}
                               "datalog" {:type "string" :description "Optional raw Datalog join over facts, :code.sym/*, :code.diag/*, or :wb.tx/*"}
                               "limit"   {:type "integer"}}}}

   {:name        "verify"
    :description "Honest exact checks: mode='prove' (certified Bool/linear-Int theorem proving), mode='optimize' (exact integer/Ratio shard/bin partitioning — exact branch-and-bound for <=14 items/<=6 bins, honestly labeled LPT otherwise), mode='search' (uKanren relational search), or mode='sandbox' (capability-sealed zero-side-effect what-if eval)."
    :inputSchema {:type "object"
                  :properties {"mode"      {:type "string" :enum ["prove" "optimize" "search" "sandbox"]}
                               "statement" {:type "string"}
                               "code"      {:type "string"}
                               "bins"      {:type "integer"}
                               "items"     {:type "array"}
                               "weights"   {:type "array"}
                               "nodes"     {:type "integer"}
                               "rows"      {:type "integer"}}
                  :required ["mode"]}}

   {:name        "scratchpad"
    :description "Persistent ~12 ms living workspace REPL for exact BigInt/Decimal/Ratio math, JSON/file transforms, and Datalog/code-graph queries (`wb-db`, `wb-q`, `wb-edges`, `wb-symbols`, `slurp`, `spit`, `read-json`, `sh`, `#json|...|`, `#time\"...\"`, `#d[...]`). Every run is captured with stdout and auto-recorded into the replayable audit notebook. Pass debug_id+action to inspect or resume a suspended error in place."
    :inputSchema {:type "object"
                  :properties {"code"       {:type "string"}
                               "ns"         {:type "string"}
                               "timeout_ms" {:type "integer"}
                               "debug_id"   {:type "string"}
                               "action"     {:type "string"}
                               "restart"    {:type "string"}
                               "value"      {}}}}

   {:name        "board"
    :description "Launch, inspect, or stop the live interactive browser Workbench UI (showing Codebase, verified/blocked Changes with diffs & Undo, 2D bitemporal Knowledge, and result-first Audit Log)."
    :inputSchema {:type "object"
                  :properties {"host"  {:type "string" :description "Bind host (default 127.0.0.1)"}
                               "port"  {:type "integer" :description "Bind port (default 0 ephemeral)"}
                               "title" {:type "string"}
                               "stop"  {:type "boolean"}}}}])

(defn open-workbench!
  "Initialize polyglot workbench state attached to a `dev.mcp.server` handle."
  [root init-ns opts]
  (let [mem-only? (boolean (:memory-only? opts))
        sdir (or (:dir opts) (default-state-dir root))
        mem (open-memory! sdir mem-only?)
        tpath (when-not mem-only? (str sdir "/session.ec.org"))
        header (str "#+title: Enchant Workbench Audit Log (" (or root ".") ")\n\n")]
    (when (and tpath (not (ec.io.files/exists? tpath)))
      (ec.io.files/write tpath header))
    (let [wb {:root (or root ".")
              :dir (when-not mem-only? sdir)
              :memory mem
              :tx-log (atom {})
              :lsp-pool (atom {})
              :view-handle (atom nil)
              :cell-seq (atom 0)
              :transcript-path tpath
              :transcript-buf (atom header)}]
      (reset! active-wb wb)
      (let [r (ec.eval/eval-captured (or init-ns "user") (str "(do\n" workbench-prelude "\n)"))]
        (when-not (:ok r)
          (close-memory! mem)
          (throw (ex-info (str "workbench prelude failed: " (:error r)) r))))
      wb)))

(defn close-workbench!
  "Stop any live view & warm LSP servers, and checkpoint/close the ECR2 store."
  [wb]
  (when wb
    (when (= @active-wb wb) (reset! active-wb nil))
    (wb-view/stop! wb)
    (wb-lsp/close-all! (:lsp-pool wb))
    (close-memory! (:memory wb)))
  :ok)

(defn start-view!
  "Start (or return) the live interactive `ui.render.portable` web view for `wb`."
  ([wb] (start-view! wb {}))
  ([wb opts]
   (wb-view/start! wb {:undo (fn [tid] (undo-tx! wb tid))
                       :approve (fn [tid] (approve-tx! wb tid))
                       :reject (fn [tid] (reject-tx! wb tid))
                       :pin (fn [ent note] (pin-constraint! wb ent note))}
                   opts)))

(defn call-tool!
  "Dispatch one of the 7 domain-first Enchanted workbench verbs."
  [wb tool-name args hooks]
  (let [a (or args {})]
    (case tool-name
      "inspect"    (handle-inspect! wb a)
      "change"     (handle-change! wb a)
      "remember"   (remember-facts! wb a)
      "recall"     (recall-memory wb a)
      "verify"     (handle-verify! a (:fork! hooks))
      "scratchpad" (if (get a "debug_id")
                     ((:debug! hooks) a)
                     (let [res ((:eval! hooks) a)]
                       (record-eval-cell! wb (str (or (get a "code") "")) res)
                       res))
      "board"      (if (get a "stop")
                     (do (wb-view/stop! wb) {:ok true :stopped true})
                     (let [h (start-view! wb {:host (get a "host")
                                              :port (get a "port")
                                              :title (get a "title")})]
                       {:ok true :url (:url h) :host (:host h) :port (:port h)}))
      {:ok false :error (str "unknown workbench tool: " tool-name)})))
