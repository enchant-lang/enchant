# Interactive Development in Enchant (Living Project Realm REPL)

Enchant is a living Lisp runtime. Whether you are working on Enchant itself or
building any application in Enchant (`.ec` / `.ec.org`), develop interactively
inside the project's living realm REPL rather than running blind edit-file →
batch-test loops.

## Starting the living project realm

- **Interactive terminal REPL:** `ec repl` boots a living realm configured from
  the nearest `env.ec` (`:paths`, `:aliases`, `:repl`).
- **Shared human + agent realm:** `ec realm serve` hosts the project realm on
  `.enchant/realm.sock`. Humans attach with `ec realm repl`; AI agents attach
  automatically via `ec mcp`.
- **AI agents (MCP):** Configure `ec mcp` in `.mcp.json` (or your agent's MCP
  config). On `initialize`, `ec mcp` attaches to `.enchant/realm.sock` (or boots
  a persistent realm from `env.ec`) and delivers the REPL-first workflow in
  `initialize.instructions`.

Configure default namespaces and init forms in `env.ec`:

```clojure
{:paths ["src" "test"]
 :repl {:ns 'my.app
        :init-ns ['my.app]
        :socket ".enchant/realm.sock"}}
```

## 1. Discover live before editing (Smalltalk style)

Query the running world directly instead of grepping files:

| Terminal (`ec repl`) | MCP (`enchant_repl_discover` / `inspect`) | What it does |
|---|---|---|
| `:browse [ns]` | `op: "browse"` | List namespaces or public/private vars in a namespace |
| `:spotter <q>` | `op: "spotter"` | Unified search across live vars, docs, protocols, and indexed symbols |
| `:doc <sym>` / `:source <sym>` | `op: "doc"` / `"source"` | Inspect live docstrings, arglists, and source |
| `:what-can <expr>` | `op: "what-can"` | Inspect a live value's type tag, keys, inspector views, and satisfied protocols |
| `:find-fn [args] expected` | `op: "find-fn"` | Smalltalk MethodFinder — search pure functions by input/output example |
| `:senders <sym>` / `:implementors <sym>` | `op: "senders"` / `"implementors"` | Live + indexed call-graph senders and protocol/multimethod implementors |
| `:inspect <expr>` | `enchant_repl_inspect` | Moldable bounded inspection with drill-down paths |
| `:trace <sym>` / `:trace-log` | `op: "trace"` / `"trace-log"` | Trace calls without scattering `println` statements |
| `:proof <sym>` | `op: "proof"` | Inspect live purity, totality, and deep verification summaries |

## 2. Suspend, implement, and fix in place (Common Lisp restarts)

Unhandled errors do not unwind and destroy your call stack. Execution suspends
live (`DBG:N=>` in `ec repl`, or `status: "suspended"` with `debug_id`,
`frames`, and `restarts` in `enchant_repl_eval`):

- **Inspect live locals inside a suspended frame:** `:in <fid> <expr>` (MCP:
  `enchant_repl_debug` with `action: "eval-in-frame"`).
- **Implement a missing function and proceed:** `:impl (defn missing [x] ...)`
  (MCP: `action: "restart"`, `restart: "implement-and-retry"`).
- **Extend a missing protocol and proceed:** MCP `restart:
  "extend-protocol-and-retry"` (or evaluate `extend-type` and `:retry`).
- **Fix a buggy function and replay its frame:** `:fix <fid> (defn f [...] ...)`
  (MCP: `restart: "redefine-and-retry-frame"`).
- **Substitute a value or abort:** `:use <expr>` / `:abort`.

## 3. Promote verified definitions straight to Git source

Unlike opaque image systems, Enchant stays Git-native:

- `:dirty` (`op: "dirty"`) lists live definitions created or redefined in the
  REPL that have not been written to source files yet.
- `:capture-example <name> <expr>` (`op: "capture-example"`) freezes a live
  reproduction into a regression test.
- `:save-def <ns/sym> <file>` (`enchant_repl_commit_def`) splices the verified
  definition back into `.ec`/`.ec.org` by exact AST span with atomic rollback
  and deep verification.

## 4. Speculative realm forks and final gate

- `:fork <expr>` (`enchant_repl_fork`) runs risky refactors in a millisecond
  isolated child realm and reaps it with zero side effects on the parent world.
- Close work with `ec verify --deep`, `ec test`, or `ec gate --json`.

See `ec man` (`docs/man/man1/ec.1`) or `ec help --json` for the complete CLI and
machine-readable agent contract.
