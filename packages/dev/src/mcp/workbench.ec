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
            [dev.source.change :as ch]
            [dev.source.polyglot :as poly]
            [dev.source.transaction :as tx]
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

            (= kind "symbols")
            (let [q (when-let [s (get args "search")] (str/lower-case (str s)))
                  f-filter (get args "file")
                  rows (->> (wb-view/pull-all db :code.sym/key)
                            (filter (fn [r]
                                      (and (if (seq f-filter) (= f-filter (:code.sym/file r)) true)
                                           (if (seq q)
                                             (str/includes? (str/lower-case (str (:code.sym/file r) " " (:code.sym/name r) " " (:code.sym/kind r))) q)
                                             true))))
                            (sort-by (fn [r] [(:code.sym/file r) (or (:code.sym/line r) 0)]))
                            vec)]
              {:ok true :kind "symbols" :step (datom/basis-t db) :count (count rows)
               :symbols (mapv (fn [r] {"file" (:code.sym/file r) "name" (:code.sym/name r)
                                       "kind" (:code.sym/kind r) "lang" (:code.sym/lang r)
                                       "line" (:code.sym/line r) "source" (:code.sym/source r)
                                       "basis" (:code.sym/basis r)})
                              rows)})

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

(defn- index-file-into-datom! [wb rel-file lsp-argv]
  (let [abs (resolve-under-root (:root wb) rel-file)
        src (ec.io.files/read abs)
        tree (poly/read-tree src rel-file)
        lang (:lang tree)
        file-basis (:basis tree)
        syms-res (if (and (vector? lsp-argv) (seq lsp-argv))
                   (wb-lsp/sync-and-symbols! (:lsp-pool wb) (:root wb) lsp-argv abs rel-file lang file-basis src)
                   {:ok true :source "cst" :diagnostics []
                    :symbols (mapv (fn [nd]
                                     {:file rel-file :lang (name lang)
                                      :name (or (:qname nd) (:name nd))
                                      :kind (name (:kind nd)) :line (:line nd)
                                      :start (:start nd) :end (:end nd)
                                      :basis file-basis :source "cst"})
                                   (poly/outline tree))})]
    (if-not (:ok syms-res)
      syms-res
      (let [conn (:conn (:memory wb))
            old-eids (vec (datom/eids-by (datom/db conn) :code.sym/file rel-file))
            retracts (mapv (fn [eid] [:db/retractEntity eid]) old-eids)
            tx-rows (vec (map-indexed
                          (fn [idx s]
                            {:db/id (- -1 idx)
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
                          (:symbols syms-res)))
            all-tx (vec (concat retracts tx-rows))
            diag-n (if (= "lsp" (:source syms-res))
                     (sync-file-diagnostics! wb rel-file (:diagnostics syms-res))
                     0)]
        (when (seq all-tx)
          (datom/transact! conn all-tx)
          (when (:store (:memory wb)) (durable/sync! (:store (:memory wb)))))
        (wb-view/notify! wb)
        {:ok true :file rel-file :lang (name lang) :basis file-basis
         :source (:source syms-res) :warm? (boolean (:warm? syms-res))
         :symbols_count (count tx-rows) :diagnostics_count diag-n
         :symbols (:symbols syms-res) :diagnostics (or (:diagnostics syms-res) [])}))))

(defn- index-files-batch-cst!
  "Index `rel-files` via zero-dep O(N) CST in ONE atomic Datom transaction so
   whole-repo indexing creates a single clean timeline step."
  [wb rel-files]
  (let [conn (:conn (:memory wb))
        db (datom/db conn)
        file-results (atom [])
        tx-ops (atom [])
        next-tid (atom -1)]
    (doseq [rel rel-files]
      (let [abs (resolve-under-root (:root wb) rel)
            src (ec.io.files/read abs)
            tree (poly/read-tree src rel)
            lang (:lang tree)
            file-basis (:basis tree)
            outline (poly/outline tree)
            old-eids (vec (datom/eids-by db :code.sym/file rel))]
        (doseq [eid old-eids]
          (swap! tx-ops conj [:db/retractEntity eid]))
        (doseq [nd outline]
          (let [tid (swap! next-tid dec)]
            (swap! tx-ops conj {:db/id tid
                                :code.sym/key (str rel "#" (or (:qname nd) (:name nd)) "#" (:line nd))
                                :code.sym/file rel
                                :code.sym/lang (name lang)
                                :code.sym/name (or (:qname nd) (:name nd))
                                :code.sym/kind (name (:kind nd))
                                :code.sym/line (:line nd)
                                :code.sym/start (:start nd)
                                :code.sym/end (:end nd)
                                :code.sym/basis file-basis
                                :code.sym/source "cst"})))
        (swap! file-results conj {:ok true :file rel :lang (name lang) :basis file-basis
                                  :source "cst" :symbols_count (count outline) :diagnostics_count 0})))
    (when (seq @tx-ops)
      (datom/transact! conn @tx-ops)
      (when (:store (:memory wb)) (durable/sync! (:store (:memory wb)))))
    (wb-view/notify! wb)
    @file-results))

(defn- enclosing-symbol-for-line [outline-items ln]
  (let [cands (filter #(<= (:line %) ln) outline-items)]
    (when (seq cands)
      (let [best (last cands)]
        (or (:qname best) (:name best))))))

(defn- search-workspace [wb pattern opts]
  (let [needle (str/lower-case (str pattern))
        max-hits (or (:limit opts) 50)
        targets (if-let [f (:file opts)]
                  [f]
                  (wb-env/discover-files (:root wb) {:max-files (or (:max-files opts) 80)}))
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
    {:ok true :query pattern :count (count @hits) :matches @hits}))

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
        ;; Fast symbol-aware code search across repo (or single file)
        (and (string? search-q) (not (str/blank? search-q)))
        (search-workspace wb search-q {:file (when (and (string? file) (seq file)) file)
                                       :max-files (get args "max_files")
                                       :limit (get args "limit")})

        ;; Whole-repo auto-detect & index (single batched Datom tx when CST)
        (= scope "repo")
        (let [stack (wb-env/detect-stack (:root wb) {:allow-nix? allow-nix?})
              max-f (or (get args "max_files") 40)
              discovered (if (and (vector? files) (seq files))
                           (mapv str files)
                           (wb-env/discover-files (:root wb) {:max-files max-f}))
              results (if (seq lsp-argv)
                        (mapv #(index-file-into-datom! wb % lsp-argv) discovered)
                        (index-files-batch-cst! wb discovered))]
          {:ok (every? :ok results)
           :stack stack
           :files_indexed (count (filter :ok results))
           :symbols_total (reduce + 0 (map #(or (:symbols_count %) 0) results))
           :diagnostics_total (reduce + 0 (map #(or (:diagnostics_count %) 0) results))
           :files (mapv #(select-keys % [:file :lang :basis :source :symbols_count :diagnostics_count]) results)})

        ;; Explicit multi-file index
        (and (vector? files) (seq files))
        (let [results (mapv #(index-file-into-datom! wb (str %) lsp-argv) files)]
          {:ok (every? :ok results)
           :files_indexed (count (filter :ok results))
           :symbols_total (reduce + 0 (map #(or (:symbols_count %) 0) results))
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

        ;; Single file outline, structural symbol slice, or LSP index
        (and (string? file) (seq file))
        (let [abs (resolve-under-root (:root wb) file)
              src (ec.io.files/read abs)
              tree (poly/read-tree src file)]
          (cond
            (some? node)
            (let [matches (poly/find-matches tree node)]
              (if-let [nd (first matches)]
                (cond-> {:ok true :file file :lang (name (:lang tree)) :basis (:basis tree)
                         :balanced? (poly/balanced? tree) :node nd
                         :text (ch/slice src (:start nd) (:end nd))}
                  (> (count matches) 1)
                  (assoc :other_matches
                         (mapv (fn [m] {:qname (:qname m) :kind (name (:kind m)) :line (:line m) :id (:id m)})
                               (rest matches))))
                {:ok false :error (str "symbol/node not found: " node) :file file :basis (:basis tree)}))

            (or (boolean (get args "index")) (seq lsp-argv))
            (index-file-into-datom! wb file lsp-argv)

            :else
            {:ok true :file file :lang (name (:lang tree)) :basis (:basis tree)
             :balanced? (poly/balanced? tree) :errors (:errors tree)
             :outline (poly/outline tree)}))

        ;; Default: workspace stack summary
        :else
        (let [stack (wb-env/detect-stack (:root wb) {:allow-nix? allow-nix?})]
          {:ok true :stack stack
           :files_sample (vec (take 25 (wb-env/discover-files (:root wb) {:max-files 25})))})))
    (catch e
      {:ok false :error (str e)})))

;; ── `change` (Atomic Multi-File Structural Edit + Verify + Auto-Rollback) ────

(defn- prepare-edit [root edit]
  (let [rel (str (or (get edit "file") ""))
        abs (resolve-under-root root rel)
        create? (boolean (get edit "create"))
        exists? (ec.io.files/exists? abs)]
    (if create?
      (let [_ (when exists?
                (throw (ex-info (str "file already exists (omit create=true to edit): " rel) {:file rel})))
            after (str (or (get edit "text") ""))
            allow-unbal? (boolean (get edit "allow_unbalanced"))
            at (poly/read-tree after rel)]
        (when (and (not allow-unbal?) (not (poly/balanced? at)))
          (throw (ex-info (str "new file has unbalanced delimiters in " rel)
                          {:error :unbalanced :file rel :errors (:errors at)})))
        {:file rel :abs abs :existed false :orig nil :after after
         :basis nil :after-basis (poly/basis after) :balanced? (poly/balanced? at)
         :diff (build-diff-lines "" after)})
      (let [orig (ec.io.files/read abs)
            cur-basis (poly/basis orig)
            req-basis (get edit "basis")
            _ (when (and (string? req-basis) (not= req-basis cur-basis))
                (throw (ex-info (str "stale basis for " rel)
                                {:error :stale-basis :file rel :expected req-basis :actual cur-basis})))
            tree (poly/read-tree orig rel)
            allow-unbal? (boolean (get edit "allow_unbalanced"))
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
        (when (and (not allow-unbal?) (not (:balanced? computed)))
          (throw (ex-info (str "edit leaves unbalanced delimiters in " rel)
                          {:error :unbalanced :file rel :errors (:errors computed)})))
        (assoc computed :file rel :abs abs :existed true :orig orig
               :diff (build-diff-lines orig (:after computed)))))))

(defn- record-tx-receipt! [wb tid label files status diffs vcmd vout]
  (datom/transact! (:conn (:memory wb))
                   [(cond-> {:db/id -1 :wb.tx/id tid :wb.tx/label label
                             :wb.tx/files files :wb.tx/status status
                             :wb.tx/diff diffs :wb.tx/at (now-ms)}
                      (seq vcmd) (assoc :wb.tx/verify-cmd vcmd)
                      (some? vout) (assoc :wb.tx/verify-out (clip-text vout 2000)))])
  (when (:store (:memory wb)) (durable/sync! (:store (:memory wb))))
  (wb-view/notify! wb))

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
    (if-let [undo-id (get args "undo")]
      (undo-tx! wb (str undo-id))
      (let [label (str (or (get args "label") "workspace-change"))
            raw-edits (get args "edits")
            allow-nix? (boolean (get args "allow_nix"))
            verify-spec (resolve-verify-spec wb (get args "verify") allow-nix?)
            verify-lsp (resolve-lsp-argv wb (get args "verify_lsp") allow-nix?)
            dry-run? (boolean (get args "dry_run"))]
        (if-not (and (vector? raw-edits) (seq raw-edits))
          {:ok false :error "provide 'edits' array or 'undo' change id"}
          (let [prepared (mapv #(prepare-edit (:root wb) %) raw-edits)
                diffs (mapv (fn [e] {:file (:file e) :lines (:diff e)}) prepared)
                verify-argv (:argv verify-spec)]
            (if dry-run?
              {:ok true :dry_run true :label label
               :verify_cmd (when verify-argv (str/join " " verify-argv))
               :files (mapv #(select-keys % [:file :basis :after-basis :balanced? :diff]) prepared)}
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
                    tid (gen-id "chg")
                    file-names (mapv :file prepared)]
                (if (or (and verify-res (not= 0 (:exit verify-res)))
                        (seq lsp-errors))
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
                                      (str/join "\n" (map #(str (:file %) ":" (:line %) " " (:message %)) lsp-errors)))]
                      (record-tx-receipt! wb tid label file-names "blocked" diffs
                                          (or vcmd-str (when verify-lsp (str/join " " verify-lsp)))
                                          err-out)
                      {:ok false :tx_id tid :rolled_back true :status "blocked" :label label
                       :verify_cmd vcmd-str
                       :verify_exit (when verify-res (:exit verify-res))
                       :verify_out err-out
                       :lsp_errors lsp-errors
                       :diffs diffs}))
                  (do
                    (swap! (:tx-log wb) assoc tid committed)
                    (record-tx-receipt! wb tid label file-names "committed" diffs
                                        (or vcmd-str (when verify-lsp (str/join " " verify-lsp)))
                                        (when verify-res (:out verify-res)))
                    (doseq [f file-names] (try (index-file-into-datom! wb f nil) (catch _ nil)))
                    {:ok true :tx_id tid :status "committed" :label label
                     :verified? (boolean (or verify-res (some? verify-lsp)))
                     :verify_cmd vcmd-str
                     :verify_out (when verify-res (:out verify-res))
                     :files (mapv #(select-keys % [:file :basis :after-basis :diff]) prepared)}))))))))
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
   (defn wb-q [query] (datom/q query (wb-db)))")

(defn current-db
  "Return the current Datom DB value of the active workbench."
  []
  (when-let [wb @active-wb]
    (datom/db (:conn (:memory wb)))))

(def tool-specs
  [{:name        "inspect"
    :description "Understand any file, symbol, callers, hover docs, errors, or whole repository (TS, JS, Python, Rust, Go, JSON, Org, Enchant). Pass file to read its outline (with qualified names like Command.__init__ or Buffer.format) + basis; add node to slice one exact body (supports qname, kind:name like impl:Buffer, name:line, or id); pass search to grep across the repo with enclosing symbol names; pass scope='repo' to auto-detect stack and index symbols into memory; pass lsp='auto' (with optional allow_nix=true) or explicit lsp argv to query warm LSP symbols, diagnostics, references, or hover."
    :inputSchema {:type "object"
                  :properties {"scope"     {:type "string" :enum ["repo"]}
                               "file"      {:type "string"}
                               "files"     {:type "array" :items {:type "string"}}
                               "node"      {:description "Symbol name, qualified name (Class.method), kind:name (impl:Buffer), name:line, or node id"}
                               "search"    {:type "string" :description "Fast case-insensitive search across repo/file returning line + enclosing symbol"}
                               "limit"     {:type "integer"}
                               "index"     {:type "boolean" :description "Store discovered symbols in workspace memory"}
                               "query"     {:type "string" :enum ["references" "hover"]}
                               "line"      {:type "integer"}
                               "character" {:type "integer"}
                               "lsp"       {:description "'auto' or explicit LSP argv like [\"typescript-language-server\" \"--stdio\"]"}
                               "allow_nix" {:type "boolean" :description "Allow zero-link ephemeral `nix shell` provisioning when an LSP is not on PATH"}
                               "max_files" {:type "integer"}}}}

   {:name        "change"
    :description "Propose, verify, apply atomically across multiple files, or undo structural edits in ANY language. Supports replacing a symbol, inserting before/after/append_inside a class or impl block, or creating new files (create=true) transactionally without polluting the target git repo. Checks exact basis and delimiter balance before touching disk, computes unified diffs, runs verify ('auto' or argv, with session-cached Nix when allow_nix=true) and/or verify_lsp inside a WAL transaction, and AUTOMATICALLY rolls back every file bit-for-bit on failure. Pass undo='<tx_id>' to revert a committed change atomically."
    :inputSchema {:type "object"
                  :properties {"label"      {:type "string" :description "Human-readable description of this change"}
                               "edits"      {:type "array" :description "Array of {file, basis?, node+text+position?(replace|before|after|append_inside) | changes:[[from to text]] | create:true+text}"}
                               "verify"     {:description "'auto' (auto-detected tsc/ruff/py_compile/cargo/go) or explicit argv vector"}
                               "verify_lsp" {:description "'auto' or explicit LSP argv; any error diagnostic triggers auto-rollback"}
                               "allow_nix"  {:type "boolean" :description "Allow zero-link session-cached `nix shell` for auto-detected verifier/LSP"}
                               "dry_run"    {:type "boolean" :description "Preview unified diffs and balance checks without writing disk"}
                               "undo"       {:type "string" :description "Change ID (tx_id) to roll back atomically"}}}}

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
    :description "Query durable workspace memory across facts, code symbols, diagnostics, past changes, or the living audit transcript. Supports plain filters, human effective dates (on='2025-06-15'), step time-travel (as_of=N), or raw Datalog joins."
    :inputSchema {:type "object"
                  :properties {"kind"    {:type "string" :enum ["facts" "symbols" "diagnostics" "changes" "transcript"]}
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
    :description "Persistent ~12 ms living workspace REPL for exact BigInt/Decimal/Ratio math, JSON/file transforms, and Datalog queries (`wb-db`, `wb-q`, `slurp`, `spit`, `read-json`, `sh`, `#json|...|`, `#time\"...\"`, `#d[...]`). Every run is captured with stdout and auto-recorded into the replayable audit notebook. Pass debug_id+action to inspect or resume a suspended error in place."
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
   (wb-view/start! wb (fn [tid] (undo-tx! wb tid)) opts)))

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
