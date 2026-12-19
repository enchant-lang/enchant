(ns vc.cli
  "Command-line interface for `ec vc` — Datom-native SHA-256 version control for Enchant
   with JJ workflows, polyglot structural merge, µKanren logic proofs, native SSH/HTTP
   replication (`evchub`), opt-in Git boundary interop, and structured `--json` output."
  (:require [clojure.string :as str]
            [datom]
            [datom.db]
            [vc.repo :as repo]
            [vc.dag :as dag]
            [vc.logic :as vc-logic]
            [vc.proto :as proto]
            [vc.hub :as hub]))

(def ^:private HELP
  "ec vc — Datom-native version control for Enchant (with opt-in Git boundary)

Usage: ec vc <command> [options] [args]

Setup & Remotes (Pure Datom SHA-256 — Local Bare, Plain SSH Folder, or Hub HTTP):
  init [dir] [--bare] [--git] Initialize pure vc (--bare for SSH/hub server; --git opts into .git/)
  takeover [dir]              Take over an existing Git repo into Datom SHA-256 (.evc/)
  clone URL [dir]             Clone from local bare repo, SSH folder (user@host:/path), or hub HTTP
  remote list|add|remove      Manage named remotes (local, SSH, hub HTTP, or Git)
  fetch [remote] [--git]      Native Datom-to-Datom fetch (commits + Change IDs + proofs)
  pull [remote] [--git]       Fetch & fast-forward or 3-way structural merge into `@`
  push [remote] [bm] [--git]  Native push with automatic conflict-free merging on concurrent pushes

Everyday Workflow (JJ-style — no staging area, working copy is `@`):
  status [--json]             Show `@`, dirty files, bookmarks, and conflicts
  log [-r REVSET] [-n N]      Show commit/change graph (default: all())
  diff [REV] [--json]         Show unified diff + structural def diff (Enchant + TS/RS/PY/Go/C/Java)
  new [REVS...] [-m MSG]      Create a new working-copy change (2+ revs = 3-way merge)
  describe [-r REV] -m MSG    Set description on `@` or REV (auto-rebases descendants)
  commit -m MSG               Describe `@`, advance branch bookmark, start fresh `@`
  edit REV                    Switch `@` to edit an existing change
  squash [-r FROM] [--into]   Fold a change into its parent (auto-rebases descendants)
  abandon REV                 Abandon a change (reparenting children onto its parents)

Branching, Merging & Time Travel:
  rebase -s SRC -d DST [--dry-run]   Rebase SRC + descendants onto DST (--dry-run uses datom/with)
  merge REV                          3-way structural + Patience merge into `@`
  bookmark list|set|delete           Manage Datom bookmarks
  op log [-n N]                      Inspect Datom transaction operation log
  op restore TX                      Time-travel entire repo to any past op TX
  undo                               Undo the last operation cleanly via datom/as-of

Multi-Agent, Logic Proofs & Queries:
  workspace add ID DIR [REV]  Create an additional workspace sharing the Datom store
  workspace list              List all workspaces
  attest KIND STATUS [MSG]    Attach a proof/verification fact to `@` (or `-r REV`)
  logic verify [--json]       Prove DAG & change invariants via `logic`
  logic path DESC ANC         Find commit paths via μKanren (`logic/run`)
  logic culprits [KIND]       Find proof regressions (pass -> fail) via μKanren
  logic plan REV1 REV2 ...    Compute conflict-free parallel merge waves via `logic`
  revset EXPR                 Evaluate a JJ-style revset (`main..@`, `conflicts()`, `def(\"foo\")`)
  q '[:find ... :where ...]'  Run an arbitrary Datom Datalog query over the repo

Hosting (`evchub` & SSH Wire Protocol):
  hub serve [--root DIR] [--host HOST] [--port PORT]  Run hosted multi-repo HTTP hub
  upload-pack DIR             Native stdin/stdout pack server (called automatically over SSH)
  receive-pack DIR            Native stdin/stdout receive server (called automatically over SSH)

Opt-In Git Boundary (zero `.git/` overhead until you opt in):
  export-git [target-dir]     Export bookmarks & commits to `.git/` (for git pull/clone/fsck clients)
  sync-git                    Import any new commits/refs from `.git/` into Datom

Global Flags:
  --json                      Emit canonical JSON output for agents and scripts")

(defn- short-oid [oid]
  (if (and (string? oid) (>= (count oid) 8)) (subs oid 0 8) (str oid)))

(defn- first-line [s]
  (let [t (str/trim (or s ""))]
    (if (empty? t) "(no description)" (first (str/split t "\n")))))

(defn- parse-flag [args flag]
  (loop [xs args out [] val nil]
    (if (empty? xs)
      [val out]
      (let [x (first xs)]
        (if (and (= x flag) (seq (rest xs)))
          (recur (rest (rest xs)) out (second xs))
          (recur (rest xs) (conj out x) val))))))

(defn- has-flag? [args flag]
  [(boolean (some #(= % flag) args))
   (vec (remove #(= % flag) args))])

(defn- json-ready
  "Recursively convert Enchant data (keywords, sets, maps, vectors) into JSON-encodable values."
  [x]
  (cond
    (nil? x) nil
    (or (string? x) (number? x) (boolean? x)) x
    (keyword? x) (name x)
    (symbol? x) (str x)
    (map? x) (into {} (map (fn [[k v]] [(if (keyword? k) (name k) (str k)) (json-ready v)]) x))
    (or (vector? x) (set? x) (seq? x)) (mapv json-ready x)
    :else (str x)))

(defn- emit-json [data]
  (println (ec.data.json/encode (json-ready data))))

(defn- print-status [st]
  (println (str "Workspace: " (:workspace st)
                "  @ " (:change-id st) " " (short-oid (:commit-oid st))
                (when (seq (:bookmarks st)) (str "  [" (str/join ", " (:bookmarks st)) "]"))))
  (println (str "Description: " (first-line (:message st))))
  (when (:conflict? st)
    (println (str "CONFLICTS (" (count (:conflicts st)) "): " (str/join ", " (:conflicts st)))))
  (let [{:keys [added modified deleted]} (:changes st)]
    (if (and (empty? added) (empty? modified) (empty? deleted))
      (println "Working copy clean.")
      (do
        (doseq [p added]    (println (str "  A " p)))
        (doseq [p modified] (println (str "  M " p)))
        (doseq [p deleted]  (println (str "  D " p))))))
  (println (str "(" (:total-files st) " tracked files, " (:hashed-files st) " re-hashed)")))

(defn- print-log [entries]
  (doseq [e entries]
    (let [marker (if (:working-copy? e) "@" "○")
          bms (if (seq (:bookmarks e)) (str " [" (str/join " " (:bookmarks e)) "]") "")
          conf (if (:conflict? e) " [CONFLICT]" "")
          proofs (if (seq (:proofs e))
                   (str " {" (str/join " " (map (fn [[k st]] (str (name k) ":" (name st))) (:proofs e))) "}")
                   "")]
      (println (str marker "  " (subs (:change-id e) 0 8) " " (short-oid (:oid e)) bms conf proofs))
      (println (str "│  " (first-line (:message e)))))))

(defn- print-diff [{:keys [patches]}]
  (if (empty? patches)
    (println "(no changes)")
    (doseq [{:keys [path unified def-changes]} patches]
      (when (seq def-changes)
        (println (str "# Structural defs in " path ": "
                      (str/join ", " (map (fn [{:keys [op def]}] (str (name op) " " def)) def-changes)))))
      (print unified))))

(defn dispatch!
  "Execute an `ec vc` command vector `argv` (supports `--json` across commands)."
  [argv]
  (let [[json? raw-argv] (has-flag? (vec argv) "--json")
        cmd (first raw-argv)
        args (vec (rest raw-argv))
        cwd (or (ec.sys/cwd) ".")]
    (cond
      (or (nil? cmd) (= cmd "--help") (= cmd "-h") (= cmd "help"))
      (if json?
        (emit-json {:ok true :command "vc" :help HELP})
        (println HELP))

      (or (= cmd "init") (= cmd "takeover"))
      (let [[git? a1] (has-flag? args "--git")
            [bare? pos-args] (has-flag? a1 "--bare")
            target (or (first pos-args) cwd)
            res (repo/init! target {:git? git? :bare? bare?})]
        (try
          (if json?
            (emit-json {:ok true
                        :root (:root (:repo res))
                        :bare (boolean (:bare? res))
                        :took-over (boolean (:took-over? res))
                        :imported-commits (:imported-commits res)
                        :imported-refs (:imported-refs res)})
            (cond
              (:bare? res)
              (println (str "Initialized bare Datom-native vc repository at " (:root (:repo res))))
              (:took-over? res)
              (println (str "Took over Git repository at " (:root (:repo res))
                            " — imported " (:imported-commits res) " commit(s), "
                            (:imported-refs res) " ref(s) into Datom SHA-256 (.evc/)."))
              :else
              (println (str "Initialized pure Datom-native vc repository at " (:root (:repo res))
                            (when git? " (with opt-in .git/ bridge)")))))
          (finally (repo/close! (:repo res)))))

      (= cmd "clone")
      (let [url (or (first args) (throw (ex-info "Usage: ec vc clone URL [dir]" {})))
            raw-name (last (remove str/blank? (str/split (str/replace url ":" "/") "/")))
            default-dir (str/replace (or raw-name "repo") #"\.(evc|git)$" "")
            dest (or (second args) default-dir)
            res (repo/clone! url dest)]
        (try
          (if json?
            (emit-json {:ok true :url url :root (:root res)
                        :transport (:transport res)
                        :imported-commits (:imported-commits res)
                        :imported-proofs (:imported-proofs res)})
            (println (str "Cloned " url " into " (:root res)
                          " (" (:imported-commits res) " commit(s), "
                          (:imported-proofs res) " proof(s), transport=" (name (:transport res)) ")")))
          (finally (repo/close! (:repo res)))))

      (= cmd "upload-pack")
      (let [dir (or (first args) (throw (ex-info "Usage: ec vc upload-pack REPO_DIR" {})))]
        (proto/serve-stdio! :upload-pack dir))

      (= cmd "receive-pack")
      (let [dir (or (first args) (throw (ex-info "Usage: ec vc receive-pack REPO_DIR" {})))]
        (proto/serve-stdio! :receive-pack dir))

      (= cmd "hub")
      (let [sub (first args)
            rest-a (vec (rest args))]
        (case sub
          ("serve" nil)
          (let [[dir-d a0]  (parse-flag rest-a "--dir")
                [root-d a1] (parse-flag a0 "--root")
                [host a2]   (parse-flag a1 "--host")
                [port-s _]  (parse-flag a2 "--port")
                port (if port-s (parse-long port-s) 7890)
                h (hub/start! (or dir-d root-d cwd) {:host (or host "127.0.0.1") :port port})]
            (if json?
              (emit-json {:ok true :url (:url h) :root (:root h) :port (:port h)})
              (println (str "evchub listening on " (:url h) " (root: " (:root h) ")")))
            (loop [] (ec.system.process/sleep 60000) (recur)))
          (throw (ex-info (str "Unknown hub subcommand: " sub " (use `ec vc hub serve`)") {}))))

      :else
      (let [r (repo/open cwd)]
        (try
          (case cmd
            "status"
            (let [st (repo/status r)]
              (if json? (emit-json st) (print-status st)))

            "log"
            (let [[revset a1] (parse-flag args "-r")
                  [lim-s _a2] (parse-flag a1 "-n")
                  lim (if lim-s (parse-long lim-s) 25)
                  entries (repo/log r (or revset "all()") lim)]
              (if json? (emit-json {:entries entries}) (print-log entries)))

            "diff"
            (let [rev (or (first args) "@")
                  df (repo/diff r rev)]
              (if json? (emit-json df) (print-diff df)))

            "new"
            (let [[msg revs] (parse-flag args "-m")
                  res (repo/new! r (if (seq revs) revs ["@"]) (or msg ""))]
              (if json?
                (emit-json res)
                (println (str "Working copy now at: " (:change-id res) " " (short-oid (:commit-oid res))
                              (when (seq (:conflicts res))
                                (str " (conflicts: " (str/join ", " (:conflicts res)) ")"))))))

            "describe"
            (let [[msg a1] (parse-flag args "-m")
                  [rev _a2] (parse-flag a1 "-r")
                  res (repo/describe! r (or rev "@") (or msg ""))]
              (if json?
                (emit-json res)
                (println (str "Updated " (:change-id res) " -> " (short-oid (:new-oid res))
                              (when (pos? (:rebased res))
                                (str " (auto-rebased " (:rebased res) " descendant(s))"))))))

            "commit"
            (let [[msg _] (parse-flag args "-m")
                  res (repo/commit! r (or msg ""))]
              (if json?
                (emit-json res)
                (println (str "Committed " (:change-id res) " " (short-oid (:committed res))
                              " — working copy now at " (:next-change res)))))

            "edit"
            (let [rev (or (first args) (throw (ex-info "Usage: ec vc edit REV" {})))
                  res (repo/edit! r rev)]
              (if json?
                (emit-json res)
                (println (str "Working copy now editing " (:editing res) " " (short-oid (:oid res))))))

            "squash"
            (let [[from a1] (parse-flag args "-r")
                  [into _a2] (parse-flag a1 "--into")
                  res (repo/squash! r (or from "@") into)]
              (if json?
                (emit-json res)
                (println (str "Squashed into " (:change-id res) " " (short-oid (:new-oid res))
                              (when (pos? (:rebased res))
                                (str " (auto-rebased " (:rebased res) " descendant(s))"))))))

            "abandon"
            (let [rev (or (first args) "@")
                  res (repo/abandon! r rev)]
              (if json?
                (emit-json res)
                (println (str "Abandoned change " (:abandoned res)))))

            "rebase"
            (let [[src a1] (parse-flag args "-s")
                  [dst a2] (parse-flag a1 "-d")
                  [dry? _a3] (has-flag? a2 "--dry-run")]
              (when-not (and src dst)
                (throw (ex-info "Usage: ec vc rebase -s SRC -d DST [--dry-run]" {})))
              (let [res (repo/rebase! r src dst {:dry-run? dry?})]
                (if json?
                  (emit-json res)
                  (if dry?
                    (println (str "[dry-run via datom/with] Would rebase " (:would-rebase res)
                                  " change(s) onto " (short-oid (:dest res))
                                  " — " (if (:clean? res) "CLEAN" (str "CONFLICTS: " (str/join ", " (:conflict-paths res))))))
                    (println (str "Rebased " (:change-id res) " -> " (short-oid (:new-oid res))
                                  " (+ " (:rebased res) " descendant(s))"
                                  (when (seq (:conflict-paths res))
                                    (str " [CONFLICTS: " (str/join ", " (:conflict-paths res)) "]"))))))))

            "merge"
            (let [other (or (first args) (throw (ex-info "Usage: ec vc merge REV" {})))
                  res (repo/merge! r other)]
              (if json?
                (emit-json res)
                (println (str "Merged " other " into @ (" (short-oid (:new-oid res)) ")"
                              (when (seq (:conflict-paths res))
                                (str " [CONFLICTS: " (str/join ", " (:conflict-paths res)) "]"))))))

            "bookmark"
            (let [sub (first args) rest-a (rest args)]
              (case sub
                ("list" nil)
                (let [bms (repo/bookmarks r)]
                  (if json?
                    (emit-json {:bookmarks bms})
                    (doseq [b bms]
                      (println (str (:name b) "  " (short-oid (:oid b)) "  (" (name (:kind b)) ")")))))
                "set"
                (let [bm (first rest-a)
                      [rev _] (parse-flag (vec (rest rest-a)) "-r")
                      res (repo/bookmark-set! r bm (or rev "@"))]
                  (if json?
                    (emit-json res)
                    (println (str "Bookmark " (:bookmark res) " -> " (short-oid (:oid res))))))
                "delete"
                (let [res (repo/bookmark-delete! r (first rest-a))]
                  (if json?
                    (emit-json res)
                    (println (str "Deleted bookmark " (:deleted res)))))
                (throw (ex-info (str "Unknown bookmark subcommand: " sub) {}))))

            "op"
            (let [sub (first args) rest-a (vec (rest args))]
              (case sub
                ("log" nil)
                (let [[lim-s _] (parse-flag rest-a "-n")
                      lim (if lim-s (parse-long lim-s) 20)
                      ops (repo/op-log r lim)]
                  (if json?
                    (emit-json {:ops ops})
                    (doseq [o ops]
                      (println (str "tx:" (:tx o) "  [" (name (:kind o)) "]  " (:summary o))))))
                "restore"
                (let [tx-id (parse-long (first rest-a))
                      res (repo/op-restore! r tx-id)]
                  (if json?
                    (emit-json res)
                    (println (str "Restored repository to tx:" (:restored-to res)
                                  " (@ = " (:change-id res) " " (short-oid (:commit-oid res)) ")"))))
                (throw (ex-info (str "Unknown op subcommand: " sub) {}))))

            "undo"
            (let [res (repo/undo! r)]
              (if json?
                (emit-json res)
                (println (str "Undid last operation -> tx:" (:restored-to res)
                              " (@ = " (:change-id res) " " (short-oid (:commit-oid res)) ")"))))

            "workspace"
            (let [sub (first args) rest-a (vec (rest args))]
              (case sub
                ("list" nil)
                (let [ws (repo/workspace-list r)]
                  (if json?
                    (emit-json {:workspaces ws})
                    (doseq [w ws]
                      (println (str (:id w) "  " (:change-id w) " " (short-oid (:oid w)) "  " (:root w))))))
                "add"
                (let [[wid dir rev] rest-a
                      res (repo/workspace-add! r wid dir (or rev "@"))]
                  (if json?
                    (emit-json res)
                    (println (str "Added workspace " (:workspace res) " at " (:root res)
                                  " (@ = " (:change-id res) ")"))))
                (throw (ex-info (str "Unknown workspace subcommand: " sub) {}))))

            "attest"
            (let [[rev rest-a] (parse-flag args "-r")
                  [kind st detail] rest-a
                  res (repo/attest! r (or rev "@") (keyword kind) (keyword st) (or detail ""))]
              (if json?
                (emit-json res)
                (println (str "Attested " (name (:kind res)) "=" (name (:status res))
                              " on " (short-oid (:oid res))))))

            "logic"
            (let [sub (first args)
                  rest-a (vec (rest args))
                  database (datom/db (:conn r))]
              (case sub
                "verify"
                (let [res (vc-logic/verify-invariants database)]
                  (if json?
                    (emit-json res)
                    (doseq [{:keys [name proved? checked detail]} (:checks res)]
                      (println (str (if proved? "✓ " "✗ ") (clojure.core/name name)
                                    " (" checked " checked)"
                                    (when-not proved? (str " — " (pr-str detail)))))))
                  (when-not (:ok? res)
                    (throw (ex-info "Repository invariant violation detected" res))))

                "path"
                (let [[desc anc] rest-a
                      paths (vc-logic/find-paths database desc anc 5 (:wc-id r))]
                  (if json?
                    (emit-json {:paths paths})
                    (if (empty? paths)
                      (println "(no path found)")
                      (doseq [p paths]
                        (println (str/join " -> " (mapv short-oid p)))))))

                "culprits"
                (let [kind (keyword (or (first rest-a) "tests"))
                      hits (vc-logic/find-culprits database kind)]
                  (if json?
                    (emit-json {:kind kind :culprits hits})
                    (if (empty? hits)
                      (println (str "No regressions found for :" (name kind)))
                      (doseq [h hits]
                        (println (str "CULPRIT " (short-oid (:culprit-oid h))
                                      " (after good " (short-oid (:last-good-oid h)) "): "
                                      (first-line (:message h))))
                        (when (seq (:changed-paths h))
                          (println (str "  paths: " (str/join ", " (:changed-paths h)))))
                        (when (seq (:defs h))
                          (println (str "  defs:  " (str/join ", " (:defs h)))))))))

                "plan"
                (let [plan (vc-logic/conflict-free-plan database rest-a (:wc-id r))]
                  (if json?
                    (emit-json plan)
                    (do
                      (println (str "All clean: " (:all-clean? plan)))
                      (when (seq (:conflicting-pairs plan))
                        (println (str "Conflicting pairs: " (pr-str (:conflicting-pairs plan)))))
                      (doseq [[i w] (map-indexed vector (:parallel-waves plan))]
                        (println (str "  Wave " (inc i) ": " (str/join ", " w)))))))

                (throw (ex-info (str "Unknown logic subcommand: " sub) {}))))

            "revset"
            (let [expr (str/join " " args)
                  database (datom/db (:conn r))
                  cids (dag/topo-sort database (dag/eval-revset database expr (:wc-id r)))
                  rows (mapv (fn [cid]
                               {:oid (datom.db/attr-value database cid :commit/oid)
                                :message (first-line (datom.db/attr-value database cid :commit/message))})
                             cids)]
              (if json?
                (emit-json {:expr expr :commits rows})
                (doseq [{:keys [oid message]} rows]
                  (println (str (short-oid oid) "  " message)))))

            "q"
            (let [qstr (str/join " " args)
                  res (dag/run-datalog (datom/db (:conn r)) qstr)]
              (if json? (emit-json {:results res}) (prn res)))

            "remote"
            (let [sub (first args) rest-a (vec (rest args))]
              (case sub
                ("list" nil)
                (let [rs (repo/remotes r)]
                  (if json?
                    (emit-json {:remotes rs})
                    (if (empty? rs)
                      (println "(no remotes configured)")
                      (doseq [{:keys [name url kind]} rs]
                        (println (str name "  " url "  (" (clojure.core/name kind) ")"))))))
                "add"
                (let [[nm url] rest-a
                      _ (when-not (and nm url) (throw (ex-info "Usage: ec vc remote add NAME URL" {})))
                      res (repo/remote-add! r nm url)]
                  (if json?
                    (emit-json res)
                    (println (str "Added remote " (:name res) " -> " (:url res) " (" (name (:transport res)) ")"))))
                "remove"
                (let [nm (or (first rest-a) (throw (ex-info "Usage: ec vc remote remove NAME" {})))
                      res (repo/remote-remove! r nm)]
                  (if json?
                    (emit-json res)
                    (println (str "Removed remote " nm))))
                (throw (ex-info (str "Unknown remote subcommand: " sub) {}))))

            "export-git"
            (let [target (first args)
                  res (if target (repo/export-git! r target) (repo/export-git! r))]
              (if json?
                (emit-json res)
                (println (str "Exported " (:exported-commits res) " commit(s), "
                              (:exported-refs res) " ref(s) to Git boundary."))))

            "sync-git"
            (let [res (repo/sync-git! r)]
              (if json?
                (emit-json res)
                (println (str "Synced from Git — imported " (:imported-commits res) " commit(s), "
                              (:imported-refs res) " ref(s)."))))

            "fetch"
            (let [[git? clean-args] (has-flag? args "--git")
                  res (repo/fetch! r clean-args {:git? git?})]
              (if (:ok res)
                (if json?
                  (emit-json res)
                  (println (str "Fetched — imported " (:imported-commits res) " commit(s), "
                                (or (:imported-proofs res) 0) " proof(s), "
                                (:imported-refs res) " ref(s).")))
                (throw (ex-info (str "fetch failed: " (:stderr res)) res))))

            "pull"
            (let [[git? clean-args] (has-flag? args "--git")
                  res (repo/pull! r clean-args {:git? git?})]
              (if (:ok res)
                (if json?
                  (emit-json res)
                  (println (str "Pulled (" (name (or (:action res) :fetched)) ") — imported "
                                (:imported-commits res) " commit(s), "
                                (or (:imported-proofs res) 0) " proof(s).")))
                (throw (ex-info (str "pull failed: " (:stderr res)) res))))

            "push"
            (let [[git? clean-args] (has-flag? args "--git")
                  res (repo/push! r clean-args {:git? git?})]
              (if (:ok res)
                (if json?
                  (emit-json res)
                  (if (:results res)
                    (doseq [[rname {:keys [status oid]}] (seq (:results res))]
                      (println (str "Pushed " rname " -> " (short-oid oid) " [" (name status) "]")))
                    (println (str "Pushed cleanly." (when-not (str/blank? (:stderr res)) (str "\n" (:stderr res)))))))
                (throw (ex-info (str "push failed: " (or (:stderr res) (pr-str (:results res)))) res))))

            (throw (ex-info (str "Unknown vc command: " cmd " (run `ec vc --help`)") {:cmd cmd})))
          (finally
            (repo/close! r)))))))

(defn main []
  (let [argv (vec (ec.sys/argv))
        json? (boolean (some #(= % "--json") argv))]
    (try
      (dispatch! argv)
      (catch e
        (let [msg (if (map? e) (or (:message e) (pr-str e)) (str e))]
          (if json?
            (emit-json {:ok false :error msg})
            (println (str "ec vc error: " msg))))
        (ec.sys/exit 1)))))
