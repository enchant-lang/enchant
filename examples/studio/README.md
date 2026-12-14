# Enchant Edit · The garden line

Open one [literate notebook](garden.ec.org) as a story, a program and a reviewable set of edits.
Run `examples/studio/run node` from the repository root and open http://127.0.0.1:4188/.
The launcher needs the [local providers](#who-owns-each-step) below.

![The garden line in Document](../../docs/enchant-edit/garden-doc.png)

## Edit where you read

Click or tap the words themselves. The caret stays in the page, including inside highlighted code. Edit the cover, headings, task labels, prose, decisions, matrix labels, recorded results and code. Use the chevron to fold a section and the checkbox to change a task. Document, Code and Focus share the same fields.

Click away or press **Ctrl/⌘ + Enter** to keep a change. **Esc** cancels it. While typing, the browser owns selection, composition and undo. Outside a field, use **Ctrl/⌘ + Z** and **Ctrl/⌘ + Shift + Z** to undo and redo document changes.

**Source** is editable too. Change one field there and the corresponding view updates locally. For broader changes, keep editing the full source or choose **Refresh views**. This sends your current copy to the connected server for a fresh reader pass. The reply goes only to this tab. It recomputes the arithmetic examples without evaluating arbitrary code. Refresh accepts up to 32,768 characters and 32 code cells. The original file stays unchanged.

**Source → Download copy** saves the current Org text locally, including while offline. Download before reloading the practice tab.

## Write in blocks

**Enter** splits a paragraph at the caret, carries on a checklist, or starts text below a heading. **Shift + Enter** inserts a soft line break in prose. Enter still inserts a line in code. Backspace removes an empty paragraph, task or heading you just inserted.

Choose **+** beside a row to insert there. **+ Block** or **Ctrl/⌘ + K** in Document adds at the end. Type **/** in an empty paragraph to turn it into text, a heading, a to-do, an Enchant cell, a decision or a note. Filter by typing, move with ↑ and ↓, press Enter to choose or Esc to close.

## Work on a program

Open **pricing.ec** next to **garden.ec.org**. Each file keeps its own edits and undo history. Select **receipt** in Definitions. Alt-click a nested form, or use the direction buttons to move through the tree. Try **Ctrl/⌘ + K**, type **wrap**, and preview a bracket wrap. Check the lines that would change, then apply or discard. Open **Code** in the garden and try the same tools on a cell.

Click code to type. After changing it, use **Re-read code** to update the tree. Focus the frame to use **h j k l** for previous, child, parent and next, **/** to find a form, or **Space** for commands. Searching uses the current syntax tree. Re-reading and command previews send the active file or cell (up to 65,536 characters) to the connected reader. The browser checks the forward and inverse edits before applying a preview.

![A standalone program in the garden](../../docs/enchant-edit/pricing.png)

Choose **Theme** for Garden, Loom, Ledger, Reactor or Pebble. Each supports light and dark modes. The browser remembers your appearance across both files and on reload. Download edits before reloading.

![Reactor at night](../../docs/enchant-edit/reactor.png)

Run the same browser workspace from the repository root with your own file.

```sh
./bin/ec run apps/editor/src/editor/main.ec -- --target web --port 4189 --file apps/editor/examples/pricing.ec
examples/studio/run node 4188 --file examples/studio/garden.ec.org
```

The first command needs only the Enchant checkout. For Org use the second launcher with the providers below. GUI, terminal, mixed targets, login-gated sessions and REPL sessions retain the portable host. Set ENCHANT_EDIT_CLASSIC=1 for its disk and evaluation commands in the standalone web editor. Only serve trusted material to trusted users.

## Ride the line

1. In **Document**, change **proposed**, check the invitations and click the opening paragraph to rewrite it. Change one **Ready** cell at the bottom. Open **Source** to see exactly which values moved. **Review** and undo those edits.
2. In **Code**, move the slider from 3 to 4. Fourteen becomes eighteen. Step through the five calculations and reset the example. On a narrow screen the calculation sits below the editor.
3. Replace the fare in place with `(defn fare [km] (-> 2 (* km) inc))`. Click away and choose **Find similar**. You can also try it directly from the preview. Inspect **The return trip** and apply it. The same operation uses 4 in that cell.
4. Use **Focus → Edited** for the result. Select **fare** in Code and switch to **Focus → Impact**. Only fare, pair and promise remain. These links follow symbol mentions.
5. Open **Agent** for a local read-only reproduction. A structural trial covers the selected operations. Use **Source** to copy a document with prose or arbitrary drafts.

![Code with the live fare calculation](../../docs/enchant-edit/garden-code.png)

This practice tab resets on reload. After initial sync the editor runs offline in Enchant WASM. The server supplies the original document to connected browsers. Use only material you intend to share. The numerical example covers one input. Unchecked drafts and recorded Org results have no verification guarantee.

Read the [design](../../docs/enchant-edit/architecture.ec.org), [monograph](../../docs/enchant-edit/one-change.ec.org) and [field journal](../../docs/enchant-edit/2026-12-12.ec.org).

## Work on disk with Studio

```sh
examples/studio/run                         # http://127.0.0.1:4167
examples/studio/run --target gui
examples/studio/run --target tui
examples/studio/run --target tui,web --port 4168
examples/studio/run --file /path/to/notes.bl.org
examples/studio/run check
```

Use one process per document. Combined targets share a session. The local web host includes the developer REPL. Keep it on loopback and use only with trusted clients. Opening a document never runs its cells. The default file is a writable copy in `.local/studio/practice.ec.org`. With `--file`, Save writes the selected file after checking its disk basis. Use a copy for a live Harness transcript or a managed Team Machine document.

New practice copies start with the garden line. Existing practice files are left alone. Choose **Open in Enchant Edit** on a cell and **Review cell** after editing. The native host adds document history, templates via **+ Block**, **Steer** for escaped Harness prose and **Save**. Combined targets share that host's history. The browser practice tab has its own history.

After saving the default practice document, run `examples/studio/checkpoint`. Inspect `jj log` in `.local/studio/jj-practice`. The helper uses JJ on PATH or Nix, verifies the saved SHA-256 and copies only the practice file into a separate local repository. Identical content skips the commit.

## Who owns each step

| Owner | Contract used here |
| --- | --- |
| Enchant and Omega | omega.document-source/index calls bl.doc.spans, assigns cell IDs and computes the outline. Omega's heading model interprets workflows from prose. ui.edit.model retains physical endings. |
| Enchanted Skills | dossier.registry supplies the catalogue, templates, cell enums and allowed statuses. dossier.attrs reads headers and patches answers. |
| Team Machine Next | machine.spanned locates attributes, checkbox tokens and pipe cells in bytes. Convert at the row boundary into editor codepoints before producing a splice. |
| Harness | gen.harness.document creates named cells, headings and escaped steer text. A recorded result remains visible alongside its cell. |
| Loom | Editable regions own draft and commit interactions. The command palette supplies search and selection. The split motif and one event handler serve web, GPU and terminal. |
| Enchant Edit | dev.source.syntax and dev.source.ops handle eligible single-call rewrites. dev.source.history stores inverse splices and before/after hashes as ec.image datoms. ec.workbench journals saves. |

The demo requires the native binary used by bin/ec and trusted local checkouts. Override OMEGA_ROOT, TEAM_ROOT and DOSSIER_KIT to select them. Defaults are ~/projects/omega, ~/projects/general/team-machine-next and ~/projects/enchanted-skills/bl-org-dossier/kit. The launcher builds a cached native provider from named definitions in machine.spanned using Enchant's structural reader. It also selects regex-aware split for two Omega calls. These compatibility steps belong in upstream portable packages once qualified. No product checkout is rewritten.

## Boundaries and next steps

On the native Studio host all registered templates are available for insertion. Decisions, questions, checkboxes, headings, matrix values and code have specialized interactions. Other blocks use simpler line or source views. Dynamic providers, Ensemble activation, remote synchronization and cell evaluation stay outside the demo. Use the source pane for unsupported constructs. Large documents currently rebuild the projection on each committed edit.

Document history lives in .enchant/edit-history keyed by file path. Check History for the storage mode. A store that cannot open falls back to memory. Save before closing. The UI reopens disk content and reconstructs matching undo history. The draft itself is transient.

The JJ bridge currently exports saved snapshots with the local record number and source digest. For production, retain stable document and edit IDs through renames, record JJ change ID and commit ID as separate facts, and model parentage and rewrites explicitly. Import on a matching hash or present a three-way review. Keep the edit log usable without a repository. Expose the same addressed edits to Ensemble and Harness with their own validation and authorization.
