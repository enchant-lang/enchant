(ns vc
  "Datom-native version control for Enchant (`ec vc`).

   Built on Datom's temporal database, native SHA-256 content-addressed storage,
   Mergiraf-style structural 3-way merge (Enchant + Tree-sitter polyglot),
   µKanren relational reasoning (`vc.logic`), Rig supervision (`vc.system`),
   native Datom-to-Datom SSH/local/HTTP replication (`vc.proto`, `vc.hub`), and
   opt-in Git boundary interoperability (`vc.bridge.git`)."
  (:require [vc.repo :as repo]
            [vc.dag :as dag]
            [vc.logic :as vc-logic]
            [vc.push :as push]
            [vc.system :as sys]
            [vc.hub :as hub]))

(defn init!
  "Initialize a Datom-native SHA-256 repository in `dir` (or take over `.git/`).
   Pass `{:bare? true}` for a bare server repo or `{:git? true}` to opt into `.git/`."
  ([dir] (repo/init! dir))
  ([dir opts] (repo/init! dir opts)))

(defn open
  "Open an existing `vc` repository walking upward from `dir`."
  ([dir] (repo/open dir))
  ([dir opts] (repo/open dir opts)))

(defn close! "Close an open `vc` repository handle." [r] (repo/close! r))

(defn clone!
  "Clone a native `vc` remote (local bare folder, plain SSH folder, or `evchub` HTTP)."
  ([url dest-dir] (repo/clone! url dest-dir))
  ([url dest-dir opts] (repo/clone! url dest-dir opts)))

(defn status "Snapshot working copy and return structured status for `@`." [r] (repo/status r))

(defn log
  "Return ordered log entries matching JJ-style `revset` (default `all()`)."
  ([r] (repo/log r))
  ([r revset] (repo/log r revset))
  ([r revset limit] (repo/log r revset limit)))

(defn diff
  "Compute unified text diff plus structural definition diff for `rev` (default `@`)."
  ([r] (repo/diff r))
  ([r rev] (repo/diff r rev)))

(defn commit! "Describe `@`, advance active branch bookmark, and start fresh `@`." [r msg] (repo/commit! r msg))
(defn describe!
  "Set description of `rev` (default `@`), auto-rebasing active descendants."
  ([r msg] (repo/describe! r msg))
  ([r rev msg] (repo/describe! r rev msg)))

(defn new!
  "Create a new working-copy change on top of `parent-revs` (2+ revs performs 3-way merge)."
  ([r] (repo/new! r))
  ([r parent-revs] (repo/new! r parent-revs))
  ([r parent-revs msg] (repo/new! r parent-revs msg)))

(defn edit! "Switch working copy `@` to edit existing revision `rev`." [r rev] (repo/edit! r rev))

(defn squash!
  "Fold `from-rev` (default `@`) into its parent (or `into-rev`), auto-rebasing descendants."
  ([r] (repo/squash! r))
  ([r from-rev into-rev] (repo/squash! r from-rev into-rev)))

(defn abandon! "Abandon `rev`, reparenting active children onto its parents." [r rev] (repo/abandon! r rev))

(defn rebase!
  "Rebase `src` + descendants onto `dst`. Pass `{:dry-run? true}` for zero-write `datom/with` preview."
  ([r src dst] (repo/rebase! r src dst))
  ([r src dst opts] (repo/rebase! r src dst opts)))

(defn merge! "3-way structural + Patience merge of `other-rev` into `@`." [r other-rev] (repo/merge! r other-rev))
(defn undo! "Non-destructively undo the last operation via Datom `as-of`." [r] (repo/undo! r))

(defn op-log
  "Inspect the Datom operation log (`:op/*` facts on `:db/current-tx`)."
  ([r] (repo/op-log r))
  ([r limit] (repo/op-log r limit)))

(defn op-restore! "Time-travel repository state to Datom transaction `tx`." [r tx] (repo/op-restore! r tx))

(defn bookmark-set!
  "Set bookmark `name` to `rev` (default `@`)."
  ([r bm] (repo/bookmark-set! r bm))
  ([r bm rev] (repo/bookmark-set! r bm rev)))

(defn bookmark-delete! "Delete local bookmark `name`." [r bm] (repo/bookmark-delete! r bm))
(defn bookmarks "List all bookmarks, tags, and remote tracking refs." [r] (repo/bookmarks r))

(defn remote-add! "Add or update named remote `name` -> `url`." [r nm url] (repo/remote-add! r nm url))
(defn remote-remove! "Remove named remote `name`." [r nm] (repo/remote-remove! r nm))
(defn remotes "List configured remotes." [r] (repo/remotes r))

(defn fetch!
  "Fetch commits, Change IDs, and proofs from a native or opt-in Git remote."
  ([r] (repo/fetch! r))
  ([r args] (repo/fetch! r args))
  ([r args opts] (repo/fetch! r args opts)))

(defn pull!
  "Fetch and fast-forward or 3-way structural-merge remote changes into `@`."
  ([r] (repo/pull! r))
  ([r args] (repo/pull! r args))
  ([r args opts] (repo/pull! r args opts)))

(defn push!
  "Push bookmarks natively (with concurrent auto-merge) or via opt-in Git transport."
  ([r] (repo/push! r))
  ([r args] (repo/push! r args))
  ([r args opts] (repo/push! r args opts)))

(defn attest!
  "Attach a structured verification proof (`:tests`, `:verify-deep`, `:smell`, `:review`) to a commit."
  ([r kind st] (repo/attest! r kind st))
  ([r rev kind st detail] (repo/attest! r rev kind st detail)))

(defn export-git!
  "Opt-in Git boundary export: synthesize bit-exact Git SHA-1 objects & refs for Git clients."
  ([r] (repo/export-git! r))
  ([r opts] (repo/export-git! r opts)))

(defn sync-git!
  "Opt-in Git boundary import: ingest external commits/refs from `.git/`."
  ([r] (repo/sync-git! r))
  ([r opts] (repo/sync-git! r opts)))

(defn verify-invariants "Prove repository DAG & change invariants via `vc.logic`." [db] (vc-logic/verify-invariants db))
(defn revset "Evaluate JJ-style revset expression against Datom `db`." [db expr] (dag/eval-revset db expr))
(defn push-wave! "Apply a concurrent batch of pushes onto `bm` in one atomic transaction." [r bm pushes] (push/apply-push-wave! r bm pushes))
(defn start-system! "Boot a Rig-supervised live `vc` component topology." ([root] (sys/start! root)) ([root opts] (sys/start! root opts)))
(defn start-hub! "Start a hosted multi-repository `evchub` HTTP server." ([root] (hub/start! root)) ([root opts] (hub/start! root opts)))
