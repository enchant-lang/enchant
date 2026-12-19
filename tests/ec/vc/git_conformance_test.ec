(ns vc.git-conformance-test
  "Git conformance test suite adapted from Git's official `t/` suite:
   t0008 (.gitignore), t1000 (canonical tree sorting), t1006 (modes/symlinks/binary),
   t3400 (multi-commit rebase), t5300 (packfile v2 chained deltas + peeled tags),
   and t6400/t6423 (3-way merge edge cases) — cross-checked with `git fsck --full`."
  (:require [clojure.test :refer [deftest is run-ns-report]]
            [clojure.string :as str]
            [datom :as d]
            [datom.db :as db]
            [vc.internal.sha1 :as sha1]
            [vc.store :as store]
            [vc.internal.git.objects :as git-obj]
            [vc.internal.git.refs :as refs]
            [vc.dag :as dag]
            [vc.worktree :as wt]
            [vc.repo :as repo]))

(defn- tmp-dir [prefix]
  (let [p (str (ec.sys/tmp-dir) "/evc-gitc-" prefix "-" (ec.sys/pid) "-" (ec.sys/unique-id))]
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

;; ── t1000: Git's infamous canonical tree sort order (`a-b` < `a.c` < `a/` < `a0`)

(deftest t1000-canonical-tree-sort-matches-git-bit-for-bit
  (let [dir (tmp-dir "t1000")]
    (try
      (git! dir "init" "-b" "main")
      (git! dir "config" "user.name" "GitTest")
      (git! dir "config" "user.email" "t@git")
      ;; Classic Git tree sort trap: directory `a` sorts as `"a/"` (ASCII 47),
      ;; which MUST come AFTER `"a-b"` (45) and `"a.c"` (46) and BEFORE `"a0"` (48) and `"a_z"` (95)!
      (ec.io.files/mkdir-p (str dir "/a"))
      (ec.io.files/write (str dir "/a/inside.txt") "in dir a\n")
      (ec.io.files/write (str dir "/a-b") "dash\n")
      (ec.io.files/write (str dir "/a.c") "dot\n")
      (ec.io.files/write (str dir "/a0") "zero\n")
      (ec.io.files/write (str dir "/a_z") "under\n")
      (git! dir "add" ".")
      (let [expected-tree (git! dir "write-tree")
            r (:repo (repo/init! dir))]
        (try
          (repo/commit! r "canonical tree sort")
          ;; Export through the Git boundary bridge and verify bit-exact Git tree SHA-1!
          (let [exp (repo/export-git! r)
                main-git-oid (get (:refs exp) "refs/heads/main")
                gstore (git-obj/open-store (str dir "/.git"))
                gc (git-obj/read-commit gstore main-git-oid)]
            (is (= expected-tree (:tree gc)))
            (git! dir "fsck" "--full"))
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

;; ── t1006: Empty files, executable bits, symlinks, NUL binary blobs, deep dirs

(deftest t1006-modes-symlinks-binary-empty-and-deep-dirs
  (let [dir (tmp-dir "t1006")]
    (try
      (git! dir "init" "-b" "main")
      (git! dir "config" "user.name" "GitTest")
      (git! dir "config" "user.email" "t@git")
      ;; Empty file (canonical Git empty blob SHA-1)
      (ec.io.files/write (str dir "/empty.txt") "")
      ;; Executable script (100755)
      (ec.io.files/write (str dir "/run.sh") "#!/bin/sh\necho ok\n")
      (ec.io.files/chmod (str dir "/run.sh") 493)
      ;; Symlink (120000)
      (ec.io.files/symlink "empty.txt" (str dir "/link-to-empty"))
      ;; Binary file containing NUL (0x00) and high bytes (0xFF, 0x80)
      (let [bin-bytes (ec.data.bytes/from-iolist [0 1 2 255 128 0 65 66 67 0 254])]
        (ec.io.files/write (str dir "/data.bin") bin-bytes))
      ;; 6-level deeply nested directory
      (ec.io.files/mkdir-p (str dir "/d1/d2/d3/d4/d5/d6"))
      (ec.io.files/write (str dir "/d1/d2/d3/d4/d5/d6/leaf.txt") "deep\n")
      (git! dir "add" ".")
      (let [expected-tree (git! dir "write-tree")
            r (:repo (repo/init! dir))]
        (try
          (let [st (repo/status r)
                c (store/read-commit (:store r) (:commit-oid st))
                files (store/walk-tree (:store r) (:tree c))]
            (is (= "100755" (:mode (get files "run.sh"))))
            (is (= "120000" (:mode (get files "link-to-empty"))))
            (is (= "100644" (:mode (get files "data.bin"))))
            ;; Verify binary bytes round-trip identically in native SHA-256 store
            (let [raw (store/read-blob (:store r) (:oid (get files "data.bin")))]
              (is (= 11 (ec.data.bytes/size raw)))
              (is (= 0 (ec.data.bytes/at raw 0)))
              (is (= 255 (ec.data.bytes/at raw 3)))
              (is (= 254 (ec.data.bytes/at raw 10))))
            (repo/commit! r "modes binary symlinks")
            ;; Export via Git boundary bridge and verify bit-exact Git SHA-1 tree & empty blob!
            (let [exp (repo/export-git! r)
                  main-git-oid (get (:refs exp) "refs/heads/main")
                  gstore (git-obj/open-store (str dir "/.git"))
                  gc (git-obj/read-commit gstore main-git-oid)
                  gfiles (git-obj/walk-tree gstore (:tree gc))]
              (is (= expected-tree (:tree gc)))
              (is (= "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391" (:oid (get gfiles "empty.txt"))))
              (git! dir "fsck" "--full")))
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

;; ── t0008: .gitignore rules (wildcards, negation, dir-only, anchored) ───────

(deftest t0008-gitignore-rules
  (let [dir (tmp-dir "t0008")]
    (try
      (ec.io.files/write (str dir "/.gitignore")
        "# comment\n*.log\n!important.log\nbuild/\n/root-only.tmp\n")
      (ec.io.files/write (str dir "/debug.log") "ignore me\n")
      (ec.io.files/write (str dir "/important.log") "keep me\n")
      (ec.io.files/write (str dir "/root-only.tmp") "ignore at root\n")
      (ec.io.files/mkdir-p (str dir "/sub"))
      (ec.io.files/write (str dir "/sub/root-only.tmp") "keep in sub\n")
      (ec.io.files/mkdir-p (str dir "/build"))
      (ec.io.files/write (str dir "/build/out.bin") "ignored dir\n")
      (ec.io.files/write (str dir "/keep.ec") "(ns keep)\n")
      (let [scanned (wt/scan-worktree dir)]
        (is (not (contains? scanned "debug.log")))
        (is (contains? scanned "important.log"))
        (is (not (contains? scanned "root-only.tmp")))
        (is (contains? scanned "sub/root-only.tmp"))
        (is (not (contains? scanned "build/out.bin")))
        (is (contains? scanned "keep.ec")))
      (finally (ec.io.files/rm-rf dir)))))

;; ── t5300: Packfile v2 chained OFS_DELTA + annotated peeled tags + packed-refs

(deftest t5300-packfile-chained-deltas-and-peeled-tags
  (let [dir (tmp-dir "t5300")]
    (try
      (git! dir "init" "-b" "main")
      (git! dir "config" "user.name" "PackTest")
      (git! dir "config" "user.email" "pack@git")
      ;; Create 15 incremental commits over a ~4KB file so `git gc --aggressive`
      ;; builds deep OFS_DELTA chains inside `.pack`!
      (let [base-lines (str/join "\n" (mapv #(str "line-" % "-payload-data-for-delta-compression") (range 80)))]
        (dotimes [i 15]
          (ec.io.files/write (str dir "/big.txt")
            (str base-lines "\nversion=" i "\n"))
          (git! dir "add" "big.txt")
          (git! dir "commit" "-m" (str "rev " i))
          (when (= i 7)
            ;; Annotated tag creates a peeled `^oid` entry in packed-refs!
            (git! dir "tag" "-a" "v0.7" "-m" "annotated milestone"))))
      (git! dir "gc" "--aggressive" "--prune=now")
      (let [all-oids (str/split (git! dir "rev-list" "main") "\n")
            res (repo/init! dir)
            r (:repo res)]
        (try
          (is (= 15 (:imported-commits res)))
          ;; Verify EVERY SINGLE packed/delta commit reads byte-identical to `git show`
          ;; from Datom's native SHA-256 store (resolved directly by Git SHA-1)!
          (let [database (d/db (:conn r))]
            (doseq [goid all-oids]
              (let [cid (dag/resolve-single database goid)
                    eoid (db/attr-value database cid :commit/oid)
                    c (store/read-commit (:store r) eoid)
                    files (store/walk-tree (:store r) (:tree c))
                    got (store/read-blob-string (:store r) (:oid (get files "big.txt")))
                    expected (str (git! dir "show" (str goid ":big.txt")) "\n")]
                (is (= expected got)))))
          (git! dir "fsck" "--full")
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

;; ── t6400 / t6423: 3-way merge edge cases (add/add, mod/del, del/del, diamond)

(deftest t6400-merge-edge-cases-and-fsck
  (let [dir (tmp-dir "t6400")]
    (try
      (let [r (:repo (repo/init! dir))]
        (try
          ;; Base state
          (ec.io.files/write (str dir "/del-both.txt") "gone in both\n")
          (ec.io.files/write (str dir "/mod-del.txt") "base content\n")
          (ec.io.files/write (str dir "/keep.txt") "untouched\n")
          (repo/commit! r "base")
          (repo/bookmark-set! r "base" "@-")

          ;; Branch A: delete del-both, modify mod-del, add same.txt (same content), add clash.txt (A)
          (ec.io.files/rm (str dir "/del-both.txt"))
          (ec.io.files/write (str dir "/mod-del.txt") "modified by A\n")
          (ec.io.files/write (str dir "/same.txt") "identical addition\n")
          (ec.io.files/write (str dir "/clash.txt") "version A\n")
          (repo/commit! r "branch A")
          (repo/bookmark-set! r "branch-a" "@-")

          ;; Branch B off base: delete del-both, delete mod-del, add same.txt (same content), add clash.txt (B)
          (repo/new! r ["base"] "")
          (ec.io.files/rm (str dir "/del-both.txt"))
          (ec.io.files/rm (str dir "/mod-del.txt"))
          (ec.io.files/write (str dir "/same.txt") "identical addition\n")
          (ec.io.files/write (str dir "/clash.txt") "version B\n")
          (repo/describe! r "@" "branch B")
          (repo/bookmark-set! r "branch-b" "@")

          ;; Merge branch-a into branch-b (@)
          (let [res (repo/merge! r "branch-a")
                cset (set (:conflict-paths res))]
            ;; delete/delete -> clean (file absent)
            (is (not (ec.io.files/exists? (str dir "/del-both.txt"))))
            ;; add/add identical -> clean!
            (is (= "identical addition\n" (ec.data.bytes/to-string (ec.io.files/read (str dir "/same.txt")))))
            (is (not (contains? cset "same.txt")))
            ;; add/add different -> conflict!
            (is (contains? cset "clash.txt"))
            ;; modify/delete -> conflict!
            (is (contains? cset "mod-del.txt"))
            ;; Untouched file preserved
            (is (= "untouched\n" (ec.data.bytes/to-string (ec.io.files/read (str dir "/keep.txt")))))
            ;; Opt-in export to Git boundary & verify `git fsck --full` passes on merge commit!
            (repo/bookmark-set! r "merged" "@")
            (repo/export-git! r)
            (git! dir "fsck" "--full"))
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

;; ── t3400: Multi-commit rebase stack onto diverged main + fsck ──────────────

(deftest t3400-multi-commit-rebase-stack-preserves-history-and-fsck
  (let [dir (tmp-dir "t3400")]
    (try
      (let [r (:repo (repo/init! dir))]
        (try
          (ec.io.files/write (str dir "/root.txt") "v0\n")
          (repo/commit! r "root")
          (repo/bookmark-set! r "base" "@-")

          ;; Main advances 2 commits
          (ec.io.files/write (str dir "/m1.txt") "main 1\n")
          (repo/commit! r "M1")
          (ec.io.files/write (str dir "/m2.txt") "main 2\n")
          (repo/commit! r "M2")
          (repo/bookmark-set! r "main" "@-")

          ;; Feature stack: F1 -> F2 -> F3 -> F4 off base
          (repo/new! r ["base"] "")
          (ec.io.files/write (str dir "/f1.txt") "f1\n")
          (repo/commit! r "F1")
          (repo/bookmark-set! r "f1" "@-")

          (ec.io.files/write (str dir "/f2.txt") "f2\n")
          (repo/commit! r "F2")

          (ec.io.files/write (str dir "/f3.txt") "f3\n")
          (repo/commit! r "F3")

          (ec.io.files/write (str dir "/f4.txt") "f4\n")
          (repo/describe! r "@" "F4")
          (repo/bookmark-set! r "feat" "@")

          ;; Rebase entire 4-commit stack onto main
          (let [rb (repo/rebase! r "f1" "main")]
            (is (empty? (:conflict-paths rb)))
            (is (= 3 (:rebased rb))) ;; F2, F3, F4 all auto-rebased!
            ;; Working copy has M1, M2, F1, F2, F3, F4!
            (doseq [f ["root.txt" "m1.txt" "m2.txt" "f1.txt" "f2.txt" "f3.txt" "f4.txt"]]
              (is (ec.io.files/file? (str dir "/" f))))
            ;; Opt-in export to Git boundary & verify `git fsck --full` passes on entire rebased DAG!
            (repo/export-git! r)
            (git! dir "fsck" "--full"))
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

(let [r (run-ns-report 'vc.git-conformance-test)]
  (assert (pos? (:total r)))
  (when (seq (:failed r))
    (throw (ex-info "Git conformance test suite failed" r))))
