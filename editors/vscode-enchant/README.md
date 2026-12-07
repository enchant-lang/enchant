# VS Code / Cursor / Zed Wiring for Enchant (`ec lsp`)

`ec lsp` speaks standard stdio JSON-RPC 2.0 (`Content-Length:` framing) with:
- Live `< 2 ms` diagnostics (`SYNTAX_ERROR`, `DYNAMIC_ATOM_INTERN`, `MONOTONE_STATE_GROWTH`, `LOCK_REENTRY_RISK`, concolic `DIV_BY_ZERO` witnesses)
- Proof-carrying hover (`purity`, `unbox_eligible`, `borrow-params`, `egglog_rewrites`, IC3/PDR invariants, AARA heap bounds)
- Inline Proof Gutter (`textDocument/inlayHint`: `✓ 2×i48 · ≤64B heap · 2/2 linear`)
- Runnable `defexample` / `defn` CodeLenses (`enchant.runExample`, `enchant.probeFn`)

## Quick Wiring (Generic LSP Client / VS Code Tasks)

Point any generic LSP client extension (or Zed `lsp` config) at:

```json
{
  "command": "ec",
  "args": ["lsp"],
  "languages": ["enchant", "clojure"],
  "fileExtensions": [".ec", ".bl", ".ec.org", ".bl.org"]
}
```

Verify the server anytime:

```sh
ec lsp --self-test
ec mcp --self-test
```
