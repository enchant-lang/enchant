# Enchant Edit · literate experiments

Start with [The garden line](../../examples/studio/README.md). Run `prototypes/folio/run node` for the integrated Document Studio and Enchant Edit browser. The scenario lab below remains available for replay debugging.

```sh
prototypes/folio/run agent context examples/studio/garden.ec.org fare
prototypes/folio/run agent trial examples/studio/garden.ec.org fare/thread return-trip/thread
prototypes/folio/run agent check examples/studio/garden.ec.org
```

## Scenario lab

![A lesson playing in Enchant Edit](walkthrough.png)

Run `prototypes/folio/run web` from the checkout and open http://127.0.0.1:4141.
The launcher uses the checkout's Enchant Edit app and native executable.
It applies [the experimental web protocol](editor.patch) to a temporary
copy of the portable UI with the system patch tool.

## Shared editing primitives

Require `[ec.dev.source.selection :as sel]` in an editor, scenario or harness.
`(sel/map-span [[1 2 "😀😀"]] [1 3])` returns `[1 4]`. Splices use sorted,
non-overlapping, half-open code point offsets. The left endpoint stays
before an insertion and the right endpoint follows it. Use `sel/map-pos`
with explicit bias for carets. `ec.dev.source.ops` delegates to this same source.

The browser loads that namespace into Enchant WASM. `sel/step` takes an
indexed tree of `[start end parent child-ids]`, a node ID and a direction
(left, in, out, right numbered 0 to 3). It returns `[id start end]`.
Node zero is the invisible root. The JS adapter supplies numeric input
and paints the range. The host confirms each command. Run
`node prototypes/folio/measure/parity.cjs` to compare both runtimes.

Next, keep a revisioned tree in the browser and send changed nodes only.
Use the position mapper for local anchors, diagnostics and review marks.
Full text changes need a Unicode-safe slice primitive in browser WASM.
The native reader still owns parsing, proposal validation and persistence.
Never interpolate user text into VM expressions.

## A few minutes at the keyboard

1. Choose **Walk me through**. Use **Next step** or press `l l l`.
   Compare the previews below the selection. Press `T` to thread the call.
   Click **Save** to review the exact replacement. Open **Source** and add a
   line above the first heading. Apply the change and look at the source again.
   Try changing the calculation instead. The stale proposal is blocked.
2. Choose **Notebook → Reset copy** and **Break a check**. Compare the expected
   selection with the highlighted one. Click step three and try a different
   move, or cancel. The [lesson](lesson.ec.org) supplies the browser and CLI.
3. Start **Record moves** in a clean cell. Press `j l l l T`, choose **Replay 5**
   and walk backwards. Branch at the calculation. This is a scratch rehearsal
   from the first form. Recording supports single structural commands listed in
   [enchant.notebook](../../priv/std/ec/code/notebook.ec). It stops on typing or a move it cannot reproduce.
4. **Notebook → Impact** follows possible readers in waves, across headings.
   Fold a passage, open a reader in the editor or compare it with the raw
   source. Symbol mentions can include local bindings and quoted names.
   These are leads for review, not a compiler call graph.

Each web view has an in-memory practice copy. A reload can recover a
view while the process retains it. The host keeps up to twelve recent views.
Restarting the service discards them.
The source tab edits that copy directly. Review protects structural cell
edits, and requires a unique explicit ID to rebase across a document change.
An edited cell needs review or undo before switching. Switching cells starts
a new editor history. No documents or proposals are sent to another service.

## Try other inputs

```sh
FOLIO_FILE=path/to/notes.ec.org prototypes/folio/run web 4142
prototypes/folio/run trace
prototypes/folio/run trace prototypes/folio/journey.ec.org pair nav/in nav/next
prototypes/folio/run test
prototypes/folio/run repl
```

Use small local documents with Enchant source blocks. The reading view groups
nearby prose by cell. Source preserves the rest of the document. The built-in
fare lesson is specific to the sample. The web editor disables its eval
commands. Keep the development server on localhost because the portable host
has a REPL.

The trace command emits a readable Enchant map containing a scenario Run
and a proposed cell replacement. A refutation exits with status 1. The default
lesson checks the selected text at every step. Custom command lists check
allowlisting and delimiter balance only. They do not establish semantic
equivalence. A harness can call `folio/replay` with explicit expectations
over source, selection or range, then inspect `folio/apply-proposal`'s return
value. Neither function writes a file.

## Where the pieces belong

| Layer | Responsibility | Other consumers |
| --- | --- | --- |
| Literate reader | Keep span boundaries and cell identity in `bl.doc.spans`. Return source coordinates with the enclosing heading path. | Loader, formatter, Omega passage projections |
| Structural editing | Share the lossless tree, reversible changes, command IDs and observed selections. Reuse the delta index across cells for larger files. | Coding harnesses, refactoring tools, lessons |
| Document transactions | Check the original passage and header, splice, then parse again. A review can carry the original quote and a proposed change. | Omega notebook edits, Team Machine proposal review |
| Scenario runner | Keep actions, observations and assertions separate. Preserve every failed claim at a step. | CI, human debugging, agent regression examples |
| Loom and editor | Present code, hints, folds and review through the existing screen, parts and split-peek motif. Keep file and execution authority in the host. | Desktop, terminal and web clients |

Omega's in-place editor and Team Machine Next's evidence checks inspired the
proposal design. Integration with their transports, durable review and
multi-user editing remain future work.

## Measurements

Run `prototypes/folio/run profile` for per-stage native timings, the UI oracle,
Loom motif nesting checks and the 80-cell incremental index comparison.
[Read the browser and native measurements](measure/README.md).
