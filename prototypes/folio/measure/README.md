# Enchant Edit measurement notes

Tests used the included fare notebook, Chromium, a loopback deployment of the
tailnet build and a shared workstation. The browser audit extends Notariat's
`scripts/inspect-browser.cjs` with patch sizes, layout geometry, long tasks,
clipped controls, browser errors, WASM activation and input timing. The
[native profile](profile.ec) uses Enchant's UI oracle and checks Loom motif
nesting, following Notariat's UI system tests.

| Observation | First deployment | Revised build |
| --- | ---: | ---: |
| Median key to first reply, ms | 70.1 | 15.8 |
| Median key to second animation frame after reply, ms | 75.1 | 23.9 |
| Inbound WebSocket bytes for 15 navigation replies | 63,390 | 30,756 |
| Viewport messages through the end of the same walk | 14 | 1 |
| Horizontal overflow at 390 px on open | 177 px | 0 px |
| Median view construction, native | 11.36 ms | 5.07 ms |
| Median HTML tree compilation, native | 14.45 ms | 5.11 ms |
| Portable history depth after 20 navigation moves | 21 | 1 |

The native trace uses 20 moves. The browser trace uses 15 paced keys with
repeated sibling walks to expose redundant screen updates. The frame metric
is an approximation of visible response. It includes scheduling delay. On
the original build, secondary viewport messages could arrive between replies.
These single runs do not predict production percentiles. The host experienced
memory pressure, and the numbers exclude cold startup. The final data index
change was checked separately and the functional suite was repeated over
the deployed HTTPS URL.

## Findings and limits

* The original patch adapter never booted WASM. The walker, now in
  [ec.dev.source.selection](../../../priv/std/ec/code/selection.ec),
  runs in Enchant WASM on a numeric projection of the native reader tree.
  The median synchronous key handler, including installing a CSS highlight,
  was 0.3 ms. It does not measure paint. The native editor confirms each move.
  Cells over 512 nodes, unsupported selections, browsers without highlights,
  and failed WASM initialization use native navigation. Regex tokenization,
  structural changes, history and full rendering still execute on the host.
* The runtime adds a 1,283,493-byte asset on first load. The phone flow with
  no repeated keyboard walk received 37,020 WebSocket bytes versus 25,898
  originally. The richer phone layout costs more. The transition cache helps
  repeated moves most. It holds up to 12 packets per socket, each under
  16,384 characters. The protocol clears references on resync.
* Layout measurement exposed a feedback loop between preview height and code
  rows. Resizing also exposed DOM patches addressing empty text children the
  HTML parser omitted. Both are exercised by [flows.cjs](flows.cjs).
* The view owns bounded caches for selection previews and document outlines.
  The portable history no longer records whole-state snapshots on cursor
  changes. Enchant Edit's own transaction log still handles undo and redo.
  This checks retained snapshot counts, not total process memory.
* In an 80-cell synthetic document, inserting one paragraph took 6.8 ms to
  refresh versus 48.1 ms to index from scratch. Both indexes compared equal.
  Source partitioning and rebuilding reader links still scan the document.
  Speculative previews are skipped for cells of 12,000 characters or more.
* The oracle reported no nesting violations in editor, notebook or review.
  Its editor score rose from 0.548 to 0.850. Two heuristic flags remain on
  the editor. The oracle is a structural signal, not an accessibility audit.

## Reproduce privately

Use a fresh disposable view. The flow changes its practice copy. The browser
programs require Playwright and Chromium. Set `CHROMIUM` if the executable
is outside the default profile. Run from the repository root.

```sh
umask 077
out="$HOME/.local/state/folio-audit/recheck"
mkdir -p "$out"
prototypes/folio/run profile > "$out/native.txt"
node prototypes/folio/measure/browser.cjs "$URL" "$out"
node prototypes/folio/measure/flows.cjs "$URL"
```

The browser program writes screenshots and a JSON report. Keep customer
documents and raw traces out of version control. The included images show
only the bundled example.

[Phone before](phone-before.png) · [Phone after](phone.png) · [Desktop after](../walkthrough.png)

The deployed tailnet URL returned a median of 25.2 ms in the same 15-key
frame test from this workstation. All eight deployed captures had zero
horizontal overflow and no clipped actions. The flow test also exercised
320, 390, 768, 900, 1024 and 1280 px widths. These are Chromium viewports,
not physical phones.
