;; dev.mcp.workbench — Thin Public Facade for the Polyglot Living Workbench (v4).
;;
;; Attached when `ec mcp --workbench` runs (zero `env.ec` required).
;; Delegates to focused internal modules:
;;   - `dev.mcp.workbench.memory`  (lean ECR2 schema, remember/recall, whispers, auto-checkpoint)
;;   - `dev.mcp.workbench.diff`    (multi-hunk unified diffs with 3 lines of context)
;;   - `dev.mcp.workbench.graph`   (multi-root paths, reverse-indexed callers/importers, hybrid search, affected tests)
;;   - `dev.mcp.workbench.index`   (parallel Tree-sitter indexing, shaped outlines, batch nodes/slices, TSQuery)
;;   - `dev.mcp.workbench.edit`    (WAL atomic edits, verify="affected", lazy dev.review, undo)
;;   - `dev.mcp.workbench.daemon`  (shared warm Unix-socket `.enchant/workbench.sock` daemon & auto-attach)
;;   - `dev.mcp.workbench.verify`  (LAZY-LOADED on first `verify` call — logic/proof/optimizer/sandbox)
;;   - `dev.mcp.workbench.view`    (LAZY-LOADED on first `board` call — live OKLCH browser UI)

(ns ^:native dev.mcp.workbench
  "Thin public facade for the Enchant Polyglot Living Workbench (v4)."
  (:require [datom]
            [dev.mcp.workbench.edit :as wb-edit]
            [dev.mcp.workbench.graph :as wb-graph]
            [dev.mcp.workbench.index :as wb-index]
            [dev.mcp.workbench.lsp :as wb-lsp]
            [dev.mcp.workbench.memory :as wb-mem]))

;; ── Lazy Loaders for Heavy Optional Subsystems (`verify` & `board`) ──────────
;; Resolve via `(eval 'ns/fn)` after dynamic `(require 'ns)` and cache in an atom
;; so JIT tier-up of `call-tool!` never bakes an unresolved symbol before load.

(def ^:private verify-fn-atom (atom nil))
(def ^:private view-fns-atom (atom nil))

(defn- get-verify-fn! []
  (or @verify-fn-atom
      (do
        (require 'dev.mcp.workbench.verify)
        (let [f (eval 'dev.mcp.workbench.verify/handle-verify!)]
          (reset! verify-fn-atom f)
          f))))

(defn- get-view-fns! []
  (or @view-fns-atom
      (do
        (require 'dev.mcp.workbench.view)
        (let [fns {:start!  (eval 'dev.mcp.workbench.view/start!)
                   :stop!   (eval 'dev.mcp.workbench.view/stop!)
                   :notify! (eval 'dev.mcp.workbench.view/notify!)}]
          (reset! view-fns-atom fns)
          fns))))

(defn- notify-view-if-loaded! [wb]
  (when-let [vfns @view-fns-atom]
    (when @(:view-handle wb)
      (try ((:notify! vfns) wb) (catch _ nil)))))

;; ── Active Workbench Registry & Lean Scratchpad Prelude ──────────────────────

(def ^:private active-wb (atom nil))

;; Lean prelude: skips eager `logic` & `logic.proof` requires on cold boot
;; (loaded lazily if user calls them in scratchpad).
(def ^:private workbench-prelude
  "(require '[clojure.string :as str] '[clojure.set :as set]
            '[datom] '[datom.time :as dtime]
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
   (defn wb-roots [] (dev.mcp.workbench/current-roots))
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

(defn current-roots
  "Return the active multi-root alias -> canonical path map."
  []
  (when-let [wb @active-wb]
    @(:roots wb)))

(defn current-edges
  "Return indexed Tree-sitter call/import edges (for one file or whole repo)."
  [file]
  (when-let [db (current-db)]
    (if (and (string? file) (seq file))
      (wb-mem/edges-for-file db file)
      (wb-mem/all-edges db))))

(defn current-symbols
  "Return indexed Tree-sitter symbols (for one file or whole repo)."
  [file]
  (when-let [db (current-db)]
    (if (and (string? file) (seq file))
      (let [eids (vec (datom/eids-by db :code.sym/file file))]
        (if (seq eids) (datom/pull-many db '[*] eids) []))
      (wb-mem/pull-all db :code.sym/key))))

(defn record-eval-cell!
  "Append one scratchpad evaluation cell + `#+RESULTS:` block to the living `.ec.org` transcript."
  [wb code res]
  (wb-mem/record-eval-cell! wb code res))

;; ── MCP Tool Schemas (7 Domain-First Verbs, v4 Upgraded) ─────────────────────

(def tool-specs
  [{:name        "inspect"
    :description "Tree-sitter-powered understanding of ANY language (35+ extensions & dialects including .pyj/.recipe/.pyx/.mjs/.hpp + 100+ via zero-link Nix). Pass scope='repo' for parallel incremental indexing (omits unchanged files unless verbose=true; supports multi-root via roots/root); pass file with depth ('classes'|'top'|'all'), signatures_only=true, filter='...', node, or batch nodes:[...] / cross-file slices:[{file,node}]; pass query='callers'|'callees'|'imports'|'importers' for O(matching files) reverse-indexed graph traversal; pass query='ts_query' + ts_query='(...)' for live Tree-sitter queries; pass search='...' for hybrid index-backed search; or pass lsp='auto' for warm LSP."
    :inputSchema {:type "object"
                  :properties {"scope"           {:type "string" :enum ["repo"]}
                               "root"            {:type "string" :description "Named workspace root alias (default 'default')"}
                               "roots"           {:type "object" :description "Register named multi-root mappings e.g. {\"upstream\": \"/path/a\", \"target\": \"/path/b\"}"}
                               "file"            {:type "string"}
                               "files"           {:type "array" :items {:type "string"}}
                               "node"            {:description "Symbol name, qualified name (Class.method), kind:name (impl:Buffer), name:line, or node id"}
                               "nodes"           {:type "array" :description "Batch-slice multiple symbols from one file in a single call"}
                               "slices"          {:type "array" :description "Batch-slice across multiple files: [{file, node?, root?, depth?, filter?, signatures_only?}]"}
                               "depth"           {:type "string" :enum ["classes" "top" "all"] :description "Shape file outline: 'classes' (containers only), 'top' (top-level decls), or 'all'"}
                               "signatures_only" {:type "boolean" :description "Return compact {qname, kind, line, signature} outline without byte offsets/imports"}
                               "filter"          {:type "string" :description "Case-insensitive substring filter on outline symbol names/kinds"}
                               "verbose"         {:type "boolean" :description "Include unchanged cached files in scope='repo' output (default false)"}
                               "search"          {:type "string" :description "Hybrid index-backed search across repo/file returning line + enclosing symbol"}
                               "query"           {:type "string" :enum ["callers" "callees" "imports" "importers" "ts_query" "ast" "balance" "references" "hover"]}
                               "ts_query"        {:type "string" :description "Tree-sitter S-expression pattern like '(function_item name: (identifier) @fn)'"}
                               "limit"           {:type "integer"}
                               "force"           {:type "boolean" :description "Force re-index unchanged files on scope='repo'"}
                               "index"           {:type "boolean" :description "Store discovered symbols & call/import edges in workspace memory"}
                               "line"            {:type "integer"}
                               "character"       {:type "integer"}
                               "lsp"             {:description "'auto' or explicit LSP argv"}
                               "allow_nix"       {:type "boolean" :description "Allow zero-link persistent Nix provisioning for Tree-sitter grammars or LSPs"}
                               "max_files"       {:type "integer"}}}}

   {:name        "change"
    :description "Transactional Tree-sitter structural edits in ANY language with true multi-hunk unified diffs (3 context lines). Supports replacing/inserting (position: replace|before|after|append_inside), creating files (create=true), speculative competing candidates (candidates + promote: best|first|none), human approval gates (require_approval=true, approve, reject), graph-driven targeted testing (verify='affected'), and one-click undo. Pre-validates syntax with Tree-sitter before touching disk, runs verify ('affected'|'auto'|argv) + verify_lsp inside a WAL transaction, auto-rolls back on failure, and distills blocked attempts into institutional memory lessons."
    :inputSchema {:type "object"
                  :properties {"label"            {:type "string" :description "Human-readable description of this change"}
                               "edits"            {:type "array" :description "Array of {file, root?, basis?, node+text+position?(replace|before|after|append_inside) | changes:[[from to text]] | create:true+text}"}
                               "candidates"       {:type "array" :description "Speculative what-if candidates [{label, edits, verify?}] evaluated & rolled back cleanly"}
                               "promote"          {:type "string" :enum ["none" "first" "best"] :description "Automatically apply winning speculative candidate"}
                               "verify"           {:description "'affected' (walk reverse Datom graph to run only impacted tests), 'auto' (persistent Nix-cached tsc/ruff/cargo/go), or explicit argv vector"}
                               "verify_lsp"       {:description "'auto' or explicit LSP argv; any error diagnostic triggers auto-rollback"}
                               "allow_nix"        {:type "boolean" :description "Allow zero-link persistent Nix provisioning for verifier/LSP"}
                               "dry_run"          {:type "boolean" :description "Preview unified hunk diffs and Tree-sitter syntax check without writing disk"}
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
    :description "Query durable workspace memory across facts, code symbols, O(files) codebase stats, diagnostics, past changes, or the living audit transcript. Supports plain filters, file/directory/root prefixes, human effective dates (on='2025-06-15'), step time-travel (as_of=N), or raw multi-root Datalog joins."
    :inputSchema {:type "object"
                  :properties {"kind"    {:type "string" :enum ["facts" "symbols" "stats" "diagnostics" "changes" "transcript"]}
                               "root"    {:type "string" :description "Optional named workspace root filter for symbols"}
                               "entity"  {:type "string"}
                               "attr"    {:type "string"}
                               "tag"     {:type "string"}
                               "file"    {:type "string"}
                               "search"  {:type "string"}
                               "on"      {:description "Effective real-world date (ISO-8601 like '2025-06-15' or epoch ms)"}
                               "as_of"   {:type "integer" :description "Historical step number for time-travel"}
                               "datalog" {:type "string" :description "Optional raw Datalog join over facts, :code.sym/*, :wb.file/*, :code.diag/*, or :wb.tx/*"}
                               "limit"   {:type "integer"}}}}

   {:name        "verify"
    :description "Honest exact checks (lazy-loaded on first use): mode='prove' (certified Bool/linear-Int theorem proving), mode='optimize' (exact integer/Ratio shard/bin partitioning — exact branch-and-bound for <=14 items/<=6 bins, honestly labeled LPT otherwise), mode='search' (uKanren relational search), or mode='sandbox' (capability-sealed zero-side-effect what-if eval)."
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
    :description "Persistent ~12 ms living workspace REPL for exact BigInt/Decimal/Ratio math, JSON/file transforms, and multi-root Datalog/code-graph queries (`wb-db`, `wb-q`, `wb-roots`, `wb-edges`, `wb-symbols`, `slurp`, `spit`, `read-json`, `sh`, `#json|...|`, `#time\"...\"`, `#d[...]`). Every run is captured with stdout and auto-recorded into the replayable audit notebook. Pass debug_id+action to inspect or resume a suspended error in place."
    :inputSchema {:type "object"
                  :properties {"code"       {:type "string"}
                               "ns"         {:type "string"}
                               "timeout_ms" {:type "integer"}
                               "debug_id"   {:type "string"}
                               "action"     {:type "string"}
                               "restart"    {:type "string"}
                               "value"      {}}}}

   {:name        "board"
    :description "Launch, inspect, or stop the live interactive browser Workbench UI (lazy-loaded on first use; shows Codebase, verified/blocked Changes with unified hunk diffs & Undo, 2D bitemporal Knowledge, and result-first Audit Log)."
    :inputSchema {:type "object"
                  :properties {"host"  {:type "string" :description "Bind host (default 127.0.0.1)"}
                               "port"  {:type "integer" :description "Bind port (default 0 ephemeral)"}
                               "title" {:type "string"}
                               "stop"  {:type "boolean"}}}}])

;; ── Lifecycle & Dispatch ─────────────────────────────────────────────────────

(defn open-workbench!
  "Initialize polyglot workbench state attached to a `dev.mcp.server` handle."
  [root init-ns opts]
  (let [mem-only? (boolean (:memory-only? opts))
        sdir (or (:dir opts) (wb-mem/default-state-dir root))
        mem (wb-mem/open-memory! sdir mem-only?)
        tpath (when-not mem-only? (str sdir "/session.ec.org"))
        header (str "#+title: Enchant Workbench Audit Log (" (or root ".") ")\n\n")]
    (when (and tpath (not (ec.io.files/exists? tpath)))
      (ec.io.files/write tpath header))
    (let [wb {:root (or root ".")
              :roots (atom (wb-graph/normalize-roots root (:roots opts)))
              :ec-bin (:ec-bin opts)
              :dir (when-not mem-only? sdir)
              :memory mem
              :tx-log (atom {})
              :lsp-pool (atom {})
              :view-handle (atom nil)
              :notify-view! notify-view-if-loaded!
              :cell-seq (atom 0)
              :transcript-path tpath
              :transcript-buf (atom header)}]
      (reset! active-wb wb)
      (let [r (ec.eval/eval-captured (or init-ns "user") (str "(do\n" workbench-prelude "\n)"))]
        (when-not (:ok r)
          (wb-mem/close-memory! mem)
          (throw (ex-info (str "workbench prelude failed: " (:error r)) r))))
      wb)))

(defn close-workbench!
  "Stop any live view & warm LSP servers, and checkpoint/close the ECR2 store."
  [wb]
  (when wb
    (when (= @active-wb wb) (reset! active-wb nil))
    (when-let [vfns @view-fns-atom]
      (try ((:stop! vfns) wb) (catch _ nil)))
    (wb-lsp/close-all! (:lsp-pool wb))
    (wb-mem/close-memory! (:memory wb)))
  :ok)

(defn start-view!
  "Start (or return) the live interactive `ui.render.portable` web view for `wb`."
  ([wb] (start-view! wb {}))
  ([wb opts]
   (let [{:keys [start!]} (get-view-fns!)]
     (start!
      wb
      {:undo (fn [tid] (wb-edit/undo-tx! wb tid))
       :approve (fn [tid] (wb-edit/approve-tx! wb tid))
       :reject (fn [tid] (wb-edit/reject-tx! wb tid))
       :pin (fn [ent note] (wb-edit/pin-constraint! wb ent note))}
      opts))))

(defn call-tool!
  "Dispatch one of the 7 domain-first Enchanted workbench verbs."
  [wb tool-name args hooks]
  (let [a (or args {})]
    (case tool-name
      "inspect"    (wb-index/handle-inspect! wb a)
      "change"     (wb-edit/handle-change! wb a)
      "remember"   (wb-mem/remember-facts! wb a)
      "recall"     (wb-mem/recall-memory wb a)
      "verify"     ((get-verify-fn!) a (:fork! hooks))
      "scratchpad" (if (get a "debug_id")
                     ((:debug! hooks) a)
                     (let [res ((:eval! hooks) a)]
                       (wb-mem/record-eval-cell! wb (str (or (get a "code") "")) res)
                       res))
      "board"      (if (get a "stop")
                     (do (when-let [vfns @view-fns-atom]
                           (try ((:stop! vfns) wb) (catch _ nil)))
                         {:ok true :stopped true})
                     (let [h (start-view! wb {:host (get a "host")
                                              :port (get a "port")
                                              :title (get a "title")})]
                       {:ok true :url (:url h) :host (:host h) :port (:port h)}))
      {:ok false :error (str "unknown workbench tool: " tool-name)})))
