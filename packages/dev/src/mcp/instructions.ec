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
  [{:id    "realm-first"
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

   {:id    "architecture"
    :title "Check architecture and migration coverage"
    :text  "Run ec smell --json from the project root. Preview safe repairs with ec smell --fix. Add --apply to write an undoable batch. Review remaining advisories. Compare public APIs with ec smell --git REV. Keep CLI help, the man page and agent guidance in sync. For declarative blueprint reconciliation, Datom-backed state and managed OS process trees, use the `rig` package (`ec ask modules rig --tree`, `packages/rig/README.ec.org`)."}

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
    "# Enchant Polyglot Living Workbench (`ec mcp --workbench`)\n\n"
    "You have Enchant's living realm attached directly to this workspace (zero `env.ec` required). "
    "Just use the REPL (`enchant_repl_eval`) — every evaluation is automatically appended to a living, "
    "re-runnable `.ec.org` session transcript and shares one durable ECR2 bitemporal Datom graph.\n\n"
    "- **Just use the REPL (`enchant_repl_eval` / `enchant_repl_debug` / `enchant_repl_inspect` / `enchant_repl_discover`):** "
    "Exact BigInt/Decimal/Ratio math, captured stdout, CL/Smalltalk suspended restarts, moldable inspection, live `apropos`/`what-can`/`find-fn`, "
    "polyglot helpers (`slurp`, `spit`, `read-json`, `parse-json`, `to-json`, `read-lines`, `ls`, `glob`, `sh`, `wb-db`, `wb-q`), "
    "and reader literals (`#json|...|`, `#d[...]`, `#time\"...\"`). Use `enchant_repl_fork` for capability-sealed zero-side-effect what-if runs.\n"
    "- **Polyglot structural editing & atomic verified refactors (`wb_code`):** "
    "`tree` reads any TS/JS/Rust/Go/Python/JSON/Org/Enchant file into a lossless span CST with SHA-256 `basis` (pass `node` to slice one declaration body); "
    "`index` / `references` / `hover` reuse warm external LSP sessions (`lsp_cmd`, e.g. `[\"typescript-language-server\" \"--stdio\"]`, `[\"rust-analyzer\"]`, `[\"ec\" \"lsp\"]`) or zero-dep CST to populate `:code.sym/*` and `:code.diag/*` in Datom; "
    "`tx` commits multi-file structural edits atomically via WAL with `verify` argv and/or `verify_lsp` diagnostic gating and automatic bit-for-bit rollback on failure; "
    "`undo` rolls back a committed transaction atomically.\n"
    "- **Durable ECR2 bitemporal memory, `.ec.org` transcript & live UI (`wb_memory`):** "
    "Persist facts with `valid_from`/`valid_to`, run Datalog joins across facts + `:code.sym/*` + `:code.diag/*` + `:wb.tx/*`, time-travel with `as_of` + `valid_at`, inspect the auto-recorded `.ec.org` session via `action: \"transcript\"`, or launch a live interactive `ui.render.portable` browser view via `action: \"view\"`.\n"
    "- **Honest exact reasoning (`wb_reason`):** "
    "Certified `logic.proof` theorems (`mode: \"prove\"`), uKanren relational search (`mode: \"search\"`), and exact integer/Ratio partitioning (`mode: \"partition\"`)."))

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
