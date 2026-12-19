;; dev.mcp.workbench.index — Parallel CST/LSP Indexing, Shaped Token-Lean Outlines,
;; Batch Slicing, Live TSQuery, AST & Delimiter Balance.

(ns ^:native dev.mcp.workbench.index
  "Parallel polyglot indexing into Datom and token-lean `inspect` handler."
  (:require [clojure.string :as str]
            [datom]
            [datom.store.durable :as durable]
            [dev.mcp.workbench.env :as wb-env]
            [dev.mcp.workbench.graph :as wb-graph]
            [dev.mcp.workbench.lsp :as wb-lsp]
            [dev.mcp.workbench.memory :as wb-mem]
            [dev.source.change :as ch]
            [dev.source.polyglot :as poly]
            [dev.source.treesitter :as ts]))

;; ── Tool Resolvers ───────────────────────────────────────────────────────────

(defn resolve-lsp-argv [wb raw-lsp allow-nix?]
  (cond
    (and (vector? raw-lsp) (seq raw-lsp)) (mapv str raw-lsp)
    (= raw-lsp "auto")
    (let [st (wb-env/detect-stack (:root wb) {:allow-nix? allow-nix?})]
      (get-in st [:lsp :argv]))
    :else nil))

(defn resolve-verify-spec [wb raw-verify allow-nix?]
  (cond
    (and (vector? raw-verify) (seq raw-verify)) {:argv (mapv str raw-verify) :source :explicit}
    (= raw-verify "auto")
    (let [st (wb-env/detect-stack (:root wb) {:allow-nix? allow-nix?})]
      (:verify st))
    :else nil))

;; ── Diagnostics & Symbol Indexing into Lean v4 Datom Schema ──────────────────

(defn- sync-file-diagnostics! [wb file-key diags]
  (let [conn (:conn (:memory wb))
        db (datom/db conn)
        old-eids (vec (datom/eids-by db :code.diag/file file-key))
        retracts (mapv (fn [eid] [:db/retractEntity eid]) old-eids)
        adds (vec (map-indexed
                   (fn [idx d]
                     {:db/id (- -1 idx)
                      :code.diag/key (str file-key "#" (:line d) "#" (:col d) "#" idx)
                      :code.diag/file file-key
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

(defn- build-file-record [tid file-key root-alias file-basis lang eng edges sym-count tree]
  (let [callees (wb-graph/extract-callee-names (:calls tree))
        imports (wb-graph/extract-imported-modules (:imports tree))]
    (cond-> {:db/id tid
             :wb.file/path file-key
             :wb.file/root (or root-alias "default")
             :wb.file/basis file-basis
             :wb.file/lang (name lang)
             :wb.file/engine eng
             :wb.file/sym-count sym-count
             :wb.file/edge-count (count edges)
             :wb.file/edges edges}
      (seq callees) (assoc :wb.file/callee-names callees)
      (seq imports) (assoc :wb.file/imported-modules imports))))

(defn index-file-into-datom!
  ([wb file-ref lsp-argv] (index-file-into-datom! wb file-ref lsp-argv {}))
  ([wb file-ref lsp-argv opts]
   (let [{:keys [root key abs root-abs]} (wb-graph/resolve-file wb file-ref (:root opts))
         src (ec.io.files/read abs)
         tree (poly/read-tree src key opts)
         lang (:lang tree)
         file-basis (:basis tree)
         eng (name (or (:engine tree) :cst))
         syms-res (if (and (vector? lsp-argv) (seq lsp-argv))
                    (wb-lsp/sync-and-symbols! (:lsp-pool wb) root-abs lsp-argv abs key lang file-basis src)
                    {:ok true :source eng :diagnostics []
                     :symbols (mapv (fn [nd]
                                      {:file key :lang (name lang)
                                       :name (or (:qname nd) (:name nd))
                                       :kind (name (:kind nd)) :line (:line nd)
                                       :basis file-basis :source eng})
                                    (poly/outline tree))})]
     (if-not (:ok syms-res)
       syms-res
       (let [conn (:conn (:memory wb))
             db (datom/db conn)
             old-sym-eids (vec (datom/eids-by db :code.sym/file key))
             old-file-ent (datom/entity db [:wb.file/path key])
             ;; Retract old file entity so stale cardinality-many callee/import values are replaced cleanly
             retracts (cond-> (mapv (fn [eid] [:db/retractEntity eid]) old-sym-eids)
                        old-file-ent (conj [:db/retractEntity (:db/id old-file-ent)]))
             next-tid (atom -1)
             tx-rows (mapv (fn [s]
                             {:db/id (swap! next-tid dec)
                              :code.sym/key (str (:file s) "#" (:name s) "#" (:line s))
                              :code.sym/file (:file s)
                              :code.sym/lang (:lang s)
                              :code.sym/name (:name s)
                              :code.sym/kind (:kind s)
                              :code.sym/line (:line s)})
                           (:symbols syms-res))
             edges (wb-graph/file-edges key tree)
             file-rec (build-file-record (swap! next-tid dec) key root file-basis lang (:source syms-res) edges (count tx-rows) tree)
             all-tx (vec (concat retracts tx-rows [file-rec]))
             diag-n (if (= "lsp" (:source syms-res))
                      (sync-file-diagnostics! wb key (:diagnostics syms-res))
                      0)]
         (when (seq all-tx)
           (datom/transact! conn all-tx)
           (when (:store (:memory wb)) (durable/sync! (:store (:memory wb)))))
         (wb-mem/notify-view! wb)
         {:ok true :file key :root root :lang (name lang) :basis file-basis :engine eng
          :source (:source syms-res) :warm? (boolean (:warm? syms-res))
          :symbols_count (count tx-rows) :edges_count (count edges) :diagnostics_count diag-n
          :symbols (:symbols syms-res) :diagnostics (or (:diagnostics syms-res) [])})))))

(defn- parse-dirty-entries
  "Parse dirty file entries using parallel native Tree-sitter batch when available."
  [dirty-entries opts]
  (let [ts-items (atom [])
        ts-indices (atom [])
        out (atom (vec (repeat (count dirty-entries) nil)))]
    (doseq [[idx item] (map-indexed vector dirty-entries)]
      (let [lang (poly/detect-lang (:key item))]
        (if (contains? #{:enchant :org :text} lang)
          (swap! out assoc idx (poly/read-tree (:src item) (:key item) opts))
          (do
            (swap! ts-items conj {:lang lang :src (:src item) :key (:key item)})
            (swap! ts-indices conj idx)))))
    (when (seq @ts-items)
      (let [batch-res (ts/outline-batch @ts-items opts)]
        (doseq [[b-idx orig-idx] (map-indexed vector @ts-indices)]
          (let [item (nth dirty-entries orig-idx)
                tso (nth batch-res b-idx)
                tree (if tso
                       (poly/ts-outline->tree (:src item) (:lang (nth @ts-items b-idx)) tso)
                       (poly/read-tree (:src item) (:key item) opts))]
            (swap! out assoc orig-idx tree)))))
    @out))

(defn index-files-batch-cst!
  "Incrementally index `file-refs` (skipping files whose SHA-256 basis is unchanged
   in Datom) via parallel Tree-sitter batch parsing and entity-budgeted Datom
   transactions, followed by automatic WAL checkpointing."
  ([wb file-refs] (index-files-batch-cst! wb file-refs {}))
  ([wb file-refs opts]
   (let [conn (:conn (:memory wb))
         db0 (datom/db conn)
         force? (boolean (:force? opts))
         max-entities (let [me (:entity-budget opts)] (if (and (int? me) (> me 0)) me 220))
         file-results (atom [])
         dirty-entries (atom [])
         skipped (atom 0)]
     ;; Phase 1: Lightweight 2-attr AEVT basis lookup (never loads :wb.file/edges or 6-way joins!)
     (let [existing-files (reduce (fn [m [e p b]]
                                    (assoc m p {:eid e :basis b}))
                                  {}
                                  (datom/q '[:find ?e ?p ?b
                                             :where [?e :wb.file/path ?p]
                                                    [?e :wb.file/basis ?b]]
                                           db0))]
       (doseq [fref file-refs]
         (let [{:keys [root key abs]} (wb-graph/resolve-file wb fref (:root opts))
               src (ec.io.files/read abs)
               cur-basis (poly/basis src)
               prev-meta (get existing-files key)]
           (if (and (not force?) prev-meta (= cur-basis (:basis prev-meta)))
             (do
               (swap! skipped inc)
               (swap! file-results conj {:ok true :file key :root root :basis cur-basis :unchanged? true
                                         :engine "cached" :source "cached"
                                         :symbols_count 0 :edges_count 0 :diagnostics_count 0}))
             (swap! dirty-entries conj {:root root :key key :abs abs :src src :basis cur-basis
                                        :prev-eid (:eid prev-meta)})))))
     ;; Phase 2: Parallel Tree-sitter parsing of all dirty files
     (let [dirty @dirty-entries
           trees (if (seq dirty) (parse-dirty-entries dirty opts) [])
           pending-ops (atom [])
           pending-count (atom 0)
           next-tid (atom -1)
           flush-tx! (fn []
                       (when (seq @pending-ops)
                         (datom/transact! conn @pending-ops)
                         (reset! pending-ops [])
                         (reset! pending-count 0)
                         (reset! next-tid -1)))]
       ;; Phase 3: Entity-budgeted Datom transactions (~220 entities/tx — peak throughput!)
       (doseq [[item tree] (map vector dirty trees)]
         (let [{:keys [root key basis prev-eid]} item
               lang (:lang tree)
               eng (name (or (:engine tree) :cst))
               outline (poly/outline tree)
               edges (wb-graph/file-edges key tree)
               old-eids (if prev-eid (vec (datom/eids-by db0 :code.sym/file key)) [])
               file-entity-cost (+ 1 (count outline) (count old-eids) (if prev-eid 1 0))]
           (when (and (pos? @pending-count) (> (+ @pending-count file-entity-cost) max-entities))
             (flush-tx!))
           (when prev-eid
             (swap! pending-ops conj [:db/retractEntity prev-eid]))
           (doseq [eid old-eids]
             (swap! pending-ops conj [:db/retractEntity eid]))
           (doseq [nd outline]
             (swap! pending-ops conj {:db/id (swap! next-tid dec)
                                      :code.sym/key (str key "#" (or (:qname nd) (:name nd)) "#" (:line nd))
                                      :code.sym/file key
                                      :code.sym/lang (name lang)
                                      :code.sym/name (or (:qname nd) (:name nd))
                                      :code.sym/kind (name (:kind nd))
                                      :code.sym/line (:line nd)}))
           (swap! pending-ops conj (build-file-record (swap! next-tid dec) key root basis lang eng edges (count outline) tree))
           (swap! pending-count + file-entity-cost)
           (swap! file-results conj {:ok true :file key :root root :lang (name lang) :basis basis
                                     :engine eng :source eng :symbols_count (count outline)
                                     :edges_count (count edges) :diagnostics_count 0})
           (when (>= @pending-count max-entities)
             (flush-tx!))))
       (flush-tx!)
       ;; Phase 4: Single durable sync + automatic WAL checkpoint compaction
       (let [dirty-n (count dirty)
             ckpt (when (and (pos? dirty-n) (:store (:memory wb)))
                    (durable/sync! (:store (:memory wb)))
                    (wb-mem/maybe-checkpoint! (:memory wb) (>= dirty-n 8)))]
         (when (pos? dirty-n)
           (wb-mem/notify-view! wb))
         {:results @file-results
          :dirty_count dirty-n
          :skipped_unchanged @skipped
          :checkpointed? (boolean (:checkpointed? ckpt))})))) )

;; ── Token-Lean Outline Shaping & Batch Slicing ───────────────────────────────

(def ^:private container-kinds
  #{:class :struct :trait :interface :enum :impl :mod :ns :defprotocol :defrecord :section})

(defn- signature-line [src start end]
  (let [s (max 0 (or start 0))
        e (min (count src) (or end (count src)))
        slice (if (< s e) (ch/slice src s (min e (+ s 240))) "")
        first-ln (first (str/split-lines slice))]
    (str/trim (or first-ln ""))))

(defn shape-outline
  "Shape a file outline for token-lean agent consumption:
   - `depth`: `\"classes\"` (containers only), `\"top\"` (top-level decls without nested `A.b`), or `\"all\"`
   - `filter`: case-insensitive substring filter on `qname` / `kind`
   - `signatures-only?`: compact `{qname kind line signature}` without byte offsets."
  [src items {:keys [depth filter-str signatures-only?]}]
  (let [d (str (or depth "all"))
        fl (when (and (string? filter-str) (not (str/blank? filter-str)))
             (str/lower-case filter-str))
        step1 (case d
                "classes" (filterv #(contains? container-kinds (:kind %)) items)
                "top"     (filterv #(not (str/includes? (str (or (:qname %) (:name %))) ".")) items)
                items)
        step2 (if fl
                (filterv #(str/includes?
                           (str/lower-case (str (or (:qname %) (:name %)) " " (name (:kind %))))
                           fl)
                         step1)
                step1)]
    (if signatures-only?
      (mapv (fn [nd]
              {:qname (or (:qname nd) (:name nd))
               :kind (name (:kind nd))
               :line (:line nd)
               :signature (signature-line src (:start nd) (:end nd))})
            step2)
      step2)))

(defn- slice-one-node [wb file-key src tree node-target]
  (let [matches (poly/find-matches tree node-target)]
    (if-let [nd (first matches)]
      (let [wh (wb-mem/whispers-for wb file-key (or (:qname nd) (:name nd)))]
        (cond-> {:ok true :file file-key :lang (name (:lang tree))
                 :engine (name (or (:engine tree) :cst))
                 :basis (:basis tree)
                 :balanced? (poly/balanced? tree) :node nd
                 :text (ch/slice src (:start nd) (:end nd))}
          (seq wh) (assoc :whispers wh)
          (> (count matches) 1)
          (assoc :other_matches
                 (mapv (fn [m] {:qname (:qname m) :kind (name (:kind m)) :line (:line m) :id (:id m)})
                       (rest matches)))))
      {:ok false :error (str "symbol/node not found: " node-target) :file file-key :basis (:basis tree)})))

(defn- slice-batch-nodes [wb file-key src tree node-targets]
  (let [results (mapv #(slice-one-node wb file-key src tree %) node-targets)]
    {:ok (every? :ok results)
     :file file-key
     :lang (name (:lang tree))
     :engine (name (or (:engine tree) :cst))
     :basis (:basis tree)
     :count (count results)
     :nodes (mapv (fn [t r]
                    (if (:ok r)
                      (cond-> {:target t :ok true :node (:node r) :text (:text r)}
                        (seq (:whispers r)) (assoc :whispers (:whispers r)))
                      {:target t :ok false :error (:error r)}))
                  node-targets results)}))

(defn- slice-cross-file [wb slices allow-nix? explicit-root]
  ;; Cache parsed trees per file so multiple slices from the same file parse once!
  (let [cache (atom {})
        load-file (fn [fref r-arg]
                    (let [{:keys [key abs]} (wb-graph/resolve-file wb fref r-arg)]
                      (if-let [hit (get @cache key)]
                        hit
                        (let [src (ec.io.files/read abs)
                              tree (poly/read-tree src key {:allow-nix? allow-nix?})
                              entry {:key key :src src :tree tree}]
                          (swap! cache assoc key entry)
                          entry))))
        results (mapv (fn [sl]
                        (try
                          (let [f (str (or (get sl "file") ""))
                                nd (get sl "node")
                                r-arg (or (get sl "root") explicit-root)
                                {:keys [key src tree]} (load-file f r-arg)]
                            (if (some? nd)
                              (slice-one-node wb key src tree nd)
                              {:ok true :file key :basis (:basis tree)
                               :outline (shape-outline src (poly/outline tree)
                                                       {:depth (get sl "depth")
                                                        :filter-str (get sl "filter")
                                                        :signatures-only? (boolean (get sl "signatures_only"))})}))
                          (catch e
                            {:ok false :file (get sl "file") :node (get sl "node") :error (str e)})))
                      slices)]
    {:ok (every? :ok results) :mode "slices" :count (count results) :slices results}))

;; ── Live TSQuery & Delimiter Balance ─────────────────────────────────────────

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
  (let [targets (wb-graph/resolve-target-files wb file (:files opts) (or (:max-files opts) 60) (:root opts))
        all-matches (atom [])
        max-total (or (:limit opts) 200)]
    (doseq [fkey targets]
      (when (< (count @all-matches) max-total)
        (let [{:keys [abs]} (wb-graph/resolve-file wb fkey)
              src (try (ec.io.files/read abs) (catch _ ""))
              lang (poly/detect-lang fkey)
              qr (ts/query lang src scm-query opts)]
          (when (:ok qr)
            (doseq [m (:matches qr)]
              (when (< (count @all-matches) max-total)
                (swap! all-matches conj (assoc m
                                               :file fkey
                                               :lang (name lang)
                                               :captures_map (captures->map (:captures m))))))))))
    {:ok true :query "ts_query" :scm scm-query :files_scanned (count targets)
     :count (count @all-matches) :matches @all-matches}))

(defn check-delimiter-balance
  "Fast delimiter balance scanner returning `{:ok true}` or pinpointing the exact
   unclosed opening delimiter line/column."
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

;; ── `inspect` Entrypoint ─────────────────────────────────────────────────────

(defn handle-inspect! [wb args]
  (try
    ;; Register any ad-hoc multi-root mappings passed on `inspect`
    (when (map? (get args "roots"))
      (wb-graph/register-roots! wb (get args "roots")))
    (let [allow-nix? (boolean (get args "allow_nix"))
          lsp-argv (resolve-lsp-argv wb (or (get args "lsp") (get args "lsp_cmd")) allow-nix?)
          scope (get args "scope")
          query (get args "query")
          search-q (get args "search")
          root-arg (get args "root")
          file (get args "file")
          files (get args "files")
          node (get args "node")
          nodes (get args "nodes")
          slices (get args "slices")
          verbose? (boolean (get args "verbose"))]
      (cond
        ;; Cross-file batch slicing in one MCP call
        (and (vector? slices) (seq slices))
        (slice-cross-file wb slices allow-nix? root-arg)

        ;; Hybrid symbol + literal search
        (and (string? search-q) (not (str/blank? search-q)))
        (wb-graph/search-workspace wb search-q {:file (when (and (string? file) (seq file)) file)
                                                :files (when (and (vector? files) (seq files)) files)
                                                :root root-arg
                                                :max-files (get args "max_files")
                                                :limit (get args "limit")})

        ;; Live Tree-sitter S-expression query
        (or (= query "ts_query") (and (string? (get args "ts_query")) (seq (get args "ts_query"))))
        (let [scm (str (or (get args "ts_query") ""))]
          (if (str/blank? scm)
            {:ok false :error "provide 'ts_query' Tree-sitter S-expression string"}
            (run-ts-query-workspace wb scm file {:allow-nix? allow-nix?
                                                 :root root-arg
                                                 :files (when (and (vector? files) (seq files)) files)
                                                 :max-files (get args "max_files")
                                                 :limit (get args "limit")})))

        ;; Delimiter balance diagnostics
        (and (= query "balance") (string? file) (seq file))
        (let [{:keys [key abs]} (wb-graph/resolve-file wb file root-arg)
              src (ec.io.files/read abs)]
          (assoc (check-delimiter-balance src) :file key :query "balance"))

        ;; Named Tree-sitter AST dump
        (and (= query "ast") (string? file) (seq file))
        (let [{:keys [key abs]} (wb-graph/resolve-file wb file root-arg)
              src (ec.io.files/read abs)
              lang (poly/detect-lang key)]
          (ts/parse lang src {:allow-nix? allow-nix?
                              :max-depth (or (get args "max_depth") 12)
                              :max-nodes (or (get args "limit") 500)}))

        ;; Reverse-indexed Datom code-graph queries
        (contains? #{"callers" "callees" "imports" "importers"} query)
        (wb-graph/query-code-graph wb query node file (get args "limit") root-arg)

        ;; Whole-repo (or named-root) parallel incremental index with auto-checkpoint
        (= scope "repo")
        (let [target-root (or root-arg "default")
              root-abs (get @(:roots wb) target-root)
              _ (when-not root-abs
                  (throw (ex-info (str "unknown workspace root: " target-root) {:root target-root})))
              stack (wb-env/detect-stack root-abs {:allow-nix? allow-nix?})
              max-f (or (get args "max_files") 40)
              discovered (cond
                           (and (vector? files) (seq files))
                           (mapv #(wb-graph/format-file-ref target-root (str %)) files)
                           (and (string? file) (seq file))
                           (wb-graph/resolve-target-files wb file nil max-f target-root)
                           :else
                           (mapv #(wb-graph/format-file-ref target-root %)
                                 (wb-env/discover-files root-abs {:max-files max-f})))
              batch (if (seq lsp-argv)
                      {:results (mapv #(index-file-into-datom! wb % lsp-argv {:allow-nix? allow-nix?}) discovered)
                       :skipped_unchanged 0 :dirty_count (count discovered) :checkpointed? false}
                      (index-files-batch-cst! wb discovered {:allow-nix? allow-nix?
                                                             :force? (boolean (get args "force"))}))
              results (:results batch)
              ;; Token-lean default: omit unchanged cached files unless verbose=true!
              reported-files (if verbose?
                               results
                               (filterv #(not (:unchanged? %)) results))]
          {:ok (every? :ok results)
           :root target-root
           :roots (keys @(:roots wb))
           :stack stack
           :treesitter (ts/status)
           :files_indexed (count (filter :ok results))
           :files_updated (count (filter #(and (:ok %) (not (:unchanged? %))) results))
           :skipped_unchanged (:skipped_unchanged batch)
           :checkpointed? (boolean (:checkpointed? batch))
           :symbols_total (reduce + 0 (map #(if (:unchanged? %) 0 (or (:symbols_count %) 0)) results))
           :edges_total (reduce + 0 (map #(if (:unchanged? %) 0 (or (:edges_count %) 0)) results))
           :diagnostics_total (reduce + 0 (map #(or (:diagnostics_count %) 0) results))
           :files (mapv #(select-keys % [:file :root :lang :basis :engine :source :symbols_count :edges_count :unchanged? :diagnostics_count])
                        reported-files)})

        ;; Explicit multi-file index
        (and (vector? files) (seq files))
        (let [frefs (mapv #(wb-graph/format-file-ref (or root-arg "default") (str %)) files)
              results (if (seq lsp-argv)
                        (mapv #(index-file-into-datom! wb % lsp-argv {:allow-nix? allow-nix?}) frefs)
                        (:results (index-files-batch-cst! wb frefs {:allow-nix? allow-nix? :force? (boolean (get args "force"))})))]
          {:ok (every? :ok results)
           :files_indexed (count (filter :ok results))
           :symbols_total (reduce + 0 (map #(or (:symbols_count %) 0) results))
           :edges_total (reduce + 0 (map #(or (:edges_count %) 0) results))
           :files results})

        ;; Semantic LSP references / hover
        (and (string? file) (contains? #{"references" "hover"} query))
        (if-not (seq lsp-argv)
          {:ok false :error "no LSP available for references/hover (pass lsp='auto' with allow_nix=true or explicit lsp argv)"}
          (let [{:keys [key abs root-abs]} (wb-graph/resolve-file wb file root-arg)
                src (ec.io.files/read abs)
                lang (poly/detect-lang key)
                ln (or (get args "line") 1)
                col (or (get args "character") 0)]
            (if (= query "references")
              (wb-lsp/references! (:lsp-pool wb) root-abs lsp-argv abs lang src ln col)
              (wb-lsp/hover! (:lsp-pool wb) root-abs lsp-argv abs lang src ln col))))

        ;; Single file outline (with shaping!), batch `nodes`, single `node` slice, or LSP index
        (and (string? file) (seq file))
        (let [{:keys [key abs]} (wb-graph/resolve-file wb file root-arg)
              src (ec.io.files/read abs)
              tree (poly/read-tree src key {:allow-nix? allow-nix?})]
          (cond
            (and (vector? nodes) (seq nodes))
            (slice-batch-nodes wb key src tree nodes)

            (some? node)
            (slice-one-node wb key src tree node)

            (or (boolean (get args "index")) (seq lsp-argv))
            (index-file-into-datom! wb key lsp-argv {:allow-nix? allow-nix?})

            :else
            (let [wh (wb-mem/whispers-for wb key nil)
                  raw-out (poly/outline tree)
                  shaped (shape-outline src raw-out {:depth (get args "depth")
                                                     :filter-str (get args "filter")
                                                     :signatures-only? (boolean (get args "signatures_only"))})
                  lim (let [l (get args "limit")] (when (and (int? l) (> l 0)) l))
                  final-out (if (and lim (> (count shaped) lim)) (vec (take lim shaped)) shaped)]
              (cond-> {:ok true :file key :lang (name (:lang tree))
                       :engine (name (or (:engine tree) :cst))
                       :basis (:basis tree)
                       :balanced? (poly/balanced? tree) :errors (:errors tree)
                       :outline_total (count raw-out)
                       :outline_count (count final-out)
                       :outline final-out}
                (not (boolean (get args "signatures_only"))) (assoc :imports (:imports tree))
                (and lim (> (count shaped) lim)) (assoc :truncated? true)
                (seq wh) (assoc :whispers wh)))))

        ;; Default: workspace stack, roots + Tree-sitter summary
        :else
        (let [target-root (or root-arg "default")
              root-abs (get @(:roots wb) target-root (:root wb))
              stack (wb-env/detect-stack root-abs {:allow-nix? allow-nix?})]
          {:ok true :root target-root :roots @(:roots wb) :stack stack
           :treesitter (ts/status)
           :files_sample (vec (take 25 (wb-env/discover-files root-abs {:max-files 25})))})))
    (catch e
      {:ok false :error (str e)})))
