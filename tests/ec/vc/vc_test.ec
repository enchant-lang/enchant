(ns vc.vc-test
  (:require [clojure.test :refer [deftest is run-ns-report]]
            [clojure.string :as str]
            [datom :as d]
            [vc.internal.sha1 :as sha1]
            [vc.store :as store]
            [vc.internal.git.refs :as refs]
            [vc.dag :as dag]
            [datom.db :as db]
            [vc.merge :as m]
            [vc.repo :as repo]
            [vc.logic :as evc-logic]
            [vc.system :as sys]
            [vc.push :as push]
            [vc]
            [rig]))

(defn- tmp-dir [prefix]
  (let [p (str (ec.sys/tmp-dir) "/evc-" prefix "-" (ec.sys/pid) "-" (ec.sys/unique-id))]
    (ec.io.files/mkdir-p p)
    p))

(def ^:private CLEAN-GIT-PREFIX
  ["-u" "GIT_DIR" "-u" "GIT_WORK_TREE" "-u" "GIT_INDEX_FILE"
   "-u" "GIT_COMMON_DIR" "-u" "GIT_OBJECT_DIRECTORY" "-u" "GIT_ALTERNATE_OBJECT_DIRECTORIES"
   "git"])

(defn- git! [dir & args]
  (let [[out code] (ec.sys/cmd "env" (into (into CLEAN-GIT-PREFIX ["-C" dir]) args) {})]
    (when-not (zero? code)
      (throw (ex-info (str "git failed: " (str/join " " args) "\n" out) {:exit code :out out})))
    (str/trim (or out ""))))

;; ── 1. SHA-1 & Packfile v2 + OFS_DELTA compatibility ────────────────────────

(deftest sha1-matches-fips-and-git-hash-object
  (is (= "da39a3ee5e6b4b0d3255bfef95601890afd80709" (sha1/sha1-hex "")))
  (is (= "a9993e364706816aba3e25717850c26c9cd0d89d" (sha1/sha1-hex "abc")))
  (is (= "ce013625030ba8dba906f756967f9e9ca394464a" (sha1/git-oid "blob" "hello\n"))))

(deftest packfile-v2-delta-and-git-takeover
  (let [dir (tmp-dir "takeover")]
    (try
      ;; Create a real Git repo with multiple commits, branches, tags, AND run `git gc`
      ;; so all objects move into packfiles + packed-refs!
      (git! dir "init" "-b" "main")
      (git! dir "config" "user.name" "Ada")
      (git! dir "config" "user.email" "ada@example.com")
      (ec.io.files/write (str dir "/hello.ec") "(ns hello)\n(defn greet [] \"hi\")\n")
      (git! dir "add" "hello.ec")
      (git! dir "commit" "-m" "initial commit")
      (git! dir "tag" "v0.1")
      (ec.io.files/write (str dir "/hello.ec") "(ns hello)\n(defn greet [] \"hello world\")\n(defn bye [] \"bye\")\n")
      (git! dir "add" "hello.ec")
      (git! dir "commit" "-m" "expand hello")
      (git! dir "checkout" "-b" "side" "HEAD~1")
      (ec.io.files/write (str dir "/side.txt") "from side branch\n")
      (git! dir "add" "side.txt")
      (git! dir "commit" "-m" "side work")
      (git! dir "checkout" "main")
      (git! dir "gc" "--aggressive" "--prune=now")
      (let [main-oid (git! dir "rev-parse" "main")
            side-oid (git! dir "rev-parse" "side")
            ;; Take over the packed Git repository with evc!
            res (repo/init! dir)
            r (:repo res)]
        (try
          (is (:took-over? res))
          (is (= 3 (:imported-commits res)))
          (is (>= (:imported-refs res) 3))
          ;; Verify evc ingested packed blobs, trees, and commits into native SHA-256 store
          ;; and can resolve original Git SHA-1 hashes seamlessly!
          (let [database (d/db (:conn r))
                c-main-eid (dag/resolve-single database main-oid)
                c-side-eid (dag/resolve-single database side-oid)
                c-main (store/read-commit (:store r) (db/attr-value database c-main-eid :commit/oid))
                c-side (store/read-commit (:store r) (db/attr-value database c-side-eid :commit/oid))]
            (is (= 64 (count (:oid c-main))))
            (is (= "expand hello" (str/trim (:message c-main))))
            (is (= "side work" (str/trim (:message c-side)))))
          ;; Verify bookmarks & tags imported cleanly (native SHA-256 OIDs + Git SHA-1 mapping!)
          (let [database (d/db (:conn r))
                bms (into {} (map (fn [b] [(:name b) (:oid b)]) (repo/bookmarks r)))
                main-cid (dag/resolve-single database "main")
                side-cid (dag/resolve-single database "side")
                tag-cid  (dag/resolve-single database "v0.1")]
            (is (= 64 (count (get bms "main"))))
            (is (= main-oid (db/attr-value database main-cid :commit/git-oid)))
            (is (= side-oid (db/attr-value database side-cid :commit/git-oid)))
            (is (= (git! dir "rev-parse" "v0.1") (db/attr-value database tag-cid :commit/git-oid))))
          ;; Make a new commit via evc (pure Datom SHA-256 — zero .git/ I/O on commit!),
          ;; then opt in via `export-git!` and prove `git fsck --full` & `git rev-parse` accept it!
          (ec.io.files/write (str dir "/evc_added.txt") "written via evc\n")
          (let [cm (repo/commit! r "commit from evc")
                _ (is (= 64 (count (:committed cm))))
                exp (repo/export-git! r)
                exported-main (get (:refs exp) "refs/heads/main")]
            (is (= 1 (:exported-commits exp)))
            (is (= 40 (count exported-main)))
            ;; Git sees the exported commit on main & passes full integrity check!
            (is (= exported-main (git! dir "rev-parse" "main")))
            (git! dir "fsck" "--full"))
          ;; Make an external `git commit` outside evc, reopen with opt-in `sync-git!`, verify import!
          (repo/close! r)
          (ec.io.files/write (str dir "/external.txt") "from raw git\n")
          (git! dir "add" "external.txt")
          (git! dir "commit" "-m" "external git commit")
          (let [ext-oid (git! dir "rev-parse" "main")
                r2 (repo/open dir)]
            (try
              (let [sr (repo/sync-git! r2)
                    db2 (d/db (:conn r2))
                    main-cid2 (dag/resolve-single db2 "main")]
                (is (= 1 (:imported-commits sr)))
                (is (= ext-oid (db/attr-value db2 main-cid2 :commit/git-oid))))
              (finally (repo/close! r2))))
          (finally (try (repo/close! r) (catch _ nil)))))
      (finally (ec.io.files/rm-rf dir)))))

(deftest pure-evc-no-git-dir-and-opt-in-export-git-clone
  (let [dir (tmp-dir "pure-evc")
        clone-dir (tmp-dir "git-client")]
    (try
      ;; Default `evc init` creates pure Datom SHA-256 `.evc/` with ZERO `.git/`!
      (let [r (:repo (repo/init! dir))]
        (try
          (is (ec.io.files/dir? (str dir "/.evc")))
          (is (not (ec.io.files/dir? (str dir "/.git"))))
          (ec.io.files/write (str dir "/hello.ec") "(ns hello)\n(defn hi [] :world)\n")
          (let [c1 (repo/commit! r "initial pure evc commit")]
            (is (= 64 (count (:committed c1)))))
          (ec.io.files/write (str dir "/readme.md") "# Pure EVC\n")
          (repo/commit! r "add readme")
          ;; Still ZERO `.git/` directory after everyday commits!
          (is (not (ec.io.files/dir? (str dir "/.git"))))
          ;; Now opt in to Git boundary export so standard `git clone` / `git pull` clients work!
          (let [exp (repo/export-git! r)]
            (is (= 2 (:exported-commits exp)))
            (is (= 1 (:exported-refs exp)))
            (is (ec.io.files/dir? (str dir "/.git")))
            (git! dir "fsck" "--full")
            ;; A real Git client clones cleanly from the exported repo!
            (ec.io.files/rm-rf clone-dir)
            (let [[out code] (ec.sys/cmd "env" (into CLEAN-GIT-PREFIX ["clone" dir clone-dir]) {})]
              (is (zero? code) out)
              (is (= "# Pure EVC\n" (ec.data.bytes/to-string (ec.io.files/read (str clone-dir "/readme.md")))))
              (is (= "add readme" (git! clone-dir "log" "-1" "--format=%s")))
              (is (= "2" (git! clone-dir "rev-list" "--count" "HEAD")))))
          (finally (repo/close! r))))
      (finally
        (ec.io.files/rm-rf dir)
        (ec.io.files/rm-rf clone-dir)))))

;; ── 2. Stat-cached O(dirty) working-copy snapshotting ───────────────────────

(deftest stat-cache-skips-hashing-clean-files
  (let [dir (tmp-dir "statcache")]
    (try
      (ec.io.files/write (str dir "/a.txt") "alpha\n")
      (ec.io.files/write (str dir "/b.txt") "beta\n")
      (ec.io.files/write (str dir "/c.txt") "gamma\n")
      (let [r (:repo (repo/init! dir))]
        (try
          ;; Wait past the creation second (Git racy-git soundness window)
          (ec.system.process/sleep 1050)
          ;; Clean status hashes ZERO files!
          (let [st1 (repo/status r)]
            (is (= 3 (:total-files st1)))
            (is (= 0 (:hashed-files st1))))
          ;; Modifying 1 file re-hashes ONLY that 1 file!
          (ec.io.files/write (str dir "/b.txt") "beta updated!\n")
          (let [st2 (repo/status r)]
            (is (= 1 (:hashed-files st2))))
          ;; Wait past modification second -> subsequent status hashes 0 files again!
          (ec.system.process/sleep 1050)
          (let [st3 (repo/status r)]
            (is (= 0 (:hashed-files st3))))
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

;; ── 3. Mergiraf-style structural S-expression 3-way merge (ZERO conflicts!) ─

(deftest structural-sexp-merge-eliminates-sibling-conflicts
  (let [base   "(ns demo)\n\n(defn a [] 1)\n\n(defn b [] 2)\n"
        ours   "(ns demo)\n\n(defn a [] 10)\n\n(defn b [] 2)\n\n(defn c [] 3)\n"
        theirs "(ns demo)\n\n(defn a [] 1)\n\n(defn b [] 20)\n\n(defn d [] 4)\n"
        res (m/merge-sexp-text base ours theirs)]
    (is (:ok? res))
    (is (zero? (:conflicts res)))
    (is (str/includes? (:text res) "(defn a [] 10)"))
    (is (str/includes? (:text res) "(defn b [] 20)"))
    (is (str/includes? (:text res) "(defn c [] 3)"))
    (is (str/includes? (:text res) "(defn d [] 4)")))
  ;; Algebraic conflict cancellation (A - B + B == A)
  (let [alg (m/simplify-merge {:adds ["v1" "v2"] :removes ["v2"]})]
    (is (:resolved? alg))
    (is (= "v1" (:value alg)))))

;; ── 4. Non-blocking rebase, dry-run via datom/with, auto-rebase, undo! ──────

(deftest rebase-dry-run-algebraic-conflicts-and-datom-undo
  (let [dir (tmp-dir "rebase")]
    (try
      (let [r (:repo (repo/init! dir))]
        (try
          ;; Base commit on main
          (ec.io.files/write (str dir "/app.ec") "(ns app)\n\n(defn a [] 1)\n\n(defn b [] 2)\n")
          (ec.io.files/write (str dir "/notes.txt") "line 1\nshared line\nline 3\n")
          (repo/commit! r "base")
          (repo/bookmark-set! r "main" "@-")

          ;; Main branch changes `defn a`, adds `defn from-main`, and edits `shared line`
          (ec.io.files/write (str dir "/app.ec") "(ns app)\n\n(defn a [] 100)\n\n(defn b [] 2)\n\n(defn from-main [] :m)\n")
          (ec.io.files/write (str dir "/notes.txt") "line 1\nmain version\nline 3\n")
          (repo/commit! r "main change")
          (repo/bookmark-set! r "main" "@-")

          ;; Feature branch off base: edits `defn b`, adds `defn from-feat`, edits `shared line` differently
          (repo/new! r ["main-"] "")
          (ec.io.files/write (str dir "/app.ec") "(ns app)\n\n(defn a [] 1)\n\n(defn b [] 200)\n\n(defn from-feat [] :f)\n")
          (ec.io.files/write (str dir "/notes.txt") "line 1\nfeat version\nline 3\n")
          (repo/describe! r "@" "feat work")
          (repo/bookmark-set! r "feat" "@")

          ;; Speculative dry-run rebase via `datom/with` — ZERO mutation!
          (let [dry (repo/rebase! r "feat" "main" {:dry-run? true})]
            (is (:dry-run? dry))
            (is (not (:clean? dry)))
            ;; app.ec merges CLEANLY via structural merge; ONLY notes.txt conflicts!
            (is (= ["notes.txt"] (:conflict-paths dry))))

          ;; Real rebase NEVER aborts: app.ec merges cleanly, notes.txt records algebraic conflict!
          (let [rb (repo/rebase! r "feat" "main")]
            (is (= ["notes.txt"] (:conflict-paths rb)))
            (let [st (repo/status r)
                  app-txt (ec.data.bytes/to-string (ec.io.files/read (str dir "/app.ec")))
                  notes-txt (ec.data.bytes/to-string (ec.io.files/read (str dir "/notes.txt")))]
              (is (:conflict? st))
              (is (= ["notes.txt"] (:conflicts st)))
              ;; Structural merge kept BOTH main and feat definitions in app.ec!
              (is (str/includes? app-txt "(defn a [] 100)"))
              (is (str/includes? app-txt "(defn b [] 200)"))
              (is (str/includes? app-txt "(defn from-main [] :m)"))
              (is (str/includes? app-txt "(defn from-feat [] :f)"))
              ;; Algebraic conflict markers written cleanly to notes.txt
              (is (str/includes? notes-txt "<<<<<<< Conflict"))))

          ;; Resolve notes.txt -> conflict clears automatically on next status!
          (ec.io.files/write (str dir "/notes.txt") "line 1\nresolved version\nline 3\n")
          (let [st-res (repo/status r)]
            (is (not (:conflict? st-res))))

          ;; Undo restores the conflicted rebase state via Datom `as-of`!
          (let [ops-before (repo/op-log r 20)]
            (is (>= (count ops-before) 4)))
          (repo/undo! r)
          (let [notes-after-undo (ec.data.bytes/to-string (ec.io.files/read (str dir "/notes.txt")))]
            (is (str/includes? notes-after-undo "feat version")))
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

;; ── 5. Multi-agent workspaces, proofs, Datalog & revsets ────────────────────

(deftest multi-workspace-attestations-revsets-and-datalog
  (let [dir (tmp-dir "multiws")
        ws2 (tmp-dir "agent2")]
    (try
      (let [r (:repo (repo/init! dir))]
        (try
          (ec.io.files/write (str dir "/core.ec") "(ns core)\n(defn engine [x] (inc x))\n")
          (repo/commit! r "add core engine")
          (repo/bookmark-set! r "main" "@-")
          ;; Attach verification proof to main!
          (repo/attest! r "main" :tests :pass "256/256 passed")
          ;; Add second independent agent workspace sharing Datom + .git
          (let [w (repo/workspace-add! r "agent-2" ws2 "main")]
            (is (= "agent-2" (:workspace w)))
            (is (ec.io.files/file? (str ws2 "/core.ec")))
            (is (= 2 (count (repo/workspace-list r)))))
          ;; Test JJ revsets: def("core/engine") & proof("pass")
          (let [database (d/db (:conn r))
                by-def (dag/eval-revset database "def(\"core/engine\")")
                by-proof (dag/eval-revset database "proof(\"pass\")")
                by-file (dag/eval-revset database "file(\"core.ec\")")]
            (is (pos? (count by-def)))
            (is (= 1 (count by-proof)))
            (is (pos? (count by-file)))
            ;; Raw Datom Datalog query joining proofs + commits!
            (let [rows (dag/run-datalog database
                         '[:find ?msg ?detail
                           :where [?p :proof/kind :tests]
                                  [?p :proof/status :pass]
                                  [?p :proof/detail ?detail]
                                  [?p :proof/commit ?c]
                                  [?c :commit/message ?msg]])]
              (is (= [["add core engine" "256/256 passed"]] (vec rows)))))
          (finally (repo/close! r))))
      (finally
        (ec.io.files/rm-rf dir)
        (ec.io.files/rm-rf ws2)))))

;; ── 6. Relational `logic` (μKanren culprits, paths, merge waves & proofs) ───

(deftest logic-invariants-paths-culprits-and-conflict-free-waves
  (let [dir (tmp-dir "logic")]
    (try
      (let [r (:repo (repo/init! dir))]
        (try
          ;; Commit 1 (base, passing tests)
          (ec.io.files/write (str dir "/math.ec") "(ns math)\n(defn add [a b] (+ a b))\n(defn mul [a b] (* a b))\n")
          (repo/commit! r "base math")
          (repo/bookmark-set! r "c1" "@-")
          (repo/attest! r "c1" :tests :pass "all pass")

          ;; Commit 2 (introduces bug -> failing tests)
          (ec.io.files/write (str dir "/math.ec") "(ns math)\n(defn add [a b] (- a b))\n(defn mul [a b] (* a b))\n")
          (repo/commit! r "break add")
          (repo/bookmark-set! r "c2" "@-")
          (repo/attest! r "c2" :tests :fail "add failed")

          ;; Commit 3 (unrelated doc edit, still failing tests)
          (ec.io.files/write (str dir "/README.txt") "docs\n")
          (repo/commit! r "add readme")
          (repo/bookmark-set! r "c3" "@-")
          (repo/attest! r "c3" :tests :fail "still failing")

          ;; Parallel agent branches off c1:
          ;; agent-a edits math/add, agent-b edits math/mul (disjoint def in same .ec file!),
          ;; agent-c also edits math/add (conflicts with agent-a!)
          (repo/new! r ["c1"] "")
          (ec.io.files/write (str dir "/math.ec") "(ns math)\n(defn add [a b] (+ a b 0))\n(defn mul [a b] (* a b))\n")
          (repo/describe! r "@" "agent-a")
          (repo/bookmark-set! r "agent-a" "@")

          (repo/new! r ["c1"] "")
          (ec.io.files/write (str dir "/math.ec") "(ns math)\n(defn add [a b] (+ a b))\n(defn mul [a b] (* b a))\n")
          (repo/describe! r "@" "agent-b")
          (repo/bookmark-set! r "agent-b" "@")

          (repo/new! r ["c1"] "")
          (ec.io.files/write (str dir "/other.ec") "(ns other)\n(defn ping [] :pong)\n")
          (repo/describe! r "@" "agent-c")
          (repo/bookmark-set! r "agent-c" "@")

          (let [database (d/db (:conn r))]
            ;; 1. Formal invariants proved via `logic/forall` + `logic/prove`
            (let [inv (evc-logic/verify-invariants database)]
              (is (:ok? inv))
              (is (every? :proved? (:checks inv))))

            ;; 2. Bidirectional μKanren commit path search (c3 -> c2 -> c1)
            (let [paths (evc-logic/find-paths database "c3" "c1")]
              (is (= 1 (count paths)))
              (is (= 3 (count (first paths)))))

            ;; 3. Relational culprit / bisect finder pinpoints c2 (not c3!)
            (let [culprits (evc-logic/find-culprits database :tests)]
              (is (= 1 (count culprits)))
              (is (= "break add" (str/trim (:message (first culprits))))))

            ;; 4. Relational conflict-free merge planner separates overlapping changes from disjoint ones
            (let [plan (evc-logic/conflict-free-plan database ["agent-a" "agent-c"])]
              (is (:all-clean? plan))
              (is (= 1 (count (:parallel-waves plan)))))
            (let [plan2 (evc-logic/conflict-free-plan database ["agent-a" "agent-b"])]
              ;; Both touch math.ec, planner checks structural defs & groups cleanly
              (is (vector? (:parallel-waves plan2)))))
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

;; ── 7. Rig-supervised live system (`:git-store` -> `:datom-repo` -> `:watcher`)

(defn start-audit-hook [_cfg inputs]
  {:repo (:datom-repo inputs) :pings (atom 0)})

(defn handle-audit-hook [st msg]
  (case msg
    :ping (let [n (swap! (:pings st) inc)
                inv (rig/ask (:repo st) [:invariants])]
            {:pings n :invariants-ok? (:ok? inv)})
    :count @(:pings st)))

(deftest rig-supervised-evc-system-and-dynamic-extension
  (let [dir (tmp-dir "rigsys")]
    (try
      (ec.io.files/write (str dir "/init.ec") "(ns init)\n(defn start [] :ok)\n")
      (let [s (sys/start! dir {:init? true :watch? true})]
        (try
          (let [st (sys/status s)]
            (is (= :up (:object-store st)))
            (is (= :up (:datom-repo st)))
            (is (= :up (:watcher st))))
          ;; Talk to supervised `:datom-repo` via `rig/ask`
          (let [rs (sys/ask-repo s [:status])]
            (is (= 1 (:total-files rs))))
          (sys/ask-repo s [:commit! "committed via Rig RPC"])
          ;; Verify formal invariants through Rig RPC
          (let [inv (sys/ask-repo s [:invariants])]
            (is (:ok? inv)))
          ;; Watcher tracks directory cleanly
          (is (>= (sys/ask-watcher s [:dirs]) 1))
          ;; Dynamically extend the running Rig system with a new component — ZERO restart!
          (let [s2 (sys/extend! s {:audit {:kind :value
                                           :needs [:datom-repo]
                                           :start 'vc.vc-test/start-audit-hook
                                           :handle 'vc.vc-test/handle-audit-hook}})]
            (is (= :up (:audit (sys/status s2))))
            (let [resp (rig/ask (rig/address (:rig s2) :audit) :ping)]
              (is (= 1 (:pings resp)))
              (is (:invariants-ok? resp))))
          (finally (sys/stop! s))))
      (finally (ec.io.files/rm-rf dir)))))

;; ── 8. Public `vc` Facade & `ec vc --json` CLI Roundtrip ────────────────────

(deftest vc-public-facade-and-cli-json
  (let [dir (tmp-dir "facade")
        cli-dir (tmp-dir "cli")]
    (try
      ;; 1. Curated public `vc` facade
      (let [r (:repo (vc/init! dir))]
        (try
          (ec.io.files/write (str dir "/hello.ec") "(ns hello)\n(defn hi [] :ok)\n")
          (let [st (vc/status r)]
            (is (some? (:change-id st)))
            (is (not (ec.io.files/dir? (str dir "/.git")))))
          (let [cm (vc/commit! r "initial via facade")]
            (is (some? (:committed cm))))
          (let [entries (vc/log r "all()" 5)]
            (is (>= (count entries) 2)))
          (let [inv (vc/verify-invariants (d/db (:conn r)))]
            (is (:ok? inv)))
          (finally (vc/close! r))))
      ;; 2. End-to-end `ec vc ... --json` subprocess roundtrip
      (let [ec-bin (str (ec.sys/cwd) "/bin/ec")
            run-vc (fn [& args]
                     (let [[out code] (ec.sys/cmd ec-bin (into ["vc"] args) {:cd cli-dir})]
                       (is (zero? code) (str "ec vc failed: " (pr-str args) "\n" out))
                       (ec.data.json/decode out)))]
        (let [init-res (run-vc "init" "--json")]
          (is (true? (get init-res "ok")))
          (is (false? (get init-res "bare"))))
        (ec.io.files/write (str cli-dir "/app.ec") "(ns app)\n(defn v [] 1)\n")
        (let [st-res (run-vc "status" "--json")]
          (is (string? (get st-res "change-id"))))
        (let [cm-res (run-vc "commit" "-m" "cli commit" "--json")]
          (is (string? (get cm-res "committed"))))
        (let [log-res (run-vc "log" "--json")]
          (is (>= (count (get log-res "entries")) 2)))
        (let [inv-res (run-vc "logic" "verify" "--json")]
          (is (true? (get inv-res "ok?"))))
        (let [undo-res (run-vc "undo" "--json")]
          (is (some? (get undo-res "restored-to")))))
      (finally
        (ec.io.files/rm-rf dir)
        (ec.io.files/rm-rf cli-dir)))))

;; ── 9. Incremental O(depth) patch-tree! & Concurrent Group-Commit Push Wave ─

(deftest patch-tree-matches-build-tree-and-concurrent-push-wave
  (let [dir (tmp-dir "pushwave")]
    (try
      (let [s (sys/start! dir {:init? true :watch? true})]
        (try
          ;; Seed initial files & commit onto main
          (ec.io.files/mkdir-p (str dir "/pkg_a"))
          (ec.io.files/mkdir-p (str dir "/pkg_b"))
          (ec.io.files/write (str dir "/pkg_a/shared.ec") "(ns shared)\n\n(defn f0 [] 0)\n")
          (ec.io.files/write (str dir "/pkg_b/keep.txt") "keep\n")
          (sys/ask-repo s [:commit! "base"])
          (sys/ask-repo s [:bookmark-set! "main" "@-"])
          ;; Warm O(1) inotify :status-fast path
          (let [st1 (sys/ask-watcher s [:status-fast])
                st2 (sys/ask-watcher s [:status-fast])]
            (is (= (:commit-oid st1) (:commit-oid st2))))
          ;; Submit 20 simultaneous pushes onto `main`:
          ;;  - 18 disjoint files across subdirs
          ;;  - 2 simultaneous pushes editing the SAME `pkg_a/shared.ec` adding sibling defns!
          ;;  - 1 genuinely conflicting push on `pkg_b/keep.txt` colliding with an earlier push
          (let [pushes (vec (concat
                              (for [i (range 18)]
                                {:id (str "bot-" i)
                                 :updates {(str "workers/w" i ".txt") {:mode "100644" :content (str "from bot " i "\n")}}
                                 :message (str "bot " i " update")})
                              [{:id "sexp-1"
                                :updates {"pkg_a/shared.ec" {:mode "100644" :content "(ns shared)\n\n(defn f0 [] 0)\n\n(defn f1 [] 1)\n"}}
                                :message "add f1"}
                               {:id "sexp-2"
                                :updates {"pkg_a/shared.ec" {:mode "100644" :content "(ns shared)\n\n(defn f0 [] 0)\n\n(defn f2 [] 2)\n"}}
                                :message "add f2"}
                               {:id "clash-1"
                                :updates {"pkg_b/keep.txt" {:mode "100644" :content "version X\n"}}
                                :message "edit keep X"}
                               {:id "clash-2"
                                :updates {"pkg_b/keep.txt" {:mode "100644" :content "version Y\n"}}
                                :message "edit keep Y"}]))
                res (sys/ask-repo s [:push-wave! "main" pushes])]
            ;; 21 out of 22 simultaneous pushes accepted in ONE atomic group-commit!
            (is (= 21 (count (:accepted res))))
            ;; Only the 1 true conflicting push rejected (without blocking the other 21!)
            (is (= 1 (count (:rejected res))))
            (is (= "clash-2" (:id (first (:rejected res)))))
            ;; Both sibling .ec functions auto-merged cleanly!
            (is (= 1 (:auto-merged res)))
            ;; Opt-in export to Git boundary & verify `git fsck --full` + `git show`!
            (sys/ask-repo s [:export-git!])
            (git! dir "fsck" "--full")
            ;; Verify both f1 and f2 are in main's `pkg_a/shared.ec`!
            (let [shown (git! dir "show" "main:pkg_a/shared.ec")]
              (is (str/includes? shown "(defn f1 [] 1)"))
              (is (str/includes? shown "(defn f2 [] 2)"))))
          (finally (sys/stop! s))))
      (finally (ec.io.files/rm-rf dir)))))

(let [r (run-ns-report 'vc.vc-test)]
  (assert (pos? (:total r)))
  (when (seq (:failed r))
    (throw (ex-info "evc test suite failed" r))))
