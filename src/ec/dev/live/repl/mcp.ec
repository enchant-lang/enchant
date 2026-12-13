(ns ^:native ec)

(defn help
  "Return a quick-reference map of Enchant REPL functions available in the `ec` namespace."
  []
  {:workflow "REPL-first interactive Enchant development — write and compose Enchant directly in the living REPL."
   :functions
   {:ec/build   "(ec/build :enchant) — build a project package with Nix"
    :ec/help    "(ec/help) — this reference"
    :ec/load    "(ec/load path) — load or live-reload an .ec/.ec.org file into this REPL"
    :ec/ns-list "(ec/ns-list) — list all loaded namespaces"
    :ec/vars    "(ec/vars) or (ec/vars \"ns\") — list live vars & macros in a namespace"
    :ec/check   "(ec/check file) — millisecond syntax + flat ANF static check"
    :ec/verify  "(ec/verify file) or (ec/verify file true) — static or deep IC3/PDR + AARA + QTT formal verification"
    :ec/ask     "(ec/ask query [k] [pure?]) — semantic + BM25 + ANF code search"
    :ec/impact  "(ec/impact \"ns/fn\") — transitive reverse call-graph impact"
    :ec/radar   "(ec/radar file [threshold]) — near-duplicate clone & overlap radar"
    :ec/hover   "(ec/hover file line col) — proof-carrying hover at 1-based line:col"
    :ec/edit    "(ec/edit file action sym code [dry-run?]) — AST-aware edit (replace-defn|insert-after-defn|add-example) with syntax+verify gate"
    :ec/probe   "(ec/probe file [expr]) — isolated fresh-runtime probe with timing, purity & FBIP stats"
    :ec/trace   "(ec/trace) — snapshot lock-free Flight Recorder ring buffer"
    :ec/health  "(ec/health) — code index & memory health stats"
    :ec/remote  "(ec/remote port expr) or (ec/remote host port expr) — eval in a running app's --repl-port / socket-repl"}
   :live-ui
   "Pass port=7888 to `repl` or call (ec/remote 7888 '(gui/reload!)) / (ec/remote 7888 '(gui/stats)) / (ec/remote 7888 '(gui/screenshot \"/tmp/ui.png\")) — never ask the user to restart a running Enchant process for .ec edits."})

(defn load
  "Load or live-reload an .ec / .ec.org file into the persistent REPL."
  [path]
  (if (ec.env/loaded-source (str path))
    (do (require 'ec.dev.live.repl.reload) (ec.dev.live.repl.reload/reload-files! [(str path)]))
    (ec.sys/load-file (str path))))

(defn ns-list
  "List all namespaces currently loaded in this REPL."
  []
  (ec.env/namespaces))

(defn vars
  "List live vars and macros in the current or given namespace."
  ([] (ec.env/ns-vars))
  ([ns-name] (ec.env/ns-vars (str ns-name))))

(defn check
  "Fast millisecond syntax + flat bl-ANF static check."
  [file]
  (ec.mcp/call "check" (str file)))

(defn verify
  "Formal verification (purity, Perceus borrows, leaks). Pass deep?=true for IC3/PDR, AARA, QTT & concolic witnesses."
  ([file] (ec.mcp/call "verify" (str file) false))
  ([file deep?] (ec.mcp/call "verify" (str file) (if deep? true false))))

(defn ask
  "ANF-TriHybrid semantic + BM25 + structural code search."
  ([query] (ec.mcp/call "ask" (str query) 5 false))
  ([query k] (ec.mcp/call "ask" (str query) k false))
  ([query k pure?] (ec.mcp/call "ask" (str query) k (if pure? true false))))

(defn impact
  "Exact transitive reverse call-graph impact for a qualified symbol."
  [target]
  (ec.mcp/call "impact" (str target)))

(defn radar
  "Live overlap and near-duplicate clone radar for an edited file."
  ([file] (ec.mcp/call "radar" (str file) 0.72))
  ([file threshold] (ec.mcp/call "radar" (str file) threshold)))

(defn hover
  "Proof-carrying hover for a symbol at 1-based file:line:col."
  [file line col]
  (ec.mcp/call "hover" (str file) line col))

(defn edit
  "AST-aware structural edit (replace-defn | insert-after-defn | add-example) with pre-commit syntax & verify gate."
  ([file action symbol code]
   (ec.mcp/call "edit" (str file) (str action) (str symbol) (str code) false))
  ([file action symbol code dry-run?]
   (ec.mcp/call "edit" (str file) (str action) (str symbol) (str code) (if dry-run? true false))))

(defn probe
  "Evaluate an Enchant file (and optional expr) in an isolated runtime with timing, purity & FBIP stats."
  ([file] (ec.mcp/call "probe" (str file)))
  ([file expr] (ec.mcp/call "probe" (str file) expr)))

(defn trace
  "Snapshot the lock-free 16B Flight Recorder ring buffer."
  []
  (ec.mcp/call "trace"))

(defn health
  "Return index and runtime memory stats."
  []
  (ec.mcp/call "health"))

(defn remote
  "Evaluate an Enchant string or quoted form inside a running app's socket REPL (e.g. --repl-port 7888)."
  ([port expr]
   (remote "127.0.0.1" port expr))
  ([host port expr]
   (ec.dev.live.repl.remote/value (ec.dev.live.repl.remote/request (str host) port (if (string? expr) expr (pr-str expr))))))

(defn build
  "Build :enchant, :ecvm or another project target using Nix."
  [target]
  (require 'ec.dev.build)
  (ec.dev.build/package! target))

(ns user)
