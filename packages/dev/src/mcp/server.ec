(ns ^:native dev.mcp.server
  (:require [clojure.string :as str]
            [dev.install.update :as update]
            [dev.source.edit :as edit]
            [dev.mcp.instructions :as instr]
            [dev.mcp.workbench :as wb]
            [dev.mcp.workbench.daemon :as wb-daemon]
            [dev.math :as dev-math]
            [dev.ask :as ask]
            [dev.ask.guides :as ask-guides]
            [dev.ask.telemetry :as ask-telemetry]
            [dev.realm.host :as realm-host]))

;; ============================================================================
;; dev.mcp.server — Pure-Enchant Stateful MCP JSON-RPC 2.0 Server
;;
;; 100% pure Enchant. Combines:
;;   • Living Project Realm REPL & CL/Smalltalk Debugger (`enchant_repl_*`)
;;   • Smalltalk Discoverability (`enchant_repl_discover` & `enchant_repl_inspect`)
;;   • Code Intelligence & Formal Verification (`enchant_ask`, `enchant_impact`,
;;     `enchant_verify`, `enchant_edit`)
;;   • Automatic `initialize.instructions` teaching agents the REPL-first loop!
;;
;; Auto-attaches to `.enchant/realm.sock` if a project realm is running, or
;; boots a persistent in-process project realm from `env.ec` on startup.
;; ============================================================================

(def tool-specs
  [{:name        "enchant_repl_eval"
    :description "Evaluate Enchant code inside the persistent living project realm REPL. Returns value/stdout/ns OR a suspended Common Lisp / Smalltalk debug frame (`debug_id`, `frames`, `restarts`, `proof_hints`) when an unhandled error occurs."
    :inputSchema {:type "object"
                  :properties {"code"       {:type "string" :description "Enchant expression(s) to evaluate"}
                               "ns"         {:type "string" :description "Optional target namespace"}
                               "session"    {:type "string" :description "Optional session id (default 'default')"}
                               "timeout_ms" {:type "integer" :description "Timeout in milliseconds (default 30000)"}}
                  :required ["code"]}}

   {:name        "enchant_repl_debug"
    :description "Interact with a suspended debug frame: inspect locals (`eval-in-frame`, `inspect`), fix/implement live (`redefine`), freeze repro test (`capture-example`), or resume in place (`restart` with `implement-and-retry`, `extend-protocol-and-retry`, `redefine-and-retry-frame`, `use-symbol`, `require-ns`, `stub-and-retry`, `use-value`, `abort`)."
    :inputSchema {:type "object"
                  :properties {"debug_id" {:type "string" :description "Suspended debug_id returned by enchant_repl_eval"}
                               "action"   {:type "string" :description "eval-in-frame | inspect | redefine | capture-example | restart | abort"}
                               "frame_id" {:type "integer" :description "Optional call stack frame id"}
                               "code"     {:type "string" :description "Code for eval-in-frame, redefine, implement-and-retry, extend-protocol-and-retry, or redefine-and-retry-frame"}
                               "expr"     {:type "string" :description "Optional expression to inspect inside frame"}
                               "restart"  {:type "string" :description "Restart name when action=restart"}
                               "value"    {:description "Substitute value for use-value or stub-and-retry"}
                               "args"     {:type "array" :description "Updated argument vector for retry-with-args or retry-frame"}
                               "sym"      {:type "string" :description "Symbol name for use-symbol"}
                               "ns"       {:type "string" :description "Target namespace override"}
                               "save"     {:type "boolean" :description "If true, promote implemented/fixed definition to source file"}
                               "file"     {:type "string" :description "Optional target file for save or capture-example"}
                               "expected" {:description "Expected value for capture-example"}
                               "session"  {:type "string"}}
                  :required ["debug_id" "action"]}}

   {:name        "enchant_repl_inspect"
    :description "Smalltalk moldable inspector: bounded path-navigable inspection of `*1` or any live expression (`view`: summary|keys|indexed|atom|actor|source|proof|protocol-methods|raw)."
    :inputSchema {:type "object"
                  :properties {"target"    {:type "string" :description "Expression or '*1' (default '*1')"}
                               "path"      {:type "array" :description "Drill-down path of keys/indices/':deref'"}
                               "view"      {:type "string" :description "Inspector view name (default 'summary')"}
                               "max_depth" {:type "integer"}
                               "max_items" {:type "integer"}
                               "session"   {:type "string"}}}}

   {:name        "enchant_repl_discover"
    :description "Smalltalk-style live discoverability across the project realm: `browse`, `spotter`, `doc`, `source`, `dir`, `apropos`, `find-doc`, `senders`, `impact`, `implementors`, `what-can`, `find-fn` (search pure fns by input/output example!), `proof`, `trace`, `untrace`, `trace-log`, `dirty`, `macroexpand`."
    :inputSchema {:type "object"
                  :properties {"kind"       {:type "string" :description "Discovery verb (browse|spotter|doc|source|dir|apropos|find-doc|senders|impact|implementors|what-can|find-fn|proof|trace|untrace|trace-log|dirty|macroexpand)"}
                               "target"     {:type "string" :description "Symbol, namespace, query, or expression"}
                               "args"       {:type "array" :description "Example input args for find-fn"}
                               "expected"   {:description "Expected output for find-fn"}
                               "namespaces" {:type "array" :description "Optional namespaces for find-fn"}
                               "k"          {:type "integer" :description "Max results"}
                               "limit"      {:type "integer" :description "Max trace-log entries"}
                               "session"    {:type "string"}}
                  :required ["kind"]}}

   {:name        "enchant_repl_reload"
    :description "Load or reload files and/or namespaces into the live project realm without losing session state."
    :inputSchema {:type "object"
                  :properties {"files"      {:type "array" :description "Relative file paths to reload"}
                               "namespaces" {:type "array" :description "Namespace names to reload"}
                               "session"    {:type "string"}}}}

   {:name        "enchant_repl_commit_def"
    :description "Promote a live-tested REPL definition into its `.ec`/`.ec.org` file via AST-aware structural edit (`dev.source.edit`) + atomic rollback tx + deep proof witness check."
    :inputSchema {:type "object"
                  :properties {"symbol"  {:type "string" :description "Qualified or local symbol name"}
                               "file"    {:type "string" :description "Optional file override"}
                               "code"    {:type "string" :description "Optional code override (defaults to live REPL source)"}
                               "basis"   {:type "string" :description "Source digest from a previous preview"}
                               "dry_run" {:type "boolean" :description "Preview without writing disk"}
                               "session" {:type "string"}}
                  :required ["symbol"]}}

   {:name        "enchant_repl_fork"
    :description "Speculative What-If REPL fork: run code inside an isolated child realm (`ec.realm/run-isolated {:reap? true}`) without mutating the living project realm."
    :inputSchema {:type "object"
                  :properties {"code"    {:type "string" :description "Enchant code to test in isolated child realm"}
                               "ns"      {:type "string"}
                               "session" {:type "string"}}
                  :required ["code"]}}

   {:name        "enchant_repl_status"
    :description "Inspect current project realm status: active namespace, loaded paths, suspended debug sessions, dirty unsaved REPL vars, and loaded namespace count."
    :inputSchema {:type "object"
                  :properties {"session" {:type "string"}}}}

   {:name        "enchant_memory"
    :description "Read process-wide memory counters from the attached project realm. Compare live cells, allocations, reclaimed cycles and interned names across a workload. No code execution or forced collection."
    :inputSchema {:type "object" :properties {} :additionalProperties false}}

   {:name        "enchant_ask"
    :description "Discover Enchant packages, modules, UI components, 2D/3D graphics, shaders, LiveView, Datom, stdlib APIs, runnable recipes, and project functions by natural language or structured query. Use FIRST before grepping files or guessing namespaces. Supports modes: `search` (default NL query via pure-Enchant concept map + RRF), `modules` (in-memory namespace tree), `doc` (in-memory definition & docstring), `guide` (curated recipes for `ui`|`graphics`|`liveview`|`io`|`datom`|`rig`|`logic`|`browser`|`all`), `examples` (search runnable recipes), `callers`, `impact`, and `similar`."
    :inputSchema {:type "object"
                  :properties {"query"           {:type "string" :description "Natural-language question (search/examples), namespace prefix (modules), qualified symbol `ns/fn` (doc/callers/impact/similar), or topic (guide: ui|graphics|liveview|io|datom|rig|logic|browser|all)"}
                               "mode"            {:type "string" :enum ["search" "modules" "dir" "doc" "guide" "examples" "callers" "impact" "similar"] :description "Discovery mode (default: search; `dir` lists all defs & native builtins in a namespace)"}
                               "ns"              {:type "string" :description "Optional namespace prefix filter (e.g. 'ui', 'datom', 'gaming')"}
                               "k"               {:type "integer" :description "Max results to return (default: 10)"}
                               "pure"            {:type "boolean" :description "Restrict search results to pure functions"}
                               "include_private" {:type "boolean" :description "Include private/internal definitions (default: false)"}
                               "tree"            {:type "boolean" :description "Expand full public submodule tree when mode='modules'"}}
                  :required ["query"]}}

   {:name        "enchant_impact"
    :description "Exact transitive reverse call-graph impact for a qualified function symbol."
    :inputSchema {:type "object"
                  :properties {"target" {:type "string"}}
                  :required ["target"]}}

   {:name        "enchant_verify"
    :description "Run static & deep formal verification (`ec.anf/inspect`) on an Enchant file. For individual function laws and compiler-pass translation validation use `ec prove ns/fn [--assume|--machine|--pass optimize|--policy|--cases] --json` in the project."
    :inputSchema {:type "object"
                  :properties {"file" {:type "string"}}
                  :required ["file"]}}

   {:name "enchant_notebook"
    :description "Read-only .ec.org and .bl.org editing. Start with outline, expand a cell with context or commands, learn an exact edit, find matching cells and trial a reversible rewrite. Supply the returned basis to reject stale reads. Check runs only closed arithmetic examples."
    :inputSchema {:type "object"
                  :properties {"file" {:type "string"}
                               "action" {:type "string" :enum ["outline" "context" "commands" "learn" "find" "trial" "check"]}
                               "operation" {:type "string" :enum ["thread" "thread-last" "unthread"]}
                               "basis" {:type "string"} "cell" {:type "string"}
                               "after" {:type "string"} "budget" {:type "integer"}}
                  :required ["file" "action"]}}

   {:name        "enchant_edit"
    :description "AST-aware structural edit (`replace-defn` | `add-example`) with syntax & deep verification gate."
    :inputSchema {:type "object"
                  :properties {"file"    {:type "string"}
                               "action"  {:type "string"}
                               "symbol"  {:type "string"}
                               "code"    {:type "string"}
                               "dry_run" {:type "boolean"}}
                  :required ["file" "action" "code"]}}

   {:name        "enchant_math"
    :description "Interact with the Living Mathematical Realm: E-Graph AST superoptimization + proof chains (`optimize-form`, `certify-enchant`, `verify-enchant-cert`), Lean-4 kernel pass validation (`validate-pass`), closed-loop Multiverse+E-Graph+JIT theorem proving (`open`, `status`, `prove`, `retrieve`, `edit`, `freeze`, `rewind`, `fast-forward`, `mesh`)."
    :inputSchema {:type "object"
                  :properties {"action"        {:type "string" :description "open | status | optimize-form | certify-enchant | verify-enchant-cert | validate-pass | prove | retrieve | edit | freeze | rewind | fast-forward | mesh"}
                               "export_path"   {:type "string"}
                               "name"          {:type "string"}
                               "code"          {:type "string"}
                               "ns"            {:type "string"}
                               "fn"            {:type "string"}
                               "goal"          {:type "string"}
                               "evidence"      {:type "string"}
                               "decl"          {:type "string"}
                               "new_body_hash" {:type "string"}
                               "new_type_hash" {:type "string"}
                               "k"             {:type "integer"}
                               "head"          {:type "string"}
                               "kind"          {:type "string"}
                               "tx"            {:type "integer"}
                               "cert"          {:description "Certificate map or EDN string"}
                               "peers"         {:type "array"}}
                  :required ["action"]}}])

(defn new-server
  "Create a stateful MCP server handle attached to `root` (auto-attaching to
   `<root>/.enchant/realm.sock` if present, otherwise hosting an in-process realm).
   Pass `{:workbench? true}` for the zero-`env.ec` polyglot living workbench."
  ([] (new-server "." {}))
  ([root] (new-server root {}))
  ([root opts]
   (let [workbench? (boolean (:workbench? opts))
         sock-path (when-not workbench? (or (:socket opts) (str root "/.enchant/realm.sock")))
         realm (realm-host/boot-project-realm! root opts)
         wb-state (when workbench? (wb/open-workbench! root (:init-ns realm) opts))]
     {:root         root
      :workbench?   workbench?
      :workbench    wb-state
      :notebook     (:notebook opts)
      :sock-path    sock-path
      :env          (:env opts)
      :version-info {:pkg-version   (:pkg-version opts)
                     :build-version (:build-version opts)
                     :git-rev       (:git-rev opts)}
      :math-realm    (atom nil)
      :ask-telemetry (ask-telemetry/new-tracker)
      :realm         realm})))

(def ^:private mcp-resources
  [{"uri"         "enchant://modules"
    "name"        "Enchant Top-Level Packages & Modules"
    "description" "Live in-memory catalog of public Enchant packages and namespaces."
    "mimeType"    "application/json"}
   {"uri"         "enchant://guides/ui"
    "name"        "Enchant UI Guide"
    "description" "Components, layouts, optical glassmorphism materials, motion, and desktop/web apps."
    "mimeType"    "application/json"}
   {"uri"         "enchant://guides/graphics"
    "name"        "Enchant 2D/3D Graphics & Shaders Guide"
    "description" "Vector paths, geometry, texture atlases, cameras, HD-2D scenes, and GLES3/SPIR-V shaders."
    "mimeType"    "application/json"}
   {"uri"         "enchant://guides/liveview"
    "name"        "Enchant LiveView & Reactive Web Guide"
    "description" "Monotone Datalog watches, reactive DOM diffs, and WebSocket views."
    "mimeType"    "application/json"}])

(defn- read-mcp-resource [uri]
  (case uri
    "enchant://modules"         (ec.data.json/encode (ask/modules "" {}))
    "enchant://guides/ui"       (ec.data.json/encode (get ask-guides/guides "ui"))
    "enchant://guides/graphics" (ec.data.json/encode (get ask-guides/guides "graphics"))
    "enchant://guides/liveview" (ec.data.json/encode (get ask-guides/guides "liveview"))
    nil))

(defn close-server!
  "Cleanly close any attached workbench resources (durable ECR2 store, etc.)."
  [srv]
  (when-let [wb-state (:workbench srv)]
    (wb/close-workbench! wb-state))
  :ok)

(defn- dispatch-realm-op! [srv op-map]
  (let [sp (:sock-path srv)]
    (if (and (string? sp) (ec.io.files/exists? sp))
      (try
        (realm-host/rpc-unix sp op-map)
        (catch _
          (realm-host/handle-op! (:realm srv) op-map)))
      (realm-host/handle-op! (:realm srv) op-map))))

(defn- call-tool! [srv tool-name args]
  (let [a (or args {})]
    (case tool-name
      "enchant_repl_status"
      (let [st  (dispatch-realm-op! srv (assoc a "op" "status"))
            upd (update/cached-update-info (:version-info srv) (:env srv))
            tel (ask-telemetry/snapshot (:ask-telemetry srv))]
        (cond-> st
          (and upd (map? st)) (assoc "update_available" upd)
          (and tel (map? st)) (assoc "ask_telemetry" tel)))
      "enchant_repl_eval"
      (let [res (dispatch-realm-op! srv (assoc a "op" "eval"))]
        (when-let [wb-state (:workbench srv)]
          (wb/record-eval-cell! wb-state (str (or (get a "code") "")) res))
        res)
      "enchant_repl_debug"      (dispatch-realm-op! srv (assoc a "op" "debug"))
      "enchant_repl_inspect"    (dispatch-realm-op! srv (assoc a "op" "inspect"))
      "enchant_repl_discover"   (dispatch-realm-op! srv (assoc a "op" "discover"))
      "enchant_repl_reload"     (dispatch-realm-op! srv (assoc a "op" "reload"))
      "enchant_repl_commit_def" (dispatch-realm-op! srv (assoc a "op" "commit-def"))
      "enchant_repl_fork"
      (let [fork-req (if (:workbench? srv)
                       ;; Fail-closed pure what-if isolation in workbench mode: no fs/net/cmd side effects.
                       (assoc a "op" "fork" :caps {:fs-roots [] :net false :cmd false :env-write false})
                       (assoc a "op" "fork"))]
        (dispatch-realm-op! srv fork-req))

      ("inspect" "change" "remember" "recall" "verify" "scratchpad" "board")
      (if-let [wb-state (:workbench srv)]
        (wb/call-tool! wb-state tool-name a
                       {:eval!  (fn [args] (dispatch-realm-op! srv (assoc args "op" "eval")))
                        :debug! (fn [args] (dispatch-realm-op! srv (assoc args "op" "debug")))
                        :fork!  (fn [code]
                                  (dispatch-realm-op!
                                   srv
                                   {"op" "fork" "code" code
                                    :caps {:fs-roots [] :net false :cmd false :env-write false}}))})
        {:ok false :error "workbench tools require `ec mcp --workbench`"})

      "enchant_memory"
      (let [sp (:sock-path srv)]
        ;; A broken remote connection must never silently switch the PID.
        (if (and (string? sp) (ec.io.files/exists? sp))
          (try (realm-host/rpc-unix sp {"op" "memory"})
               (catch _ {:ok false :error "Cannot sample attached realm"}))
          (realm-host/handle-op! (:realm srv) {"op" "memory"})))

      "enchant_ask"
      (ask/handle-request! (:ask-telemetry srv) a)

      "enchant_impact"
      (let [tgt (str (or (get a "target") ""))]
        {:ok       true
         :target   tgt
         :impacted (ec.idx/impact tgt)})

      "enchant_verify"
      (let [f (str (or (get a "file") ""))]
        (if (ec.io.files/exists? f)
          (let [raw  (ec.io.files/read f)
                src  (if (or (str/ends-with? f ".ec.org") (str/ends-with? f ".bl.org"))
                       (let [lines (str/split-lines raw)]
                         (loop [i 0 in-ec? false acc []]
                           (if (>= i (count lines))
                             (str/join "\n" acc)
                             (let [ln (nth lines i)
                                   low (str/lower-case (str/trim ln))]
                               (cond
                                 (or (str/starts-with? low "#+begin_src enchant")
                                     (str/starts-with? low "#+begin_src beam-lisp"))
                                 (recur (inc i) true acc)
                                 (str/starts-with? low "#+end_src")
                                 (recur (inc i) false acc)
                                 in-ec?
                                 (recur (inc i) true (conj acc ln))
                                 :else
                                 (recur (inc i) false acc))))))
                       raw)
                info (ec.anf/inspect src)]
            {:ok        true
             :file      f
             :literate? (or (str/ends-with? f ".ec.org") (str/ends-with? f ".bl.org"))
             :summaries (:summaries info)
             :witnesses (:witnesses (:deep info))
             :aara      (:aara (:deep info))})
          {:ok false :error (str "file not found: " f)}))

      "enchant_math"
      (dev-math/handle-mcp-op! (:math-realm srv) a)

      "enchant_notebook"
      (if-let [request (:notebook srv)]
        (request (:root srv) a)
        {:error :notebook-unavailable})

      "enchant_edit"
      (let [f       (str (or (get a "file") ""))
            act     (str (or (get a "action") "replace-defn"))
            sym     (str (or (get a "symbol") ""))
            code    (str (or (get a "code") ""))
            dry-run (boolean (get a "dry_run"))]
        (try
          (if (= act "replace-defn")
            (let [orig (ec.io.files/read f)
                  res  (edit/replace-defn-in-source orig sym code)]
              (when-not dry-run
                (ec.io.files/write f (:source res)))
              {:ok        true
               :file      f
               :action    act
               :symbol    sym
               :dry_run   dry-run
               :witnesses (:witnesses (:deep (:inspect res)))})
            (let [orig (ec.io.files/read f)
                  next (str (ec.str/trim-right orig) "\n\n" code "\n")
                  chk  (ec.anf/inspect next)]
              (when-not dry-run
                (ec.io.files/write f next))
              {:ok        true
               :file      f
               :action    act
               :dry_run   dry-run
               :witnesses (:witnesses (:deep chk))}))
          (catch e
            {:ok false :error (str e)})))

      {:ok false :error (str "unknown tool: " tool-name)})))

(defn handle-jsonrpc!
  "Process one MCP JSON-RPC 2.0 request string against `srv`.
   Returns a JSON response string, or `nil` for notifications (no id)."
  [srv line]
  (let [req    (ec.data.json/decode line)
        method (or (get req "method") "")
        id     (get req "id")]
    (if (or (nil? id) (ec.str/starts-with? method "notifications/"))
      nil
      (let [resp
            (case method
              "initialize"
              (let [params (or (get req "params") {})
                    proto  (or (get params "protocolVersion") "2024-11-05")
                    notice (update/cached-update-notice (:version-info srv) (:env srv))
                    base-i (if (:workbench? srv)
                             (instr/render-workbench-instructions)
                             (instr/render-mcp-instructions))
                    full-i (if notice (str base-i "\n\n" notice) base-i)]
                {"jsonrpc" "2.0"
                 "id"      id
                 "result"  {"protocolVersion" proto
                            "serverInfo"      {"name"    (if (:workbench? srv) "enchant-workbench-mcp" "enchant-realm-mcp")
                                               "version" (or (:build-version (:version-info srv)) "0.2.0")}
                            "capabilities"    {"tools" {} "resources" {}}
                            "instructions"    full-i}})

              "resources/list"
              {"jsonrpc" "2.0"
               "id"      id
               "result"  {"resources" mcp-resources}}

              "resources/read"
              (let [params (or (get req "params") {})
                    uri    (str (or (get params "uri") ""))
                    body   (read-mcp-resource uri)]
                (if body
                  {"jsonrpc" "2.0"
                   "id"      id
                   "result"  {"contents" [{"uri"      uri
                                           "mimeType" "application/json"
                                           "text"     body}]}}
                  {"jsonrpc" "2.0"
                   "id"      id
                   "error"   {"code" -32602 "message" (str "unknown resource: " uri)}}))

              "ping"
              {"jsonrpc" "2.0" "id" id "result" {}}

              "tools/list"
              (let [base-tools (if (:notebook srv)
                                 tool-specs
                                 (vec (remove #(= "enchant_notebook" (:name %)) tool-specs)))
                    exposed (if (:workbench? srv)
                              wb/tool-specs
                              base-tools)]
                {"jsonrpc" "2.0"
                 "id"      id
                 "result"  {"tools" exposed}})

              "tools/call"
              (let [params  (or (get req "params") {})
                    tname   (or (get params "name") "")
                    targs   (or (get params "arguments") {})
                    payload (try
                              (call-tool! srv tname targs)
                              (catch e
                                {:ok false :tool tname :error (str e)}))]
                {"jsonrpc" "2.0"
                 "id"      id
                 "result"  {"content" [{"type" "text"
                                        "text" (ec.data.json/encode payload)}]}})

              {"jsonrpc" "2.0"
               "id"      id
               "error"   {"code" -32601 "message" (str "method not found: " method)}})]
        (ec.data.json/encode resp)))))

(defn serve-workbench-daemon!
  "Host ONE warm Workbench MCP server on Unix socket `sock-path` (default
   `<root>/.enchant/workbench.sock`) so multiple clients share instant warm queries."
  ([root] (serve-workbench-daemon! root {}))
  ([root opts]
   (let [sock (or (:socket opts) (wb-daemon/default-socket-path root))
         srv (new-server root (assoc opts :workbench? true))]
     (wb-daemon/serve-daemon!
      sock
      (fn [line] (handle-jsonrpc! srv line))
      (fn [] (close-server! srv))))))

(defn serve-stdio!
  "Run the pure-Enchant stateful MCP JSON-RPC 2.0 server over stdin/stdout.
   In `--workbench` mode, transparently auto-attaches to a live shared warm daemon
   at `<root>/.enchant/workbench.sock` (or `:socket`) when available unless
   `:no-daemon? true` is passed."
  ([] (serve-stdio! "."))
  ([root] (serve-stdio! root {}))
  ([root opts]
   (let [wb? (boolean (:workbench? opts))
         wb-sock (when (and wb? (not (:no-daemon? opts)) (not (:memory-only? opts)))
                   (or (:socket opts) (wb-daemon/default-socket-path root)))]
     (if (and wb-sock (wb-daemon/daemon-alive? wb-sock))
       (wb-daemon/proxy-stdio! wb-sock)
       (let [srv (new-server root opts)]
         (try
           (loop []
             (let [line (ec.io/read-line)]
               (when (and (string? line) (not= line :eof))
                 (let [trimmed (ec.str/trim line)]
                   (when (> (count trimmed) 0)
                     (let [out (try
                                 (handle-jsonrpc! srv trimmed)
                                 (catch e
                                   (ec.data.json/encode {"jsonrpc" "2.0"
                                                    "id"      nil
                                                    "error"   {"code" -32700 "message" (str e)}})))]
                       (when (some? out)
                         (println out)))))
                 (recur))))
           (finally
             (close-server! srv))))))))
