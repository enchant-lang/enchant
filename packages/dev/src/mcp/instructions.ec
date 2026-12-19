(ns ^:native dev.mcp.instructions)

;; ============================================================================
;; dev.mcp.instructions — Single Source of Truth for Agent REPL-First Workflow
;;
;; One pure-Enchant corpus rendered identically into:
;;   1. MCP `initialize` result's `instructions` field (`dev.mcp.server`)
;;   2. `.claude/skills/enchant-tools/SKILL.md`
;;   3. `AGENTS.md` / `ec init` project templates
;; ============================================================================

(def protocol-steps
  [{:id    "discover-first"
    :title "0. Discover Enchant APIs & modules first with `enchant_ask`"
    :text  "Before grepping files or guessing namespaces, call `enchant_ask` with a natural-language query (e.g. `query: \"frosted glass material blur\"` or `query: \"draw vector paths and circles\"`), `mode: \"modules\"` (browse packages/submodules), `mode: \"guide\"` (curated recipes for `ui`, `graphics`, `liveview`, `io`, `datom`, `rig`, `vc`), or `mode: \"doc\"` (read any definition without loading it). Works across all installed Enchant packages (UI, 2D/3D graphics, shaders, LiveView, Datom, VC, stdlib) even without codebase access."}

   {:id    "realm-first"
    :title "1. Develop inside the live Enchant project realm REPL"
    :text  "Always start by exploring and testing inside the living project realm via `enchant_repl_eval` and `enchant_repl_discover` (the MCP server attaches to `.enchant/realm.sock` or boots the project's `env.ec` realm automatically). Do NOT fall back to blind edit-file -> batch-test loops."}

   {:id    "smalltalk-discover"
    :title "2. Discover live before editing (Smalltalk style)"
    :text  "Use `enchant_repl_discover` (`browse`, `spotter`, `doc`, `source`, `senders`, `implementors`, `what-can`, `find-fn`, `proof`) and `enchant_repl_inspect` to inspect live namespaces, values, protocols, and call graphs before writing code. Use `trace` / `trace-log` instead of scattering `println` statements."}

   {:id    "cl-restarts"
    :title "3. Fix & implement in place when suspended (Common Lisp / Smalltalk restarts)"
    :text  "When `enchant_repl_eval` returns `status: \"suspended\"` with a `debug_id`, `frames`, and `restarts`, DO NOT start over from scratch. Inspect live locals with `enchant_repl_debug` (`eval-in-frame`, `inspect`), implement missing functions (`implement-and-retry`), extend missing protocols (`extend-protocol-and-retry`), or fix buggy functions (`redefine-and-retry-frame`), and resume execution in place."}

   {:id    "promote-and-capture"
    :title "4. Promote verified REPL definitions to source & capture regression examples"
    :text  "Check `dirty` via `enchant_repl_discover`, capture fixed bugs with `capture-example`, and sync live definitions cleanly into `.ec`/`.ec.org` files via `enchant_repl_commit_def` (AST-span structural splice + atomic rollback + deep verification)."}

   {:id    "memory"
    :title "Measure repeated work"
    :text  "For lag or memory growth, compare enchant_memory snapshots for the same PID. Use ec lint --json on changed files and ec mem --probe FILE --samples 10 --iterations 100 --max-growth live-atoms=0 --json for trusted repeatable workloads. Add --collect to separate cycles from retained roots."}

   {:id    "structural-review"
    :title "Review a structural edit"
    :text  "Use `ec review commands FILE CELL` to inspect an addressed notebook cell. A model can choose from this menu with `gen.harness.review/propose!`. Keep decisions and writes in `dev.review`. Inspect `ec review show ID --json` and preview the answer at its exact token. Only record approval when authorized. A separate `ec review run ID` applies the approved edit."}

   {:id    "moldable-mesh"
    :title "Inspect Datom Next and mesh stores via datafy/nav and ec mesh"
    :text  "Use `clojure.datafy` (`datafy`/`nav`), `enchant_repl_inspect` (which walks 4-axis structural/causal/epistemic/bitemporal `nav` paths), and `ec mesh status|outbox|inspect|views|act|backup|restore|scrub [--dir DIR] [--json]` to inspect live stores, Epistemic DBSP views, Datom-stored living `:mesh.view/*` queries, and durable outbox queues."}

   {:id    "version-control"
    :title "Use Datom-native version control via `ec vc` and the `vc` package"
    :text  "Use `ec vc` (`init`, `takeover`, `status`, `log`, `diff`, `commit`, `new`, `rebase`, `merge`, `undo`, `logic`, `push`, `hub serve`, `export-git`, `sync-git`; all support `--json`) or `(require 'vc)` for Datom-native SHA-256 version control with JJ workflows, polyglot structural merge, uKanren proofs, and opt-in Git compatibility (`ec ask modules vc --tree`, `packages/vc/README.ec.org`)."}

   {:id    "architecture"
    :title "Check architecture and migration coverage"
    :text  "Run ec smell --json from the project root. Preview safe repairs with ec smell --fix. Add --apply to write an undoable batch. Review remaining advisories. Compare public APIs with ec smell --git REV. Keep CLI help, the man page and agent guidance in sync. For declarative blueprint reconciliation, Datom-backed state and managed OS process trees, use the `rig` package (`ec ask modules rig --tree`, `packages/rig/README.ec.org`)."}

   {:id    "living-math-realm"
    :title "Use the Living Mathematical Realm for proofs & E-Graph superoptimization"
    :text  "Use `enchant_math` (or `dev.math` in `ec repl`) to superoptimize pure Enchant ASTs via E-Graph equality saturation with proof chains (`optimize-form`, `certify-enchant`), formally translation-validate passes against the Lean-4 kernel (`ec prove ns/fn --pass egraph`), and prove/edit/time-travel Lean exports with O(Δ) DBSP certificates, TAG_IMMORTAL JIT reduction, ~15 µs Multiverse strategy races, and live neuro-symbolic premise retrieval."}

   {:id    "speculative-forks-and-gate"
    :title "5. Use speculative realm forks for risky changes and finish with `ec gate`"
    :text  "Test risky migrations or competing implementations safely in an isolated child realm via `enchant_repl_fork`, then finish every task with `ec verify --deep` / `ec test` / `ec gate`."}])

(defn render-mcp-instructions
  "Compact, high-signal instructions injected in MCP `initialize` result."
  []
  (str
    "Enchant Interactive Realm-REPL Protocol (REQUIRED):\n"
    (ec.str/join
      "\n"
      (mapv (fn [s] (str "- " (:title s) ": " (:text s)))
            protocol-steps))))

(defn render-workbench-instructions
  "Instructions injected in MCP `initialize` result when `--workbench` is active."
  []
  (str
    "# Enchant Polyglot Workbench (`ec mcp --workbench`)\n\n"
    "You have a zero-config flight recorder, safety net, and living workspace attached to this repository. "
    "Use these 7 domain-first tools across any language (TypeScript, Python, .pyj/.recipe/.pyx, Rust, Go, C/C++, SQL, JSON, Enchant) or non-coding task:\n\n"
    "- **`inspect`** — Parallel Tree-sitter understanding of ANY language (35+ built-in extensions/dialects + 100+ via zero-link Nix). Incrementally index symbols + reverse-indexed call/import graphs (`scope: \"repo\"`, omits unchanged files unless `verbose: true`; mount multiple repos via `roots`/`root`), shape large files token-leanly (`depth: \"classes\"|\"top\"|\"all\"`, `signatures_only: true`, `filter: \"...\"`), batch-slice (`nodes: [...]` or cross-file `slices: [{file, node, root?}]`), traverse O(matching files) `query: \"callers\"|\"callees\"|\"imports\"|\"importers\"`, run live S-expression `ts_query`, hybrid index-backed `search`, or warm LSP.\n"
    "- **`change`** — Propose (`dry_run: true`, true multi-hunk unified diffs with 3 context lines), replace/insert structurally (`position: \"replace\"|\"before\"|\"after\"|\"append_inside\"`), create files (`create: true`), race competing fixes (`candidates` + `promote: \"best\"`), or gate risky edits for human review (`require_approval: true`, `approve`, `reject`). Pre-validates syntax with Tree-sitter before touching disk, runs `verify: \"affected\"` (walks reverse Datom graph to run only impacted tests!), `verify: \"auto\"` (persistent Nix-cached), or `verify_lsp` inside a zero-pollution WAL transaction, auto-rolls back & distills lessons on failure, and supports one-click `undo`.\n"
    "- **`remember`** & **`recall`** — Durable ECR2 bitemporal memory (auto-checkpointed WAL) for facts, owners, pricing rules, and decisions with human ISO dates (`valid_from: \"2025-01-01\"`, `on: \"2025-06-15\"`), step time-travel (`as_of`), O(files) `kind: \"stats\"`, plain filters across `facts`/`symbols`/`diagnostics`/`changes`/`transcript` (with `root` filter), and raw multi-root `datalog` joins.\n"
    "- **`verify`** — Lazy-loaded exact checks: certified policy/logic proofs (`mode: \"prove\"`), exact integer/Ratio partitioning (`mode: \"optimize\"`), uKanren search (`mode: \"search\"`), and capability-sealed zero-side-effect what-if runs (`mode: \"sandbox\"`).\n"
    "- **`scratchpad`** — Fast ~12 ms living REPL with captured stdout, recoverable errors (`debug_id`), exact BigInt/Decimal/Ratio math, polyglot & multi-root helpers (`slurp`, `read-json`, `sh`, `wb-db`, `wb-q`, `wb-roots`, `wb-edges`, `wb-symbols`, `#json|...|`, `#time\"...\"`, `#d[...]`), and automatic recording to the replayable audit log.\n"
    "- **`board`** — Lazy-loaded live interactive browser Workbench UI so a human can watch Codebase, Changes (with unified hunk diffs & Undo), Knowledge (with 2D time-travel), and Audit Log in real time.\n"
    "- **Warm Daemon** — Run `ec mcp --workbench --daemon` to share one warm `.enchant/workbench.sock` across concurrent agents (`--stop-daemon` to checkpoint and stop)."))

(defn render-markdown-section
  "Markdown section for AGENTS.md and SKILL.md (rendered from the same corpus)."
  []
  (str
    "## Interactive Development: Living Project Realm REPL (REPL-First)\n\n"
    "When working on an Enchant project (`.ec` / `.ec.org`), **always develop interactively inside the project's living realm REPL** via `ec mcp` (`enchant_repl_*` tools) or `ec realm` / `ec repl` rather than running blind edit → full-suite loops:\n\n"
    (ec.str/join
      "\n"
      (mapv (fn [s] (str "- **" (:title s) ":** " (:text s)))
            protocol-steps))
    "\n"))
