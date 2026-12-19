;; Enchant Standard Library — Self-Describing CLI Spec & UI TUI Formatter (`dev.cli`).
;;
;; Single source of truth for `ec` / `enchant-native`:
;;   - Declarative Enchant data for every command, group, option, subcommand, and alias
;;   - UI Hiccup views rendered via `ui.render.engine.surface.targets/render-tui` (TTY + NO_COLOR aware)
;;   - Deterministic machine-readable JSON schema via `ec.data.json/encode`
;;   - Levenshtein typo suggestions & generated roff manual page (`ec(1)`)
(ns ^:native dev.cli
  (:require [clojure.string :as str]
            [ui.render.engine.surface.targets :as tui]))

(def schema-version 1)

(def groups
  [{:id "run" :key :run :title "RUN • execute code or project tasks"}
   {:id "intelligence" :key :intelligence :title "DISCOVER • explore code without running it"}
   {:id "check" :key :check :title "CHECK • diagnose, repair and test"}
   {:id "inspect" :key :inspect :title "INSPECT • measure a running program"}
   {:id "images" :key :images :title "PACKAGE • distribute an application"}
   {:id "servers" :key :servers :title "CONNECT • editors, agents and shared sessions"}
   {:id "internal" :key :internal :title "REFERENCE • manual and compiler tools"}])

(def global-options
  [{:short "-p" :long "--path"    :arg "DIR"  :description "Add a module load path (repeatable)"}
   {:short "-A" :long "--alias"   :arg "ALIASES" :description "Activate env.ec/env.bl :aliases (e.g. -A:dev:test or --alias dev,test)"}
   {:short nil  :long "--core"    :arg "FILE" :description "Override path to runtime/bootstrap/core.ec (or set ENCHANT_CORE)"}
   {:short nil  :long "--json"    :arg nil    :description "Emit machine-readable JSON output where supported (also `help --json`)"}
   {:short "-h" :long "--help"    :arg nil    :description "Show help (use `<cmd> --help` or `help <cmd>` for details)"}
   {:short "-V" :long "--version" :arg nil    :description "Print version information"}])

(def commands
  [;; ── RUN & DEVELOP ──────────────────────────────────────────────────────
   {:name "run"
    :group :run
    :summary "Run an .ec/.ec.org/.bl file, expression, or snapshot image"
    :description "Loads and executes an Enchant source file (.ec, .ec.org, .bl, .bl.org, .bl.md), an inline expression, or runs against a pre-built snapshot image. Arguments after `--` are passed directly to the script. For interactive apps/UI, pass `-- --repl-port 7888` so edits apply live via REPL without restarting."
    :usage "{cli} run [OPTIONS] <file|expr> [-- args...]"
    :supports-json false
    :options [{:short "-p" :long "--path"  :arg "DIR"  :description "Add a module load path (repeatable)"}
              {:short nil  :long "--core"  :arg "FILE" :description "Path to core.ec prelude"}
              {:short nil  :long "--image" :arg "FILE" :description "Run against a pre-built .ecimg snapshot"}
              {:short nil  :long "--root"  :arg "DIR"  :description "Change working directory before running"}]
    :subcommands []
    :examples ["{cli} run hello.ec"
               "{cli} run notebook.ec.org"
               "{cli} run app.ec -- --target gui --repl-port 7888"]
    :aliases []}

   {:name "eval"
    :group :run
    :summary "Evaluate one expression and print the result"
    :description "Evaluates one or more Enchant expressions with the standard core.ec environment booted and prints the resulting value."
    :usage "{cli} eval [OPTIONS] <expr>"
    :supports-json false
    :options [{:short nil :long "--core"  :arg "FILE" :description "Path to core.ec prelude"}
              {:short nil :long "--image" :arg "FILE" :description "Evaluate inside a pre-built .ecimg snapshot"}]
    :subcommands []
    :examples ["{cli} eval '(+ 20 22)'"
               "{cli} eval '(map inc [1 2 3])'"]
    :aliases []}


   {:name "repl"
    :group :run
    :summary "Start an interactive Enchant REPL (or `--socket` for TCP/Unix)"
    :description "Primary REPL-first development entrypoint for all Enchant projects (libraries, scripts, servers, and UI apps). Boots an interactive Enchant session with multi-line S-expression balancing, `*1`/`*2`/`*3`/`*e` history vars, live reload, and `:help`, `:ns`, `:vars`, `:load`, `:reset`, `:quit` meta-commands. Works standalone with the embedded core prelude. Pass `--socket` to expose a live TCP/Unix socket REPL."
    :usage "{cli} repl [OPTIONS]"
    :supports-json false
    :options [{:short "-i" :long "--init"   :arg "FILE" :description "Pre-load an .ec/.ec.org/.bl file into the REPL session"}
              {:short nil  :long "--image"  :arg "FILE" :description "Boot the REPL from a pre-built .ecimg snapshot"}
              {:short "-p" :long "--path"   :arg "DIR"  :description "Add a module load path (repeatable)"}
              {:short nil  :long "--core"   :arg "FILE" :description "Override path to core.ec prelude"}
              {:short nil  :long "--socket" :arg "ADDR" :description "Start a TCP ([host:]port) or Unix socket REPL instead of stdio"}]
    :subcommands []
    :examples ["{cli} repl"
               "{cli} repl --init app.ec"
               "{cli} repl --socket 127.0.0.1:1666"]
    :aliases []}

   {:name "tasks"
    :group :run
    :summary "List project tasks declared in env.ec / env.bl"
    :description "Inspects `:tasks` and `:aliases` in the nearest `env.ec` (or legacy `env.bl`) without executing any code. Run any task with `ec <task>` or `ec task <name>`."
    :usage "{cli} tasks [--all] [--json] [-f <manifest>]"
    :supports-json true
    :options [{:short "-a" :long "--all"      :arg nil    :description "Include private (`:private true` or `-`-prefixed) tasks"}
              {:short "-f" :long "--manifest" :arg "FILE" :description "Use a specific env.ec / env.bl manifest file"}
              {:short nil  :long "--json"     :arg nil    :description "Emit structured JSON task catalog (for agents & tools)"}]
    :subcommands []
    :examples ["{cli} tasks"
               "{cli} tasks --all --json"]
    :aliases []}

   {:name "task"
    :group :run
    :summary "List tasks with task list, or run task <name> with dependencies"
    :description "Executes a project task (`:run`, inline `:task`, `:shell`, or `:fn`) after running its deduplicated `:depends` DAG. Skips tasks whose `:inputs` are older than `:outputs` unless `--force` is passed. Tasks that do not shadow a built-in command can also be invoked directly as `ec <name>`."
    :usage "{cli} task [OPTIONS] <name> [-- args...]"
    :supports-json true
    :options [{:short nil  :long "--plan"     :arg nil    :description "Show the resolved DAG execution plan without running (alias: --dry-run)"}
              {:short nil  :long "--force"    :arg nil    :description "Bypass :inputs/:outputs up-to-date caching"}
              {:short "-f" :long "--manifest" :arg "FILE" :description "Use a specific env.ec / env.bl manifest file"}
              {:short nil  :long "--json"     :arg nil    :description "Emit structured JSON plan or execution summary"}]
    :subcommands []
    :examples ["{cli} task list"
               "{cli} task run list"
               "{cli} task build"
               "{cli} task --plan --json test"
               "{cli} demo"]
    :aliases []}

   {:name "test"
    :group :check
    :summary "Run Enchant-native test suites with table or --json output"
    :description "Runs named test subcommands (all, compat, clojure, clojurescript, sci, jank, jolt, harness, core, compiler, runtime, reactive, ml, workspace, list) or explicit *_test.ec paths in isolated runtimes, rendering an aligned table for humans or structured JSON for agents."
    :usage "{cli} test [SUBCOMMAND|PATHS...] [OPTIONS]"
    :supports-json true
    :options [{:short nil  :long "--files"     :arg nil    :description "Expand every individual test file under each suite header"}
              {:short nil  :long "--json"      :arg nil    :description "Emit clean structured JSON report (for agents/CI)"}
              {:short "-j" :long "--jobs"      :arg "N"    :description "Max parallel test worker processes (default: CPU cores up to 8)"}
              {:short nil  :long "--serial"    :arg nil    :description "Run all test files sequentially in one process (same as -j 1)"}
              {:short "-v" :long "--verbose"   :arg nil    :description "Stream test stdout instead of capturing (runs serially)"}
              {:short "-x" :long "--fail-fast" :arg nil    :description "Stop after first failing test file"}
              {:short nil  :long "--no-color"  :arg nil    :description "Disable ANSI colors"}
              {:short nil  :long "--core"      :arg "FILE" :description "Path to core.ec prelude"}]
    :subcommands [{:name "all"           :description "All Enchant-native test suites under tests/ec (default)"}
                  {:name "compat"        :description "All 5 upstream Clojure compat suites + harness"}
                  {:name "clojure"       :description "JVM Clojure (clojure/clojure test_clojure/) suite"}
                  {:name "clojurescript" :description "ClojureScript (clojure/clojurescript) suite"}
                  {:name "sci"           :description "SCI (babashka/sci) suite"}
                  {:name "jank"          :description "jank (jank-lang/clojure-test-suite) suite"}
                  {:name "jolt"          :description "Jolt (jolt-lang/jolt) JVM-certified :common corpus"}
                  {:name "harness"       :description "Clojure compat harness self-tests"}
                  {:name "core"          :description "Core Enchant CLI, tasks, and workspace suites"}
                  {:name "compiler"      :description "Compiler, verifier, and JIT suites"}
                  {:name "runtime"       :description "Runtime, actors, memory, and networking suites"}
                  {:name "reactive"      :description "DBSP, live DOM, lenses, and sync suites"}
                  {:name "ml"            :description "Tensor, autodiff, and SPIR-V/GPU suites"}
                  {:name "workspace"     :description "Document editing, history and workspace transactions"}
                  {:name "vc"            :description "Datom-native version control, structural merge, and replication"}
                  {:name "list"          :description "List available test subcommands and file counts"}]
    :examples ["{cli} test"
               "{cli} test compat"
               "{cli} test clojure sci --json"
               "{cli} test list"]
    :aliases []}

   {:name "serve"
    :group :run
    :summary "Start an Enchant web or application server"
    :description "Runs an Enchant application entry point and keeps the process alive while active HTTP/server listeners remain running."
    :usage "{cli} serve [OPTIONS] <app.ec|app.bl> [-- args...]"
    :supports-json false
    :options [{:short nil  :long "--port" :arg "PORT" :description "Set PORT environment variable for the server"}
              {:short "-p" :long "--path" :arg "DIR"  :description "Add a module load path (repeatable)"}
              {:short nil  :long "--core" :arg "FILE" :description "Path to core.ec prelude"}]
    :subcommands []
    :examples ["{cli} serve --port 8080 app.ec"]
    :aliases []}

   {:name "watch"
    :group :run
    :summary "Watch files and run `gate` automatically on save"
    :description "Lightweight (~4 MB RSS) save-loop watcher that runs `gate` (and optionally executes files with `--run`) whenever tracked files change."
    :usage "{cli} watch [OPTIONS] <paths...>"
    :supports-json false
    :options [{:short nil :long "--run"      :arg nil   :description "Also evaluate changed files via `probe`"}
              {:short nil :long "--git"      :arg "REV" :description "Include semantic drift check against a git revision"}
              {:short nil :long "--no-radar" :arg nil   :description "Skip corpus overlap radar check"}]
    :subcommands []
    :examples ["{cli} watch src/ --run"
               "{cli} watch --git HEAD app.ec"]
    :aliases []}

   {:name "probe"
    :group :inspect
    :summary "Boot a file and inspect return value, timing, purity, and FBIP"
    :description "Loads a source file in a fresh runtime, optionally evaluates `--expr`, and reports return value, elapsed microseconds, ANF purity ratio, FBIP reuse hits, and peak RSS."
    :usage "{cli} probe [OPTIONS] <file>"
    :supports-json true
    :options [{:short "-e" :long "--expr"    :arg "EXPR" :description "Evaluate an expression after loading the file"}
              {:short nil  :long "--no-fuel" :arg nil    :description "Disable default 5M step evaluation fuel cap"}
              {:short nil  :long "--json"    :arg nil    :description "Emit structured JSON telemetry"}]
    :subcommands []
    :examples ["{cli} probe --json hello.ec"
               "{cli} probe app.ec --expr '(my-fn 42)'"]
    :aliases []}

   {:name "man"
    :group :internal
    :summary "Open the built-in ec(1) manual page (or emit roff)"
    :description "Opens the built-in ec(1) manual page in `man` when run interactively in a terminal. When piped, redirected, or passed `--roff`/`-o`, emits raw roff source so you can install it to your MANPATH."
    :usage "{cli} man [--roff] [--out <ec.1>]"
    :supports-json false
    :options [{:short nil  :long "--roff" :arg nil    :description "Always print raw roff source to stdout (even on a TTY)"}
              {:short "-o" :long "--out"  :arg "FILE" :description "Write the manual page roff source to FILE"}]
    :subcommands []
    :examples ["{cli} man"
               "{cli} man -o ~/.local/share/man/man1/ec.1"
               "{cli} man --roff | man -l -"]
    :aliases []}

   ;; ── CHECK & VERIFY ─────────────────────────────────────────────────────
   {:name "check"
    :group :check
    :summary "Parse source and check compiler facts without running code"
    :description "Parses, lowers to flat ANF, and runs the fact pass across all files/directories provided."
    :usage "{cli} check [--json] <paths...>"
    :supports-json true
    :options [{:short nil :long "--json" :arg nil :description "Emit structured JSON diagnostics"}]
    :subcommands []
    :examples ["{cli} check app.ec"
               "{cli} check --json src/"]
    :aliases []}

   {:name "memory"
    :group :inspect
    :summary "Sample Linux memory and gate retention in a native probe"
    :description "Observe a PID or repeatedly invoke a trusted file's final zero-argument function. Limits apply to sampled peak growth above the warmed baseline. A breach exits nonzero."
    :usage "{cli} memory (--pid PID | --probe FILE) [OPTIONS]"
    :supports-json true
    :options [{:short nil :long "--pid" :arg "PID" :description "Read process metrics from procfs"}
              {:short nil :long "--probe" :arg "FILE" :description "Execute a trusted, quiet workload"}
              {:short nil :long "--collect" :arg nil :description "Collect unreachable atom cycles before each probe sample, including baseline"}
              {:short nil :long "--warmup" :arg "N" :description "Unmeasured probe calls (default 1)"}
              {:short nil :long "--iterations" :arg "N" :description "Probe calls per window (default 1)"}
              {:short nil :long "--interval-ms" :arg "N" :description "PID sampling interval (default 100)"}
              {:short nil :long "--samples" :arg "N" :description "Windows after baseline (default 1)"}
              {:short nil :long "--max-growth" :arg "KEY=N" :description "Maximum peak growth per metric (repeatable)"}
              {:short nil :long "--json" :arg nil :description "Emit ec.mem.v1"}]
    :subcommands []
    :examples ["{cli} memory --pid 123 --samples 30 --json"
               "{cli} memory --probe tick.ec --iterations 100 --max-growth live-atoms=0"]
    :aliases ["mem"]}
   {:name "lint"
    :group :check
    :summary "Static linter for datalog reads and loop retention risks"
    :description "Scans ANF definitions for static anti-patterns such as datalog reads inside loops (`datalog/n+1-read`)."
    :usage "{cli} lint [--json] <paths...>"
    :supports-json true
    :options [{:short nil :long "--json" :arg nil :description "Emit structured JSON findings"}]
    :subcommands []
    :examples ["{cli} lint packages/"
               "{cli} lint --json src/"]
    :aliases []}

   {:name "fix"
    :group :check
    :summary "Simplify conditional forms while keeping comments and layout. Preview by default"
    :description "Smell parses source without executing it. Run ec migrate to preview the installed version. Copy the suggested commit command or use --apply to edit without Git. Use --check in CI to fail on pending changes."
    :usage "{cli} fix [--apply | --check] [--json] [paths...]"
    :supports-json true
    :options [
              {:short nil :long "--apply" :arg nil :description "Write changes after validating the batch"}
              {:short nil :long "--undo" :arg "RECEIPT" :description "Restore a previous batch unless files changed"}
              {:short nil :long "--check" :arg nil :description "Exit 1 when changes are pending"}
              {:short nil :long "--json" :arg nil :description "Emit edits and file paths as JSON"}]
    :subcommands []
    :examples ["{cli} fix src/" "{cli} fix --check --json src/"]
    :aliases []}

   {:name "review"
    :group :run
    :summary "Review a structural edit, inspect its evidence and answer at a specific revision"
    :description "Run with a file to try an editor command on an explicit cell ID in an .ec.org notebook. Check the examples and inspect the before and after text. Copy the decision token from show. Approval records a decision. Run again with just the ID to apply the approved edit. No model or provider is required."
    :usage "{cli} review commands FILE CELL | run ID [FILE CELL OP] | show ID | preview ID CHOICE [CELL OP] | answer ID CHOICE [CELL OP] [OPTIONS]"
    :supports-json true
    :options [{:short nil :long "--at" :arg "TOKEN" :description "Exact token printed for the pending decision, required for preview and answer"}
              {:short nil :long "--by" :arg "NAME" :description "Reviewer label, required for approval"}
              {:short nil :long "--dir" :arg "DIR" :description "Datom review directory (default .enchant/reviews)"}
              {:short nil :long "--json" :arg nil :description "Print the complete review, including evidence and history"}]
    :subcommands [{:name "commands" :args "FILE CELL" :summary "List the structural edits offered by the editor"}
                  {:name "run" :args "ID [FILE CELL OP]" :summary "Propose thread, thread-last or unthread, or resume a review by ID"}
                  {:name "show" :args "ID" :summary "Inspect the current review and available choices"}
                  {:name "preview" :args "ID CHOICE [CELL OP]" :summary "Try approve, abandon or revise CELL OP without saving"}
                  {:name "answer" :args "ID CHOICE [CELL OP]" :summary "Record one offered choice at --at TOKEN"}]
    :examples ["{cli} review commands notes.ec.org ticket" "{cli} review run fare notes.ec.org ticket thread" "{cli} review show fare --json"
               "{cli} review preview fare revise ticket thread-last --at TOKEN"
               "{cli} review answer fare approve --at TOKEN --by me" "{cli} review run fare"]
    :aliases []}

   {:name "mesh"
    :group :inspect
    :summary "Inspect, speculate, operate, backup, restore, and scrub a Datom Next mesh store"
    :description "Operational and Moldable Development CLI for Datom Next stores and rig.mesh nodes. Powered by native Multi-World Epistemic Datalog ($shared/$session/$lineage/$code/$mesh), Speculative Forward Blast Radius ($sandbox), Clojure-conformant datafy/nav, and portable Loom views across Web, TUI, and JSON."
    :usage "{cli} mesh status | outbox | inspect | views | speculate | top | web | act | backup | restore | scrub [OPTIONS]"
    :supports-json true
    :options [{:short nil :long "--dir" :arg "DIR" :description "Durable Datom store directory (default .enchant/mesh)"}
              {:short nil :long "--node" :arg "NAME" :description "Node label for health/telemetry reports (default local)"}
              {:short nil :long "--view" :arg "VIEW" :description "Moldable view tab to render (e.g. summary, health, outbox, stored/id)"}
              {:short nil :long "--path" :arg "EDN" :description "4-axis datafy/nav path vector (e.g. '[:db [:entity 1]]')"}
              {:short nil :long "--as-of" :arg "TX" :description "Bitemporal basis-t to scrub inspection to"}
              {:short nil :long "--tx" :arg "TX_OR_EDN" :description "Target tx basis (restore) or candidate tx-data EDN (speculate)"}
              {:short nil :long "--advance-ms" :arg "MS" :description "Zero-write logical clock jump in ms for speculate"}
              {:short nil :long "--fault-attr" :arg "ATTR" :description "Inject OAuth/provider revocation fault on attribute for speculate"}
              {:short nil :long "--freeze-out" :arg "FILE" :description "Write a runnable .ec regression test from speculate"}
              {:short nil :long "--port" :arg "PORT" :description "HTTP port for `ec mesh web` (default 4050)"}
              {:short nil :long "--scenario" :arg "NAME" :description "Initial What-If scenario for `ec mesh top`/`web`"}
              {:short nil :long "--out" :arg "DIR" :description "Output directory for backup or restore"}
              {:short nil :long "--from" :arg "DIR" :description "Source backup directory for restore"}
              {:short nil :long "--incremental" :arg nil :description "Take an incremental backup after the latest snapshot"}
              {:short nil :long "--segments-dir" :arg "DIR" :description "Leveled segment directory to inspect or scrub"}
              {:short nil :long "--demo" :arg nil :description "Use built-in multi-world CRM showcase environment"}
              {:short nil :long "--json" :arg nil :description "Emit canonical JSON output for agents and scripts"}]
    :subcommands [{:name "status" :description "Show node health, basis-t, WAL stats, outbox depth, and views"}
                  {:name "outbox" :description "Inspect durable outbox obligations (:uncertain, :failed, :pending)"}
                  {:name "inspect" :description "Navigate live Datom/mesh objects via 4-axis datafy/nav and moldable views"}
                  {:name "views" :description "List, define, or evaluate Datom-stored living Moldable Datalog views"}
                  {:name "speculate" :description "Run zero-write Speculative Forward Blast Radius ($sandbox) and optionally freeze a .ec test"}
                  {:name "top" :description "Render the live Loom TUI Miller-column and Speculative Blast Radius workbench"}
                  {:name "web" :description "Launch the live browser Moldable Mesh & Speculative Blast Radius workbench with Dev Pin"}
                  {:name "act" :description "Execute a closed-vocabulary declarative :mesh/action"}
                  {:name "backup" :description "Create and SHA-256 verify a content-addressed full or incremental PITR backup"}
                  {:name "restore" :description "Restore a durable Datom store at latest or historical --tx"}
                  {:name "scrub" :description "Verify durable store and leveled segment block checksums"}]
    :examples ["{cli} mesh status --dir .enchant/mesh"
               "{cli} mesh web --port 4050 --scenario promote-bob"
               "{cli} mesh top --scenario time-jump"
               "{cli} mesh speculate --dir .enchant/mesh --advance-ms 4500 --freeze-out /tmp/repro_test.ec --json"
               "{cli} mesh inspect --dir .enchant/mesh --path '[:db [:entity 1]]' --as-of 1000001"
               "{cli} mesh backup --dir .enchant/mesh --out /tmp/mesh-bak"]
    :aliases []}

   {:name "vc"
    :group :run
    :summary "Datom-native SHA-256 version control, structural merge, and replication"
    :description "Pure-Enchant version control backed by a durable Datom temporal database (.evc/db) and native SHA-256 content-addressed storage. Features JJ-style working-copy commits, stable Change IDs, auto-rebasing descendants, atomic undo via datom/as-of, Mergiraf-style polyglot structural 3-way merge (Enchant + Tree-sitter), uKanren logic proofs, native SSH/local/HTTP (evchub) replication, and opt-in Git boundary interop."
    :usage "{cli} vc <command> [ARGS...] [--json]"
    :supports-json true
    :options [{:short nil :long "--json" :arg nil :description "Emit canonical JSON output for agents and scripts"}
              {:short nil :long "--bare" :arg nil :description "Create a bare Datom-native SHA-256 repository (init)"}
              {:short nil :long "--git"  :arg nil :description "Opt in to exporting a colocated .git/ mirror (init)"}
              {:short "-m" :long "--message" :arg "MSG" :description "Commit or change description message"}
              {:short "-r" :long "--rev" :arg "REV" :description "Target revision, change ID, bookmark, or revset"}
              {:short "-d" :long "--dest" :arg "REV" :description "Destination revision for rebase"}
              {:short nil :long "--dry-run" :arg nil :description "Speculatively evaluate rebase via datom/with without mutating"}
              {:short nil :long "--port" :arg "PORT" :description "HTTP port for `ec vc hub serve` (default 7890)"}
              {:short nil :long "--dir" :arg "DIR" :description "Repository root directory for `ec vc hub serve`"}]
    :subcommands [{:name "init"         :summary "Initialize a pure Datom-native SHA-256 repository (or --bare / --git)"}
                  {:name "takeover"     :summary "Take over an existing Git repo into Datom SHA-256 storage once"}
                  {:name "clone"        :summary "Clone a native local, SSH, or evchub repository"}
                  {:name "status"       :summary "Snapshot working copy via sharded stat cache and show status"}
                  {:name "log"          :summary "Render commit DAG with stable Change IDs, bookmarks, and proofs"}
                  {:name "diff"         :summary "Show file and structural definition diffs"}
                  {:name "new"          :summary "Create a new working-copy change on top of a revision"}
                  {:name "describe"     :summary "Update the description of a change (auto-rebases descendants)"}
                  {:name "commit"       :summary "Finalize current change with a message and open a fresh working copy"}
                  {:name "edit"         :summary "Switch working copy to edit an existing change"}
                  {:name "squash"       :summary "Squash working-copy changes into its parent"}
                  {:name "abandon"      :summary "Abandon a change and auto-rebase descendants onto its parents"}
                  {:name "rebase"       :summary "Rebase a revision onto a destination (--dry-run for zero-write preview)"}
                  {:name "merge"        :summary "Structural 3-way merge with algebraic conflict trees"}
                  {:name "bookmark"     :summary "List, set, or delete named bookmarks"}
                  {:name "op"           :summary "Inspect Datom operation log or restore any historical transaction"}
                  {:name "undo"         :summary "Atomically undo the last mutation via datom/as-of"}
                  {:name "workspace"    :summary "Manage isolated multi-agent working copies sharing one Datom store"}
                  {:name "attest"       :summary "Attach or list cryptographic :proof/* verification attestations"}
                  {:name "logic"        :summary "Run uKanren DAG verification, culprit bisect, or conflict-free merge planning"}
                  {:name "revset"       :summary "Evaluate a JJ-style revset expression"}
                  {:name "q"            :summary "Execute a raw Datalog query directly against the repository DB"}
                  {:name "remote"       :summary "Manage native local, SSH, HTTP evchub, or opt-in Git remotes"}
                  {:name "fetch"        :summary "Fetch commits, refs, and proofs from a remote"}
                  {:name "pull"         :summary "Fetch from a remote and advance or merge the working copy"}
                  {:name "push"         :summary "Push bookmarks to a remote (with server-side auto-merge on contention)"}
                  {:name "hub"          :summary "Run the hosted multi-repository evchub HTTP server (`hub serve`)"}
                  {:name "export-git"   :summary "Opt-in boundary export of bit-exact Git SHA-1 objects and refs"}
                  {:name "sync-git"     :summary "Opt-in boundary import of external commits/refs from .git/"}]
    :examples ["{cli} vc init"
               "{cli} vc takeover"
               "{cli} vc status --json"
               "{cli} vc commit -m \"Add feature\""
               "{cli} vc logic verify --json"
               "{cli} vc hub serve --dir /srv/repos --port 7890"
               "{cli} vc export-git"]
    :aliases []}
   {:name "nix"
    :group :build
    :summary "Compile declarative Enchant (data, derivations, hosts, intranet fleets) into Nix or build a Nix target"
    :description "compile reads a data literal, drv compiles pure-Enchant Nix derivations, host verifies an ecinit host specification and emits a NixOS module, fleet verifies a multi-host intranet spec and emits host modules or derivation sets, build realises an installable. Generated source goes to stdout."
    :usage "{cli} nix compile FILE.ec | drv FILE.ec | host FILE.ec.org | fleet FILE.ec.org [--verify|--host NAME|--drvs] | build INSTALLABLE"
    :supports-json false :options [] :subcommands []
    :examples ["{cli} nix compile examples/ecvm/project/ecvm.ec"
               "{cli} nix drv derivations.ec"
               "{cli} nix fleet intranet.ec.org --verify"
               "{cli} nix fleet intranet.ec.org --host work"
               "{cli} nix build .#enchant"]
    :aliases []}

   {:name "migrate"
    :group :check
    :summary "Upgrade imports and qualified names for this Enchant build. Preview by default"
    :description "Smell parses source without executing it. Run ec migrate to preview the installed version. Copy the suggested commit command or use --apply to edit without Git. Use --check in CI to fail on pending changes."
    :usage "{cli} migrate [--apply | --commit PLAN | --check] [--json] [paths...]"
    :supports-json true
    :options [{:short nil :long "--commit" :arg "PLAN" :description "Apply a reviewed project preview as one local commit on a clean Git branch"}
              {:short nil :long "--apply" :arg nil :description "Write changes after validating the batch"}
              {:short nil :long "--undo" :arg "RECEIPT" :description "Restore a previous batch unless files changed"}
              {:short nil :long "--check" :arg nil :description "Exit 1 when changes are pending"}
              {:short nil :long "--json" :arg nil :description "Emit edits and file paths as JSON"}]
    :subcommands []
    :examples ["{cli} migrate src/" "{cli} migrate --check --json src/"]
    :aliases []}

   {:name "prove"
    :group :check
    :summary "Check a function law and show affected callers"
    :description "Loads the project namespace. Checks integer-list identity, polynomial/coordinate/piecewise integer laws, affine implications, or 2D dihedral grid symmetry and invariance laws. Use --cases for explicit finite predicate tests. Conditional results state assumptions. Refutations and unknown results exit nonzero."
    :usage "{cli} prove <ns/fn> [OPTIONS]"
    :supports-json true
    :options [{:short nil :long "--assume" :arg "NAME" :description "Assume a same-namespace integer inequality (repeatable)"}
              {:short nil :long "--machine" :arg nil :description "Check --assume against the signed 64-bit word and BigInt overflow model"}
              {:short nil :long "--pass" :arg "NAME" :description "Translation-validate a compiler pass on the target function (optimize, egraph)"}
              {:short nil :long "--policy" :arg "NAME" :description "Explicit kernel axiom policy: none, propext, quot, or classical"}
              {:short nil :long "--cases" :arg "JSON" :description "Execute a predicate on a nonempty JSON array of argument arrays"}
              {:short nil :long "--json" :arg nil :description "Emit the result, evidence and affected callers as JSON"}]
    :subcommands []
    :examples ["{cli} prove my.app/restore" "{cli} prove my.app/grid-law" "{cli} prove my.app/fold-me --pass optimize" "{cli} prove my.app/fold-me --pass egraph" "{cli} prove my.app/bound --assume limit --machine --policy quot"]
    :aliases []}

   {:name "verify"
    :group :check
    :summary "Check program guarantees. Use --deep for stronger proofs"
    :description "Verifies purity, borrow eligibility, and (with `--deep`) kernel-checked loop invariants (IC3/PDR), heap bounds (AARA), QTT linearity, and concolic hazard witnesses."
    :usage "{cli} verify [OPTIONS] <paths...>"
    :supports-json true
    :options [{:short nil :long "--deep"       :arg nil :description "Run deep IC3/PDR, AARA, QTT, and concolic checks"}
              {:short nil :long "--strict"     :arg nil :description "Exit non-zero if any warnings or witnesses are found"}
              {:short nil :long "--emit-repro" :arg nil :description "Emit executable reproducer examples for witnesses (implies --deep)"}
              {:short nil :long "--json"       :arg nil :description "Emit structured JSON verification report"}]
    :subcommands []
    :examples ["{cli} verify --deep --strict app.ec"
               "{cli} verify --json src/"]
    :aliases []}

   {:name "smell"
    :group :check
    :summary "Find broken package boundaries, API changes and duplicated code"
    :description "Read project sources without executing them. Errors block a merge. Warnings suggest cleanup. The review-boundary and review-surface rules keep the agent separate from approval and publication. Review items need human judgment. Compare edits with HEAD or choose a Git revision. Run from the project root. Use --fix to preview conditional simplifications and missing local dependencies. Explicit paths limit repairs to source simplifications. Review hints always require judgment."
    :usage "{cli} smell [--git REV] [--all] [--json] | {cli} smell --fix [--check | --apply] [paths...]"
    :supports-json true
    :options [{:short nil :long "--fix" :arg nil :description "Preview safe rewrites with an undoable edit plan"}
              {:short nil :long "--apply" :arg nil :description "Apply the --fix plan and print an undo receipt"}
              {:short nil :long "--check" :arg nil :description "Exit 1 when --fix would change files"}
              {:short nil :long "--undo" :arg "RECEIPT" :description "Restore a batch if its files still match"}
              {:short nil :long "--git" :arg "REV" :description "Compare public APIs and new files with this commit (default HEAD)"}
              {:short nil :long "--all" :arg nil :description "Include advisory findings in unchanged source files"}
              {:short nil :long "--json" :arg nil :description "Return every finding with rule, severity, file, line and fix"}]
    :subcommands []
    :examples ["{cli} smell" "{cli} smell --git origin/main --json" "{cli} smell --all" "{cli} smell --fix" "{cli} smell --fix --apply"]
    :aliases []}

   {:name "gate"
    :group :check
    :summary "Check project architecture and verify selected source files"
    :description "Runs Smell across the project. Supply paths to also check, lint and verify source, with optional radar, drift and execution."
    :usage "{cli} gate [OPTIONS] [paths...]"
    :supports-json true
    :options [{:short nil :long "--git"      :arg "REV" :description "Compare architecture and semantic contracts with this revision"}
              {:short nil :long "--run"      :arg nil   :description "Execute target file(s) via `probe` after static gates pass"}
              {:short nil :long "--no-radar" :arg nil   :description "Skip corpus overlap radar check"}
              {:short nil :long "--json"     :arg nil   :description "Emit unified JSON gate report"}]
    :subcommands []
    :examples ["{cli} gate --json app.ec"
               "{cli} gate --git HEAD --run --json app.ec"]
    :aliases []}

   ;; ── CODE INTELLIGENCE ──────────────────────────────────────────────────
   {:name "ask"
    :group :intelligence
    :summary "Find modules, docs, callers or code matching a question"
    :description "Unified code-intelligence entrypoint. Accepts either a structured graph query (`callers`, `impact`, `reachable`, `symbols`, `dead-code`) or a free-form natural-language search query."
    :usage "{cli} ask [OPTIONS] <question|modules|doc|callers|impact|reachable|symbols|dead-code> [target] [paths...]"
    :supports-json true
    :options [{:short nil  :long "--index" :arg "FILE" :description "Use a specific .ecidx index file"}
              {:short nil  :long "--ns"    :arg "PREFIX" :description "Restrict natural-language search results to a namespace prefix"}
              {:short nil  :long "--pure"  :arg nil    :description "Restrict natural-language search results to pure functions"}
              {:short nil  :long "--all"   :arg nil    :description "Include private, internal, and compatibility definitions"}
              {:short "-k" :long "--top-k" :arg "N"    :description "Maximum number of results to return (default: 8)"}
              {:short nil  :long "--json"  :arg nil    :description "Emit structured JSON results"}]
    :subcommands [{:name "modules" :args "[prefix] [--tree|--all] [paths...]" :summary "Browse direct children, expand public descendants with --tree or show all declarations with --all"}
                  {:name "doc" :args "<ns/name> [paths...]" :summary "Show a definition, docstring and location without evaluation"}
                  {:name "callers"   :args "<target> [paths...]" :summary "Direct callers of a symbol" :legacy-alias nil}
                  {:name "impact"    :args "<target> [paths...]" :summary "Transitively impacted functions" :legacy-alias nil}
                  {:name "reachable" :args "<target> [paths...]" :summary "Transitively reachable callees" :legacy-alias nil}
                  {:name "symbols"   :args "[paths...]"          :summary "List indexed definitions with arity & purity" :legacy-alias nil}
                  {:name "dead-code" :args "[paths...]"          :summary "Find unreferenced private definitions" :legacy-alias nil}]
    :examples ["{cli} ask \"draw vector shapes and circles\""
               "{cli} ask --ns ui \"frosted glass blur material\""
               "{cli} ask modules"
               "{cli} ask modules ui --tree"
               "{cli} ask modules --all --json"
               "{cli} ask doc ui.components/dialog"
               "{cli} ask --json impact datom.tx/validate"]
    :aliases []}

   {:name "search"
    :group :intelligence
    :summary "Search literal query text, including reserved ask verbs"
    :description "Searches indexed functions using hybrid semantic embeddings, BM25 lexical matching, and ANF structural features."
    :usage "{cli} search [OPTIONS] <query> [paths...]"
    :supports-json true
    :options [{:short nil  :long "--index" :arg "FILE" :description "Use a specific .ecidx index file"}
              {:short nil  :long "--pure"  :arg nil    :description "Filter to pure functions only"}
              {:short "-k" :long "--top-k" :arg "N"    :description "Number of top hits to return (default: 8)"}
              {:short nil  :long "--json"  :arg nil    :description "Emit structured JSON hits"}]
    :subcommands []
    :examples ["{cli} search --pure -k 5 \"parse edn\" packages/"]
    :aliases []}

   {:name "similar"
    :group :intelligence
    :summary "Find structurally and semantically similar functions"
    :description "Finds functions across the indexed corpus that are structurally (ANF) and semantically closest to a target function."
    :usage "{cli} similar [OPTIONS] <fn> [paths...]"
    :supports-json true
    :options [{:short nil  :long "--index" :arg "FILE" :description "Use a specific .ecidx index file"}
              {:short "-k" :long "--top-k" :arg "N"    :description "Number of matches to return (default: 8)"}
              {:short nil  :long "--json"  :arg nil    :description "Emit structured JSON matches"}]
    :subcommands []
    :examples ["{cli} similar --json datom.tx/validate packages/"]
    :aliases []}

   {:name "clones"
    :group :intelligence
    :summary "Find cross-namespace algorithmic clone pairs"
    :description "Detects pairs of functions in different namespaces with high ANF structural similarity."
    :usage "{cli} clones [OPTIONS] [paths...]"
    :supports-json true
    :options [{:short nil  :long "--index" :arg "FILE" :description "Use a specific .ecidx index file"}
              {:short "-k" :long "--top-k" :arg "N"    :description "Maximum clone pairs to show (default: 12)"}
              {:short nil  :long "--json"  :arg nil    :description "Emit structured JSON clone pairs"}]
    :subcommands []
    :examples ["{cli} clones --json packages/"]
    :aliases []}

   {:name "index"
    :group :intelligence
    :summary "Build or incrementally update a persistent .ecidx code index"
    :description "Builds or incrementally refreshes `.enchant-cache/code.ecidx` (defaulting to env.ec :paths and installed packages) for sub-5ms queries. Pass --fetch-model to download lightweight potion-code-16M-v2 Model2Vec embeddings, or --stdlib to build the zero-codebase-access stdlib fallback index."
    :usage "{cli} index [--out <path.ecidx>] [--fetch-model] [--stdlib] [--json] [paths...]"
    :supports-json true
    :options [{:short "-o" :long "--out"         :arg "FILE" :description "Output index path (default: .enchant-cache/code.ecidx)"}
              {:short nil  :long "--fetch-model" :arg nil    :description "Download lightweight Model2Vec semantic weights (potion-code-16M-v2) into ~/.cache/enchant/models/"}
              {:short nil  :long "--stdlib"      :arg nil    :description "Build the portable stdlib fallback index (~/.cache/enchant/stdlib.ecidx) for projects without repo access"}
              {:short nil  :long "--json"        :arg nil    :description "Emit structured JSON index summary"}]
    :subcommands []
    :examples ["{cli} index"
               "{cli} index --fetch-model"
               "{cli} index --stdlib"
               "{cli} index --json packages/"]
    :aliases []}

   {:name "overlap"
    :group :intelligence
    :summary "Detect structural/semantic overlap of a file against the corpus"
    :description "Compares definitions in a target file against the indexed corpus to flag near-duplicate implementations before they land."
    :usage "{cli} overlap [OPTIONS] <target-file> [corpus-paths...]"
    :supports-json true
    :options [{:short nil :long "--threshold" :arg "FLOAT" :description "Similarity threshold (default: 0.72)"}
              {:short nil :long "--index"     :arg "FILE"  :description "Use a specific .ecidx index file"}
              {:short nil :long "--json"      :arg nil     :description "Emit structured JSON overlap alerts"}]
    :subcommands []
    :examples ["{cli} overlap --json src/new_feature.ec packages/"]
    :aliases ["radar"]}

   {:name "drift"
    :group :intelligence
    :summary "Detect semantic contract drift between two versions of a file"
    :description "Compares ANF signatures, purity, arity, and structure between two files or against a git revision to surface breaking contract changes."
    :usage "{cli} drift [--json] (<old> <new> | --git <rev> <file>)"
    :supports-json true
    :options [{:short nil :long "--git"  :arg "REV" :description "Compare current file against git revision REV"}
              {:short nil :long "--json" :arg nil   :description "Emit structured JSON drift findings"}]
    :subcommands []
    :examples ["{cli} drift --json --git HEAD src/app.ec"
               "{cli} drift old.ec new.ec"]
    :aliases []}

   ;; ── IMAGES ─────────────────────────────────────────────────────────────
   {:name "image"
    :group :images
    :summary "Build, run, or exec pre-compiled .ecimg snapshot images"
    :description "Compiles an Enchant entrypoint into a portable, demand-paged `.ecimg` bytecode snapshot, or runs/executes expressions inside an existing image. Legacy `run-image` and `exec-image` aliases remain supported."
    :usage "{cli} image <build|run|exec> [ARGS...]"
    :supports-json false
    :options [{:short "-o" :long "--out"       :arg "FILE"  :description "(build) Output .ecimg file (default: world.ecimg)"}
              {:short "-I" :long "--include"   :arg "DIR"   :description "(build) Add load path directory"}
              {:short nil  :long "--shake"     :arg nil     :description "(build) Tree-shake unreachable functions (pair with --root=ns/fn)"}
              {:short nil  :long "--keep-repl" :arg nil     :description "(build) Retain all definitions and macros for interactive eval"}
              {:short nil  :long "--root"      :arg "NS/FN" :description "(build) Keep root entrypoint when shaking (--root=ns/fn)"}
              {:short nil  :long "--prewarm"   :arg "NS/FN" :description "(build) Invoke a function before snapshotting (--prewarm=ns/fn)"}
              {:short nil  :long "--core"      :arg "FILE"  :description "(build) Override core.ec path (--core=path)"}]
    :subcommands [{:name "build" :args "<entry.ec> [-o out.ecimg] [opts...]" :summary "Compile & snapshot an entrypoint into an .ecimg file" :legacy-alias nil}
                  {:name "run"   :args "<file.ecimg> [expr]"                 :summary "Load a snapshot and optionally evaluate an expression" :legacy-alias "run-image"}
                  {:name "exec"  :args "<file.ecimg> <expr> [-- args...]"    :summary "Execute an expression in a snapshot with script argv" :legacy-alias "exec-image"}]
    :examples ["{cli} image build app.ec -o app.ecimg"
               "{cli} image run app.ecimg '(main)'"
               "{cli} image exec app.ecimg '(main)' -- --port 8080"]
    :aliases ["run-image" "exec-image"]}

   {:name "install"
    :group :images
    :summary "Compile and install a standalone native binary locally"
    :description "Compiles an Enchant source file or project directory into a tree-shaken standalone native executable (Call-#1 Pre-JIT, zero external dependencies) and atomically installs it into $XDG_BIN_HOME/<name> (default ~/.local/bin/<name>, or --dir / --prefix / -o). Run without arguments inside the Enchant repository (or with --self) to compile and install standalone `ec`, its runtime libraries in $XDG_DATA_HOME/enchant-native, and its manual page in $XDG_DATA_HOME/man/man1/ec.1."
    :usage "{cli} install [OPTIONS] [entry.ec|dir]"
    :supports-json true
    :options [{:short "-n" :long "--name"      :arg "NAME"  :description "Installed binary name (default: file stem, or `ec` with --self)"}
              {:short nil  :long "--root"      :arg "NS/FN" :description "Entry function symbol (auto-detected `<ns>/main` or `<ns>/-main`)"}
              {:short nil  :long "--dir"       :arg "DIR"   :description "Install bin directory (default: $ENCHANT_INSTALL_DIR, $XDG_BIN_HOME, or ~/.local/bin)"}
              {:short nil  :long "--prefix"    :arg "DIR"   :description "Install prefix (<DIR>/bin, <DIR>/share/enchant-native, and <DIR>/share/man/man1/ec.1)"}
              {:short "-o" :long "--out"       :arg "FILE"  :description "Install directly to exact output path FILE"}
              {:short "-I" :long "--path"      :arg "DIR"   :description "Add a module load path (repeatable)"}
              {:short nil  :long "--prewarm"   :arg "NS/FN" :description "Invoke a function before snapshotting"}
              {:short nil  :long "--no-shake"  :arg nil     :description "Retain full REPL and macros in the standalone binary"}
              {:short nil  :long "--self"      :arg nil     :description "Compile and install standalone `ec` itself (+ runtime libraries & man page)"}
              {:short nil  :long "--no-build"  :arg nil     :description "(--self) Install current binary without running cargo build"}
              {:short nil  :long "--no-man"    :arg nil     :description "(--self) Skip installing the ec(1) manual page"}
              {:short nil  :long "--json"      :arg nil     :description "Emit structured JSON installation summary"}]
    :subcommands []
    :examples ["{cli} install examples/els/els.ec"
               "{cli} install examples/els --name els"
               "{cli} install --self"
               "{cli} install --dir /usr/local/bin app.ec"]
    :aliases []}

   {:name "update"
    :group :images
    :summary "Check for newer Enchant commits and self-update by compiling locally"
    :description "Checks Git for a newer Enchant revision (no CI or prebuilt release dependency), updates a persistent source cache in `$XDG_CACHE_HOME/enchant/src`, compiles `enchant-native` locally via `cargo` (or `nix develop` when `cargo` is not on PATH), smoke-tests `--version`, and atomically swaps `ec`, its runtime libraries, and the ec(1) manual page. Pass `--check` to inspect available updates without compiling, `--ref` to pin a branch/tag/commit, `--source DIR` to compile from a local checkout, or `--binary` to download a prebuilt GitHub Release archive instead. Both humans and AI agents are notified automatically when a new revision is available (disable with ENCHANT_NO_UPDATE_CHECK=1)."
    :usage "{cli} update [OPTIONS]"
    :supports-json true
    :options [{:short nil :long "--check"   :arg nil       :description "Check for a newer revision without compiling or installing"}
              {:short nil :long "--ref"     :arg "REF"     :description "Git branch, tag, or commit SHA to build (default: main)"}
              {:short nil :long "--source"  :arg "DIR"     :description "Compile and install from an existing local Enchant checkout"}
              {:short nil :long "--version" :arg "TAG"     :description "Pin a specific tag/ref (or GitHub Release tag with --binary)"}
              {:short nil :long "--binary"  :arg nil       :description "Download a prebuilt GitHub Release archive instead of compiling locally"}
              {:short nil :long "--channel" :arg "CHANNEL" :description "Update channel: main (default), stable, or nightly"}
              {:short nil :long "--prefix"  :arg "DIR"     :description "Update or install into prefix (<DIR>/bin, <DIR>/share)"}
              {:short nil :long "--dir"     :arg "DIR"     :description "Update or install binary into <DIR> (sibling share if ending in /bin)"}
              {:short nil :long "--repo"    :arg "REPO"    :description "Override Git repository (OWNER/REPO, git URL, or local path)"}
              {:short nil :long "--force"   :arg nil       :description "Rebuild and reinstall even when already on the target revision"}
              {:short nil :long "--no-man"  :arg nil       :description "Skip updating the ec(1) manual page"}
              {:short nil :long "--json"    :arg nil       :description "Emit structured JSON check or update report"}]
    :subcommands []
    :examples ["{cli} update"
               "{cli} update --check"
               "{cli} update --check --json"
               "{cli} update --ref main"
               "{cli} update --source ~/src/enchant"
               "{cli} update --binary --version v2026.14"]
    :aliases ["self-update"]}

   ;; ── SERVERS & AGENTS ───────────────────────────────────────────────────
   {:name "api"
    :group :servers
    :summary "Manage API connections and program grants"
    :description "Experimental broker for trusted local programs. Start the broker with serve and use settings to manage credentials. Use --station with both commands for a personal Station vault."
    :usage "{cli} api <command> [OPTIONS]"
    :supports-json false
    :options []
    :subcommands [{:name "settings" :args "[--station | --demo [--managed]]" :summary "Manage connections or try the offline demo" :legacy-alias nil}
                  {:name "serve" :args "[--station | --policy FILE]" :summary "Start the broker" :legacy-alias nil}
                  {:name "services" :args "[--station]" :summary "List routes and connection status" :legacy-alias nil}
                  {:name "connect" :args "NAME [--header H] [--prefix P]" :summary "Read a token from standard input" :legacy-alias nil}
                  {:name "register" :args "google FILE" :summary "Import a Google desktop client" :legacy-alias nil}
                  {:name "login" :args "google [--env FILE]|google-drive|gmail" :summary "Sign in to Calendar, Drive metadata or Gmail metadata" :legacy-alias nil}
                  {:name "disconnect" :args "NAME" :summary "Remove a local credential" :legacy-alias nil}
                  {:name "grant" :args "ROUTE PROGRAM [--ops LIST]" :summary "Grant methods to a program (default GET)" :legacy-alias nil}
                  {:name "grants" :args "" :summary "List program grants" :legacy-alias nil}
                  {:name "revoke" :args "ID" :summary "Remove a grant" :legacy-alias nil}
                  {:name "pending" :args "" :summary "List unresolved denials" :legacy-alias nil}
                  {:name "log" :args "[N]" :summary "Show recent decisions" :legacy-alias nil}
                  {:name "id" :args "PID" :summary "Show program identity" :legacy-alias nil}]
    :examples ["{cli} api settings --demo"
               "{cli} api serve"
               "{cli} api grant github ./app.ec"]
    :aliases []}

   {:name "socket-repl"
    :group :servers
    :summary "Start a plain-text TCP or Unix-socket shared REPL server"
    :description "Exposes a shared Enchant REPL over TCP (default 127.0.0.1:1666) or a Unix domain socket (`--socket`) for `nc`, `socat`, `inf-clojure`, or custom clients."
    :usage "{cli} socket-repl [OPTIONS] [[HOST:]PORT | SOCKET_PATH]"
    :supports-json false
    :options [{:short nil  :long "--host"   :arg "HOST" :description "TCP bind host (default: 127.0.0.1)"}
              {:short nil  :long "--port"   :arg "PORT" :description "TCP bind port (default: 1666; 0 for ephemeral)"}
              {:short nil  :long "--socket" :arg "PATH" :description "Bind a Unix domain socket instead of TCP"}
              {:short "-i" :long "--init"   :arg "FILE" :description "Pre-load an .ec/.ec.org/.bl file on startup"}
              {:short nil  :long "--image"  :arg "FILE" :description "Boot from a pre-built .ecimg snapshot"}
              {:short "-p" :long "--path"   :arg "DIR"  :description "Add a module load path (repeatable)"}]
    :subcommands []
    :examples ["{cli} socket-repl"
               "{cli} socket-repl 127.0.0.1:1666"
               "{cli} socket-repl --socket /tmp/enchant-repl.sock"]
    :aliases []}

   {:name "nrepl"
    :group :servers
    :summary "Start a native bencode nREPL server (CIDER, Calva, Conjure, brepl)"
    :description "Zero-dependency bencode nREPL server supporting `clone`, `close`, `describe`, `eval`, `load-file`, `ls-sessions`, `completions`/`complete`, `info`/`lookup`, `interrupt`, and `stdin`. Listens on TCP (default 127.0.0.1:1667, writing `.nrepl-port`) or a Unix domain socket (`--socket`)."
    :usage "{cli} nrepl [OPTIONS] [[HOST:]PORT | SOCKET_PATH]"
    :supports-json false
    :options [{:short nil  :long "--host"         :arg "HOST" :description "TCP bind host (default: 127.0.0.1)"}
              {:short nil  :long "--port"         :arg "PORT" :description "TCP bind port (default: 1667; 0 for ephemeral)"}
              {:short nil  :long "--socket"       :arg "PATH" :description "Bind a Unix domain socket (`nrepl+unix://`) instead of TCP"}
              {:short nil  :long "--port-file"    :arg "FILE" :description "Write bound TCP port to FILE (default: .nrepl-port)"}
              {:short nil  :long "--no-port-file" :arg nil    :description "Do not write a .nrepl-port file"}
              {:short "-i" :long "--init"         :arg "FILE" :description "Pre-load an .ec/.ec.org/.bl file on startup"}
              {:short nil  :long "--image"        :arg "FILE" :description "Boot from a pre-built .ecimg snapshot"}
              {:short "-p" :long "--path"         :arg "DIR"  :description "Add a module load path (repeatable)"}]
    :subcommands []
    :examples ["{cli} nrepl"
               "{cli} nrepl 127.0.0.1:7888"
               "{cli} nrepl --socket /tmp/enchant-nrepl.sock"]
    :aliases ["nrepl-server"]}

   {:name "lsp"
    :group :servers
    :summary "Run Language Server Protocol (LSP) server over stdio"
    :description "Zero-dependency LSP JSON-RPC 2.0 server backed by the flat Reader, ANF Arena, FactTable, and verifier (live diagnostics, proof hover, outline, definitions, references, codeLens)."
    :usage "{cli} lsp [--self-test]"
    :supports-json false
    :options [{:short nil :long "--self-test" :arg nil :description "Run built-in end-to-end LSP self-test and exit"}]
    :subcommands []
    :examples ["{cli} lsp"
               "{cli} lsp --self-test"]
    :aliases []}

   {:name "mcp"
    :group :servers
    :summary "Run Model Context Protocol (MCP) JSON-RPC server over stdio"
    :description "The project realm server exposes evaluation, discovery, debugging and structural editing over stdio. Pass --workbench for the zero-env.ec polyglot living workbench over the same realm server (auto-recorded .ec.org session transcript, durable ECR2 bitemporal Datom memory & reverse-indexed code graph, parallel Tree-sitter CST + external LSP indexing, multi-root workspaces, atomic gate-verified multi-file transactions with unified hunk diffs and affected-test verification, shared warm daemon socket, and lazy-loaded certified reasoning). Pass --legacy for the standalone server with a single persistent `repl` tool."
    :usage "{cli} mcp [OPTIONS]"
    :supports-json false
    :options [{:short nil :long "--workbench"   :arg nil        :description "Run the polyglot living workbench (works in any repo or non-coding task, no env.ec required)"}
              {:short nil :long "--daemon"      :arg nil        :description "Host a shared warm --workbench daemon on Unix socket (.enchant/workbench.sock)"}
              {:short nil :long "--stop-daemon" :arg nil        :description "Cleanly checkpoint and stop a running --workbench daemon"}
              {:short nil :long "--no-daemon"   :arg nil        :description "Run --workbench in-process even if a warm daemon socket exists"}
              {:short nil :long "--socket"      :arg "PATH"     :description "Unix socket path for --workbench daemon/auto-attach (default <root>/.enchant/workbench.sock)"}
              {:short nil :long "--roots"       :arg "NAME=DIR" :description "Register an additional named workspace root for cross-repo Datalog joins (repeatable)"}
              {:short nil :long "--dir"         :arg "DIR"      :description "State directory for --workbench durable ECR2 Datom memory and .ec.org transcript"}
              {:short nil :long "--legacy"      :arg nil        :description "Use the standalone persistent repl tool"}
              {:short nil :long "--index"       :arg "FILE"     :description "Path to .ecidx code index"}
              {:short nil :long "--root"        :arg "DIR"      :description "Workspace root directory"}
              {:short nil :long "--self-test"   :arg nil        :description "Run built-in MCP stdio self-test and exit"}]
    :subcommands []
    :examples ["{cli} mcp --root ."
               "{cli} mcp --workbench"
               "{cli} mcp --workbench --daemon"
               "{cli} mcp --workbench --roots upstream=.tmp/calibre --roots target=apps/calibre"
               "{cli} mcp --workbench --self-test"
               "{cli} mcp --self-test"]
    :aliases []}

   {:name "daemon"
    :group :servers
    :summary "Run persistent epoll HTTP + MCP code-intelligence daemon"
    :description "Keeps the .ecidx index and reverse call graph hot in memory, serving sub-5ms HTTP endpoints (/health, /ask, /impact, /radar) and POST /mcp."
    :usage "{cli} daemon [OPTIONS] [paths...]"
    :supports-json false
    :options [{:short nil :long "--port"      :arg "PORT" :description "HTTP listen port (default: 7420)"}
              {:short nil :long "--index"     :arg "FILE" :description "Path to .ecidx index"}
              {:short nil :long "--self-test" :arg nil    :description "Run built-in daemon self-test and exit"}]
    :subcommands []
    :examples ["{cli} daemon --port 7420"
               "{cli} daemon --self-test"]
    :aliases []}

   {:name "realm"
    :group :servers
    :summary "Run multi-tenant isolated Enchant realm daemon"
    :description "Starts a Unix-socket multi-tenant realm process capable of mounting and hot-reloading isolated Enchant tenant worlds."
    :usage "{cli} realm start [OPTIONS]"
    :supports-json false
    :options []
    :subcommands [{:name "start" :args "[--root DIR] [--socket PATH] [--entry FILE]" :summary "Start the realm Unix-socket supervisor" :legacy-alias nil}]
    :examples ["{cli} realm start --root . --entry app.ec"]
    :aliases []}

   ;; ── BENCHMARKS & INTERNAL ──────────────────────────────────────────────
   {:name "bench"
    :group :inspect
    :summary "Run compiler & runtime benchmarks (reader|corpus|kernels|memory)"
    :description "Grouped benchmark suite for reader throughput, full corpus compilation, Tier-0/Tier-1 JIT kernels, and FBIP/actor memory behavior. Legacy top-level `bench-*` names remain supported as aliases."
    :usage "{cli} bench <reader|corpus|kernels|memory> [ARGS...]"
    :supports-json false
    :options []
    :subcommands [{:name "reader"  :args "[packages/compiler/lib/reader.ec]"         :summary "Matched reader + ANF + Core Erlang benchmark" :legacy-alias "bench-reader"}
                  {:name "corpus"  :args "[priv]"                        :summary "Compile full Enchant corpus front-to-Core" :legacy-alias "bench-corpus"}
                  {:name "kernels" :args "<kernels.ec> <compiler.ec>"    :summary "Tier-0 VM + Tier-1 x86_64 JIT kernel benchmark" :legacy-alias "bench-kernels"}
                  {:name "memory"  :args "[packages/compiler/lib/reader.ec]"         :summary "Perceus FBIP, lazy ANF map view, and 100k actor benchmark" :legacy-alias "bench-memory"}]
    :examples ["{cli} bench reader packages/compiler/lib/reader.ec"
               "{cli} bench corpus priv"]
    :aliases ["bench-reader" "bench-corpus" "bench-kernels" "bench-memory"]}

   {:name "dev"
    :group :internal
    :summary "Internal compiler diagnostics & research verification tracks"
    :description "Internal development harnesses, core bootstrap checks, demand-paging fixture builder, and research tracks. Legacy top-level names remain supported as hidden aliases."
    :usage "{cli} dev <subcommand> [ARGS...]"
    :supports-json false
    :options []
    :subcommands [{:name "boot-core"   :args "[runtime/bootstrap/core.ec]" :summary "Verify native core.ec bootstrap" :legacy-alias "boot-core"}
                  {:name "build-image" :args "<out.ecimg>"         :summary "Build 16 MB demand-paging benchmark fixture image" :legacy-alias "build-image"}
                  {:name "horizons"    :args "[repo-root]"         :summary "Run all Horizons verification probes" :legacy-alias "horizons"}
                  {:name "track3a"     :args ""                    :summary "Run Track 3a verification harness" :legacy-alias "track3a"}
                  {:name "track3b"     :args ""                    :summary "Run Track 3b AOT comparison harness" :legacy-alias "track3b"}
                  {:name "track4"      :args ""                    :summary "Run Track 4 evaluation harness" :legacy-alias "track4"}
                  {:name "track6"      :args "[--no-gpu]"          :summary "Run Track 6 dispatch harness" :legacy-alias "track6"}]
    :examples ["{cli} dev boot-core runtime/bootstrap/core.ec"
               "{cli} dev track4"]
    :aliases ["boot-core" "build-image" "horizons" "track3a" "track3b" "track4" "track6"]}])

(def repl-first-workflow
  ["Develop ALL Enchant code (.ec / .ec.org — libraries, scripts, servers, CLIs, and UI apps) interactively inside the living REPL rather than blind edit -> batch-test -> restart loops."
   "Use `ec mcp` for the living project realm. With `ec mcp --legacy`, compose Enchant functions in the standalone persistent `repl` tool: `(ec/help)`, `(ec/ask query)`, `(ec/impact sym)`, `(ec/vars [ns])`, `(ec/check file)`, `(ec/verify file true)`, `(ec/hover file line col)`, `(ec/edit ...)`, `(ec/trace)`, and `(ec/remote port expr)`."
   "Discover live before editing (Smalltalk style): inspect live namespaces, vars, values, callers, and proofs inside the persistent REPL."
   "Reload `.ec` changes live with ZERO process restart (`(ec/load path)`, `ec.sys/load-file`, or `(gui/reload!)` in live UI apps); only native Rust `enchant-native` rebuilds require restarting."
   "For live UI apps (`ui.render.*` running with `--repl-port <port>`): pass `port: 7888` to `repl` or call `(ec/remote 7888 '(gui/reload!))` / `(ec/remote 7888 '(gui/stats))` / `(ec/remote 7888 '(gui/screenshot \"/tmp/ui.png\"))`."
   "Promote verified REPL definitions to source with `(ec/edit ...)` and finish with `(ec/verify file true)` / `ec gate` / `ec test`."])

(def env-vars
  [["ENCHANT_CORE"    "Override path to runtime/bootstrap/core.ec (optional; a copy is embedded in the binary)."]
   ["ENCHANT_COMPAT_EC"  "Override path to runtime/bootstrap/compat/host.ec (optional; embedded in the binary)."]
   ["ENCHANT_CLI_NAME"   "Display name shown in help and usage output (set to `ec` by bin/ec)."]
   ["ENCHANT_NATIVE_BIN"  "Override path to the compiled enchant-native binary used by bin/ec."]
   ["ENCHANT_INSTALL_DIR" "Default target directory for `ec install` (overrides $XDG_BIN_HOME and ~/.local/bin)."]
   ["ENCHANT_CHANNEL"     "Default update channel for `ec update` (`main`, `stable`, or `nightly`)."]
   ["ENCHANT_REF"         "Default Git branch, tag, or commit for local source builds in `ec update`."]
   ["ENCHANT_UPDATE_CACHE_DIR" "Override persistent Git source cache directory for `ec update` (default: `$XDG_CACHE_HOME/enchant/src`)."]
   ["ENCHANT_NO_UPDATE_CHECK" "When set to 1/true, disables automatic background update checks and notices."]
   ["ENCHANT_BUILD_IMAGE" "Set to `1` during `ec image build` and `ec install` so scripts can skip top-level `(main)`."]
   ["NO_COLOR"            "When set, disables ANSI colors in terminal help output."]
   ["PORT"               "Default HTTP port used by `serve`."]])

(def files-info
  [["*.ec, *.bl"                "Enchant source. Use .ec for new files."]
   ["*.ec.org, *.bl.org"        "Literate Org-mode files; code inside `#+begin_src enchant` blocks is extracted with line-number preservation."]
   ["*_test.ec, *_test.bl"      "Test files discovered automatically by `test`."]
   ["env.ec, env.bl"            "Optional project manifest in the working directory or parent directory providing `:paths`, `:deps` (`:local/root`), `:aliases`, `:tasks`, and `:env`."]
   [".enchant-cache/code.ecidx" "Default incremental semantic + ANF index generated by `index`."]
   ["*.ecimg"                   "Pre-compiled snapshot images produced by `image build`."]])

;; ── Lookup & Typo Suggestions ───────────────────────────────────────────────

(defn find-command [cmd-name]
  (first (filter (fn [c]
                   (or (= (:name c) cmd-name)
                       (some #(= % cmd-name) (:aliases c))))
                 commands)))

(defn levenshtein [a b]
  (let [na (count a)
        nb (count b)]
    (cond
      (zero? na) nb
      (zero? nb) na
      :else
      (loop [i 1
             prev (vec (range (inc nb)))]
        (if (> i na)
          (nth prev nb)
          (let [ca (subs a (dec i) i)
                curr (loop [j 1
                            row [i]]
                       (if (> j nb)
                         row
                         (let [cb (subs b (dec j) j)
                               cost (if (= ca cb) 0 1)
                               v (min (inc (nth prev j))
                                      (inc (nth row (dec j)))
                                      (+ (nth prev (dec j)) cost))]
                           (recur (inc j) (conj row v)))))]
            (recur (inc i) curr)))))))

(defn suggest-command [input]
  (let [candidates (concat (map :name commands)
                           ["help" "version"]
                           (mapcat :aliases commands))
        scored (map (fn [c] [(levenshtein input c) c]) candidates)
        [best-d best-c] (reduce (fn [[bd bc] [d c]]
                                  (if (< d bd) [d c] [bd bc]))
                                [999 nil]
                                scored)]
    (when (and best-c (<= best-d 2))
      best-c)))

(defn- expand-cli [cli s]
  (str/replace s "{cli}" cli))

(defn- format-option-label [opt]
  (let [base (if (:short opt)
               (str (:short opt) ", " (:long opt))
               (:long opt))]
    (if (:arg opt)
      (str base " <" (:arg opt) ">")
      base)))

;; ── UI Hiccup Views (rendered via ui.render.engine.surface.targets/render-tui) ──────────

(defn- section-heading [title]
  [:div {:look {:type :heading :tone :warning}} title])

(defn root-help-view [cli]
  (let [qs [[(str cli " eval '(+ 2 3)'") "Try Enchant without creating a file"]
            [(str cli " repl") "Explore live values. Type :help to see commands"]
            [(str cli " run hello.ec -- arg") "Run a file and pass arguments after --"]
            [(str cli " task list") "See what this project can run"]
            [(str cli " ask \"draw vector shapes or glass UI\"") "Find modules & functions by natural-language question"]
            [(str cli " ask modules") "Browse project and installed namespaces"]
            [(str cli " ask modules ui --tree") "Explore UI components, materials, layout and render engine"]
            [(str cli " ask modules gen --tree") "Find model chat, code generation and interactive sessions"]
            [(str cli " ask modules browser") "Explore page control and recording"]
            [(str cli " ask modules scenario --tree") "Find multi-user checks and replay tools"]
            [(str cli " ask doc my.app/main") "Read a definition without loading it"]
            [(str cli " ask impact my.app/main") "See what a change could affect"]
            [(str cli " migrate") "Preview import updates. Add --apply to write"]
            [(str cli " gate --json app.ec") "Check a file and return structured findings"]]]
    [:div {:look [:stack :gap :tight]}
     [:div {:look [:stack]}
      [:row {:look [:row :gap :tight]}
       [:span {:look {:type :title :tone :accent}} cli]
       [:span {:look {:type :title}} "— run, explore and improve Enchant programs"]]
      [:div {:look {:ink :muted}}
       "Start with eval or repl anywhere. Project commands read env.ec in your project."]]
     ""
     (section-heading "USAGE:")
     [:div {:look [:stack :pad [:none :tight]]}
      (str cli " [GLOBAL OPTIONS] <COMMAND> [ARGS...]")]
     ""
     (section-heading "QUICK START • choose a goal")
     [:div {:look [:stack :pad [:none :tight]]}
      (for [[cmd-str desc] qs]
        [:row {:look [:row :gap :tight]}
         [:span {:look {:type :mono :tone :info} :width 34} cmd-str]
         [:span desc]])]
     ""
     (for [g groups]
       [:div {:look [:stack]}
        (section-heading (str (:title g) ":"))
        [:div {:look [:stack :pad [:none :tight]]}
         (for [c (filter #(= (:group %) (:key g)) commands)]
           [:row {:look [:row :gap :tight]}
            [:span {:look {:type :mono :tone :info} :width 13} (:name c)]
            [:span (:summary c)]
            (when (:supports-json c)
              [:span {:look {:ink :muted}} "[--json]"])])]
        ""])
     (section-heading "GLOBAL OPTIONS:")
     [:div {:look [:stack :pad [:none :tight]]}
      (for [opt global-options]
        [:row {:look [:row :gap :tight]}
         [:span {:look {:type :mono :tone :success} :width 22} (format-option-label opt)]
         [:span (:description opt)]])]
     ""
     (section-heading "FILES & ENVIRONMENT:")
     [:div {:look [:stack :pad [:none :tight]]}
      "*.ec / *.bl            Plain Enchant / Beam-Lisp source files"
      "*.ec.org / *.bl.org    Literate Org-mode files (#+begin_src enchant)"
      "env.ec / env.bl        Optional project manifest (:paths, :deps, :aliases, :tasks, :env)"
      "ENCHANT_CORE        Optional override for embedded runtime/bootstrap/core.ec"
      "NO_COLOR               Disable ANSI color styling"]
     ""
     (section-heading "REPL-FIRST WORKFLOW")
     [:div {:look [:stack :pad [:none :tight]]}
      ":browse lists live namespaces. :spotter searches names. :doc explains a symbol."
      ":senders finds callers. :fork tries a change in isolation. :dirty lists unsaved definitions."]
     ""
     (section-heading "AGENTS & AUTOMATION:")
     [:div {:look [:stack :pad [:none :tight]]}
      [:row {:look [:row :gap :tight]}
       [:span {:look {:type :mono :tone :info}} (str cli " help --json")]
       [:span "Machine-readable CLI schema for all commands & flags"]]
      [:row {:look [:row :gap :tight]}
       [:span {:look {:type :mono :tone :info}} (str cli " <cmd> --help --json")]
       [:span "JSON schema for a single command"]]
      [:row {:look [:row :gap :tight]}
       [:span {:look {:type :mono :tone :info}} (str cli " mcp")]
       [:span "Start MCP JSON-RPC 2.0 server over stdio"]]
      [:div {:look {:ink :muted}}
       "Exit codes: 0 = ok, 1 = runtime/check error, 2 = CLI usage error, 3 = review project upgrade with ec migrate"]]
     ""
     [:div {:look {:ink :muted}}
      (str "Run '" cli " <command> --help' for command details, or '" cli " man' for the full manual.")]]))

(defn command-help-view [cli cmd]
  [:div {:look [:stack]}
   [:row {:look [:row :gap :tight]}
    [:span {:look {:type :title :tone :accent}} (str cli " " (:name cmd))]
    [:span "—"]
    [:span (:summary cmd)]
    (when (:supports-json cmd)
      [:span {:look {:ink :muted}} "[--json]"])]
   ""
   (section-heading "USAGE:")
   [:div {:look [:stack :pad [:none :tight]]}
    (expand-cli cli (:usage cmd))]
   ""
   (section-heading "DESCRIPTION:")
   [:div {:look [:stack :pad [:none :tight]]}
    (:description cmd)]
   (when (seq (:subcommands cmd))
     [:div {:look [:stack]}
      ""
      (section-heading "SUBCOMMANDS:")
      [:div {:look [:stack :pad [:none :tight]]}
       (for [sc (:subcommands cmd)]
         (let [label (if (empty? (:args sc))
                       (:name sc)
                       (str (:name sc) " " (:args sc)))]
           [:row {:look [:row :gap :tight]}
            [:span {:look {:type :mono :tone :info} :width 28} label]
            [:span (:summary sc)]
            (when (:legacy-alias sc)
              [:span {:look {:ink :muted}} (str "(alias: " (:legacy-alias sc) ")")])]))]])
   (when (seq (:options cmd))
     [:div {:look [:stack]}
      ""
      (section-heading "OPTIONS:")
      [:div {:look [:stack :pad [:none :tight]]}
       (for [opt (:options cmd)]
         [:row {:look [:row :gap :tight]}
          [:span {:look {:type :mono :tone :success} :width 22} (format-option-label opt)]
          [:span (:description opt)]])]])
   (when (seq (:examples cmd))
     [:div {:look [:stack]}
      ""
      (section-heading "EXAMPLES:")
      [:div {:look [:stack :pad [:none :tight]]}
       (for [ex (:examples cmd)]
         [:div {:look {:type :mono :tone :info}} (expand-cli cli ex)])]])
   (when (seq (:aliases cmd))
     [:div {:look [:stack]}
      ""
      [:div {:look {:ink :muted}}
       (str "Legacy aliases: " (str/join ", " (:aliases cmd)))]])])

(defn format-unknown-command [cli unknown]
  (let [sugg (suggest-command unknown)]
    (str "unknown command '" unknown "'"
         (when sugg (str "\n\n  did you mean: " cli " " sugg))
         "\n\nRun '" cli " --help' to list all commands.")))

(defn render-root-help [cli & [opts]]
  (tui/render-tui (root-help-view cli) opts))

(defn render-command-help [cli cmd-name & [opts]]
  (if-let [c (find-command cmd-name)]
    {:ok true :text (tui/render-tui (command-help-view cli c) opts)}
    {:ok false :error (format-unknown-command cli cmd-name)}))

(defn print-root-help! [cli & [opts]]
  (tui/print-tui! (root-help-view cli) opts))

(defn print-command-help! [cli cmd-name & [opts]]
  (if-let [c (find-command cmd-name)]
    (do (tui/print-tui! (command-help-view cli c) opts)
        {:ok true :text ""})
    {:ok false :error (format-unknown-command cli cmd-name)}))

;; ── Machine-Readable JSON Schema (via native ec.data.json/encode) ────────────────

(defn- option->json-map [opt]
  {"short" (:short opt)
   "long" (:long opt)
   "arg" (:arg opt)
   "description" (:description opt)})

(defn- subcommand->json-map [sc]
  {"name" (:name sc)
   "args" (:args sc)
   "summary" (:summary sc)
   "legacy_alias" (:legacy-alias sc)})

(defn- group-id [gkey]
  (:id (first (filter #(= (:key %) gkey) groups))))

(defn- command->json-map [cli c]
  {"name" (:name c)
   "group" (group-id (:group c))
   "summary" (:summary c)
   "description" (:description c)
   "usage" (expand-cli cli (:usage c))
   "supports_json" (:supports-json c)
   "options" (mapv option->json-map (:options c))
   "subcommands" (mapv subcommand->json-map (:subcommands c))
   "examples" (mapv #(expand-cli cli %) (:examples c))
   "aliases" (vec (:aliases c))})

(defn render-version [cli version json?]
  (if json?
    (ec.data.json/encode {"name" "enchant-native"
                     "cli" cli
                     "version" version
                     "schema_version" schema-version})
    (str cli " " version " (enchant-native)")))

(defn render-help-json [cli version target]
  (if target
    (if-let [c (find-command target)]
      {:ok true
       :text (ec.data.json/encode {"schema_version" schema-version
                              "cli" cli
                              "version" version
                              "command" (command->json-map cli c)})}
      {:ok false :error (format-unknown-command cli target)})
    {:ok true
     :text (ec.data.json/encode
             {"schema_version" schema-version
              "cli" cli
              "version" version
              "repl_first_workflow" repl-first-workflow
              "exit_codes" {"ok" 0 "runtime_or_check_error" 1 "usage_error" 2}
              "groups" (mapv (fn [g] {"id" (:id g) "title" (:title g)}) groups)
              "global_options" (mapv option->json-map global-options)
              "commands" (mapv #(command->json-map cli %) commands)})}))

;; ── Roff Manual Page Generator (`ec(1)`) ────────────────────────────────────

(defn- roff-escape [s]
  (-> (str s)
      (str/replace "\\" "\\\\")
      (str/replace "-" "\\-")))

(defn render-man-page [cli version]
  (let [cli-up (str/upper-case cli)
        cli-r  (roff-escape cli)
        ver-r  (roff-escape version)
        lines  (atom [])
        add!   (fn [s] (swap! lines conj s))]
    (add! (str ".TH \"" (roff-escape cli-up) "\" \"1\" \"\" \"Enchant " ver-r "\" \"Enchant User Manual\""))
    (add! ".SH NAME")
    (add! (str cli-r " \\- Enchant native runtime, verifier, and code\\-intelligence CLI"))
    (add! ".SH SYNOPSIS")
    (add! (str ".B " cli-r))
    (add! "[\\fIGLOBAL OPTIONS\\fR] \\fICOMMAND\\fR [\\fIARGS\\fR...]")
    (add! ".SH DESCRIPTION")
    (add! ".B Enchant")
    (add! "is a Lisp\\-family language with a fast native runtime (tier\\-0 bytecode VM and tier\\-1 JIT), static and deep proof verification (IC3/PDR, AARA, QTT), and built\\-in semantic + ANF code intelligence.")
    (add! ".PP")
    (add! "It runs standalone with no local repository checkout required: the core prelude (\\fIcore.ec\\fR and \\fIcompat.ec\\fR) is embedded directly inside the binary. Both plain source files (\\fB.ec\\fR, legacy \\fB.bl\\fR) and literate Org\\-mode notebooks (\\fB.ec.org\\fR, \\fB.bl.org\\fR with \\fB#+begin_src enchant\\fR blocks) are first\\-class.")
    (add! ".SH QUICK START")
    (add! "Evaluate an expression with zero setup:")
    (add! ".PP\n.RS 4\n.nf")
    (add! (str cli-r " eval '(map inc [1 2 3])'"))
    (add! ".fi\n.RE")
    (add! ".PP\nCreate and run a plain Enchant file (\\fIhello.ec\\fR):")
    (add! ".PP\n.RS 4\n.nf")
    (add! "(ns hello)\n(println \"Hello from Enchant!\" (map inc [1 2 3]))")
    (add! ".fi\n.RE")
    (add! ".PP\n.RS 4\n.nf")
    (add! (str cli-r " run hello.ec"))
    (add! ".fi\n.RE")
    (add! ".PP\nOr run a literate Org\\-mode notebook (\\fInotebook.ec.org\\fR):")
    (add! ".PP\n.RS 4\n.nf")
    (add! (str cli-r " run notebook.ec.org\n" cli-r " gate \\-\\-json hello.ec"))
    (add! ".fi\n.RE")

    (add! ".SH REPL-FIRST DEVELOPMENT")
    (add! "All Enchant development (libraries, scripts, servers, CLIs, and portable UI apps) is designed to be \\fBREPL-first\\fR rather than blind edit\\-compile\\-restart loops. Both humans and AI coding agents should work inside the living Enchant REPL (\\fBec mcp\\fR, \\fBec repl\\fR, \\fBec realm\\fR, or a running app's \\fB\\-\\-repl\\-port\\fR):")
    (doseq [step repl-first-workflow]
      (add! (str ".IP \\(bu 2\n" (roff-escape step))))
    (add! ".PP\nReloading live UI apps without restarting:")
    (add! ".PP\n.RS 4\n.nf")
    (add! "(gui/stats)\n(gui/reload!)\n(gui/screenshot \"/tmp/live.png\")")
    (add! ".fi\n.RE")

    (add! ".SH GLOBAL OPTIONS")
    (doseq [opt global-options]
      (add! (str ".TP\n.B " (roff-escape (format-option-label opt)) "\n" (roff-escape (:description opt)))))

    (add! ".SH COMMANDS")
    (doseq [g groups]
      (add! (str ".SS " (roff-escape (:title g))))
      (doseq [c (filter #(= (:group %) (:key g)) commands)]
        (add! (str ".TP\n.B " (roff-escape (expand-cli cli (:usage c)))))
        (add! (roff-escape (:description c)))
        (when (seq (:subcommands c))
          (add! ".RS")
          (doseq [sc (:subcommands c)]
            (let [lbl (if (empty? (:args sc)) (:name sc) (str (:name sc) " " (:args sc)))
                  al  (if (:legacy-alias sc) (str " (legacy alias: " (:legacy-alias sc) ")") "")]
              (add! (str ".TP\n.B " (roff-escape lbl) "\n" (roff-escape (str (:summary sc) al))))))
          (add! ".RE"))
        (when (seq (:options c))
          (add! ".RS")
          (doseq [opt (:options c)]
            (add! (str ".TP\n.B " (roff-escape (format-option-label opt)) "\n" (roff-escape (:description opt)))))
          (add! ".RE"))
        (when (seq (:examples c))
          (add! ".RS\n.PP\nExamples:\n.nf")
          (doseq [ex (:examples c)]
            (add! (str "  " (roff-escape (expand-cli cli ex)))))
          (add! ".fi\n.RE"))))

    (add! ".SH AGENT AND AUTOMATION INTERFACE")
    (add! (str "Run \\fB" cli-r " help \\-\\-json\\fR for a complete machine\\-readable schema of every command, group, flag, subcommand, example, and exit code, or \\fB" cli-r " <command> \\-\\-help \\-\\-json\\fR for a single command."))
    (add! ".PP")
    (add! (str "Structured JSON output (\\fB\\-\\-json\\fR) is supported on \\fBcheck\\fR, \\fBlint\\fR, \\fBverify\\fR, \\fBprove\\fR, \\fBgate\\fR, \\fBtest\\fR, \\fBprobe\\fR, \\fBask\\fR, \\fBsearch\\fR, \\fBsimilar\\fR, \\fBclones\\fR, \\fBindex\\fR, \\fBradar\\fR, and \\fBdrift\\fR. Help and command data are written to stdout; diagnostics and CLI errors are written to stderr (as JSON when \\fB\\-\\-json\\fR is active). For persistent tool access, run \\fB" cli-r " mcp\\fR (MCP JSON\\-RPC 2.0 over stdio) or \\fB" cli-r " daemon\\fR (HTTP + MCP)."))

    (add! ".SH ENVIRONMENT")
    (doseq [[k desc] env-vars]
      (add! (str ".TP\n.B " (roff-escape k) "\n" (roff-escape desc))))

    (add! ".SH FILES")
    (doseq [[f desc] files-info]
      (add! (str ".TP\n.I " (roff-escape f) "\n" (roff-escape desc))))

    (add! ".SH EXIT STATUS")
    (add! ".TP\n.B 0\nSuccess (including help, version, and man output).")
    (add! ".TP\n.B 1\nRuntime, evaluation, check, verification, or test failure.")
    (add! ".TP\n.B 2\nCLI usage error or unknown command.")
    (add! ".TP\n.B 3\nExecution paused for project upgrade review. Run ec migrate.")
    (str (str/join "\n" @lines) "\n")))
