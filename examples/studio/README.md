# Document Studio

One practice dossier, three hosts and one history. Try it from the Enchant checkout.

```sh
examples/studio/run                         # http://127.0.0.1:4167
examples/studio/run --target gui
examples/studio/run --target tui
examples/studio/run --target tui,web --port 4168
examples/studio/run --file /path/to/notes.bl.org
examples/studio/run check
```

Use one process per document. Combined targets share a session. The local web host includes the developer REPL. Keep it on loopback and use only with trusted clients. Opening a document never runs its cells. The default file is a writable copy in `.local/studio/practice.ec.org`. With `--file`, Save writes the selected file after checking its disk basis. Use a copy for a live Harness transcript or a managed Team Machine document.

![The practice file and its editable projection](split.png)

## A minute in the garden

1. Click **proposed** beside Saturday seating. Watch just the status change in the Org header.
2. Change **Review** in the terrace row, then one of the identical **Ready** cells. Each control owns a different source range. Edit the heading and press Enter. Fold and reopen the section.
3. Press **Thread calls**. The Enchant editor rewrites the calculation inside c1. The result is a historical record and can be stale. **Nest calls** reverses this example.
4. Open **History**. The last three replacements show what the buttons actually did. Undo and redo create transactions. Click **History** again to return.
5. Use **+ Block** or Ctrl-K and search for “Question”. Insert it and pick a response. Search for “cell” to add a new named Enchant cell. **Steer** appends escaped Harness prose. The demo sends nothing to an agent.
6. Edit the left pane and **Apply draft** to commit the whole draft as one edit. **Save** writes the file. Try **Read** on a phone-sized window. Ctrl-T cycles themes.
7. Run `examples/studio/checkpoint` after saving the practice document. Change the decision, save and checkpoint again. Inspect `jj log` in `.local/studio/jj-practice`. The helper uses JJ on PATH or Nix's nixpkgs#jujutsu. It creates a separate local repository, verifies the saved SHA-256 and copies only the practice file. Identical content skips the commit. It never initializes JJ in the author's repository.

![The actual edit records in an in-memory demonstration](history.png)

## Who owns each step

| Owner | Contract used here |
| --- | --- |
| Enchant and Omega | omega.document-source/index calls bl.doc.spans, assigns cell IDs and computes the outline. Omega's heading model interprets workflows from prose. live.edit.model retains physical endings. |
| Enchanted Skills | dossier.registry supplies the catalogue, templates, cell enums and allowed statuses. dossier.attrs reads headers and patches answers. |
| Team Machine Next | machine.spanned locates attributes, checkbox tokens and pipe cells in bytes. Convert at the row boundary into editor codepoints before producing a splice. |
| Harness | harness.doc creates named cells, headings and escaped steer text. A recorded result remains visible alongside its cell. |
| Loom | Editable regions own draft and commit interactions. The command palette supplies search and selection. The split motif and one event handler serve web, GPU and terminal. |
| Enchant Edit | ec.code.syntax and ec.code.ops handle eligible single-call rewrites. ec.code.history stores inverse splices and before/after hashes as ec.image datoms. ec.workbench journals saves. |

The demo requires the native binary used by bin/ec and trusted local checkouts. Override OMEGA_ROOT, TEAM_ROOT and DOSSIER_KIT to select them. Defaults are ~/projects/omega, ~/projects/general/team-machine-next and ~/projects/enchanted-skills/bl-org-dossier/kit. The launcher builds a cached native provider from named definitions in machine.spanned using Enchant's structural reader. It also selects regex-aware split for two Omega calls. These compatibility steps belong in upstream portable packages once qualified. No product checkout is rewritten.

## Boundaries and next steps

All registered templates are available for insertion. Decisions, questions, checkboxes, headings, matrix values and code have specialized interactions. Other blocks use simpler line or source views. Dynamic providers, Ensemble activation, remote synchronization and cell evaluation stay outside the demo. Use the source pane for unsupported constructs. Large documents currently rebuild the projection on each committed edit.

Document history lives in .enchant/edit-history keyed by file path. Check History for the storage mode. A store that cannot open falls back to memory. Save before closing. The UI reopens disk content and reconstructs matching undo history. The draft itself is transient.

The JJ bridge currently exports saved snapshots with the local record number and source digest. For production, retain stable document and edit IDs through renames, record JJ change ID and commit ID as separate facts, and model parentage and rewrites explicitly. Import on a matching hash or present a three-way review. Keep the edit log usable without a repository. Expose the same addressed edits to Ensemble and Harness with their own validation and authorization.
