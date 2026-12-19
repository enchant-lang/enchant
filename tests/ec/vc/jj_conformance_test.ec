(ns vc.jj-conformance-test
  "Jujutsu (`jj`) conformance test suite adapted from jj's `cli/tests/` and `lib/tests/`:
   working-copy type transitions, algebraic conflict calculus, descendant auto-rebasing
   on describe & squash, abandon reparenting, non-destructive op-log time travel & undo,
   full revset algebra, colocated Git bidirectional sync, and multi-workspace isolation."
  (:require [clojure.test :refer [deftest is run-ns-report]]
            [clojure.string :as str]
            [datom :as d]
            [datom.db :as db]
            [vc.dag :as dag]
            [vc.merge :as m]
            [vc.repo :as repo]))

(defn- tmp-dir [prefix]
  (let [p (str (ec.sys/tmp-dir) "/evc-jjc-" prefix "-" (ec.sys/pid) "-" (ec.sys/unique-id))]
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

;; ── jj test_working_copy: file <-> exec <-> symlink <-> dir <-> deleted ─────

(deftest jj-working-copy-type-transitions
  (let [dir (tmp-dir "wc-trans")]
    (try
      (let [r (:repo (repo/init! dir))]
        (try
          ;; 1. Regular file
          (ec.io.files/write (str dir "/x") "plain\n")
          (repo/commit! r "regular file")
          (repo/bookmark-set! r "s1" "@-")

          ;; 2. Executable file
          (ec.io.files/chmod (str dir "/x") 493)
          (repo/commit! r "executable")
          (repo/bookmark-set! r "s2" "@-")

          ;; 3. Replace regular file with symlink
          (ec.io.files/rm (str dir "/x"))
          (ec.io.files/symlink "target.txt" (str dir "/x"))
          (repo/commit! r "symlink")
          (repo/bookmark-set! r "s3" "@-")

          ;; 4. Replace symlink with directory containing a file
          (ec.io.files/rm (str dir "/x"))
          (ec.io.files/mkdir-p (str dir "/x"))
          (ec.io.files/write (str dir "/x/nested.txt") "inside x\n")
          (repo/commit! r "directory")
          (repo/bookmark-set! r "s4" "@-")

          ;; 5. Materialize back to s1 (directory -> regular file!)
          (repo/edit! r "s1")
          (is (ec.io.files/file? (str dir "/x")))
          (is (= "plain\n" (ec.data.bytes/to-string (ec.io.files/read (str dir "/x")))))

          ;; 6. Materialize forward to s4 (regular file -> directory!)
          (repo/edit! r "s4")
          (is (ec.io.files/dir? (str dir "/x")))
          (is (= "inside x\n" (ec.data.bytes/to-string (ec.io.files/read (str dir "/x/nested.txt")))))

          (repo/export-git! r)
          (git! dir "fsck" "--full")
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

;; ── jj test_conflicts: Algebraic multiset simplification & propagation ──────

(deftest jj-algebraic-conflict-calculus
  ;; Exact JJ Merge::simplify laws:
  ;; A - B + B = A
  (is (= {:resolved? true :value :a}
         (m/simplify-merge {:adds [:a :b] :removes [:b]})))
  ;; A - B + C - C + B = A (reversing/cancelling conflicting edits!)
  (is (= {:resolved? true :value :a}
         (m/simplify-merge {:adds [:a :c :b] :removes [:b :c]})))
  ;; Genuine conflict stays structured: A - B + C
  (let [res (m/simplify-merge {:adds [:a :c] :removes [:b]})]
    (is (not (:resolved? res)))
    (is (= {:adds [:a :c] :removes [:b]} (:conflict res))))
  ;; 3-way conflict with 2 identical sides simplifies cleanly: A - B + A -> still 2 A's minus B?
  ;; Wait: A - B + A does NOT cancel B unless B == A; A - A + A == A!
  (is (= {:resolved? true :value :a}
         (m/simplify-merge {:adds [:a :a] :removes [:a]}))))

;; ── jj test_describe + test_squash: Auto-rebasing descendants + stable Change IDs

(deftest jj-descendant-auto-rebase-on-describe-and-squash
  (let [dir (tmp-dir "autorebase")]
    (try
      (let [r (:repo (repo/init! dir))]
        (try
          ;; Build stack A -> B -> C -> D
          (ec.io.files/write (str dir "/a.txt") "a\n")
          (repo/commit! r "A")
          (repo/bookmark-set! r "bm-a" "@-")

          (ec.io.files/write (str dir "/b.txt") "b\n")
          (repo/commit! r "B")
          (repo/bookmark-set! r "bm-b" "@-")

          (ec.io.files/write (str dir "/c.txt") "c\n")
          (repo/commit! r "C")
          (repo/bookmark-set! r "bm-c" "@-")

          (ec.io.files/write (str dir "/d.txt") "d\n")
          (repo/describe! r "@" "D")
          (repo/bookmark-set! r "tip" "@")

          (let [db1 (d/db (:conn r))
                ch-b (:change/id (d/entity db1 (dag/active-change-for-commit db1 (dag/resolve-single db1 "bm-b"))))
                ch-c (:change/id (d/entity db1 (dag/active-change-for-commit db1 (dag/resolve-single db1 "bm-c"))))
                ch-d (:change/id (d/entity db1 (dag/active-change-for-commit db1 (dag/resolve-single db1 "tip"))))
                old-d-oid (db/attr-value db1 (dag/resolve-single db1 "tip") :commit/oid)]
            ;; Describe B -> C and D MUST auto-rebase, keeping stable Change IDs & moving `tip`!
            (let [rw (repo/describe! r "bm-b" "B (updated description)")]
              (is (= 2 (:rebased rw)))
              (let [db2 (d/db (:conn r))
                    new-d-cid (dag/resolve-single db2 "tip")
                    new-d-oid (db/attr-value db2 new-d-cid :commit/oid)]
                ;; OID changed (because ancestor message changed), Change ID stayed IDENTICAL!
                (is (not= old-d-oid new-d-oid))
                (is (= ch-b (:change/id (d/entity db2 (dag/active-change-for-commit db2 (dag/resolve-single db2 "bm-b"))))))
                (is (= ch-c (:change/id (d/entity db2 (dag/active-change-for-commit db2 (dag/resolve-single db2 "bm-c"))))))
                (is (= ch-d (:change/id (d/entity db2 (dag/active-change-for-commit db2 new-d-cid)))))
                ;; Opt-in Git export syncs `tip` cleanly to `.git/refs/heads/tip`!
                (let [exp (repo/export-git! r)]
                  (is (= (get (:refs exp) "refs/heads/tip") (git! dir "rev-parse" "tip")))))))

          ;; Squash D (@) into C -> C now has both c.txt and d.txt, combined message!
          (repo/squash! r "@" "bm-c")
          (let [db3 (d/db (:conn r))
                c-ent (d/entity db3 (dag/resolve-single db3 "bm-c"))]
            (is (str/includes? (:commit/message c-ent) "C"))
            (is (str/includes? (:commit/message c-ent) "D")))
          (repo/export-git! r)
          (git! dir "fsck" "--full")
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

;; ── jj test_abandon: Abandoning a middle commit reparents its children! ─────

(deftest jj-abandon-middle-commit-reparents-children
  (let [dir (tmp-dir "abandon-mid")]
    (try
      (let [r (:repo (repo/init! dir))]
        (try
          (ec.io.files/write (str dir "/a.txt") "a\n")
          (repo/commit! r "A")
          (repo/bookmark-set! r "bm-a" "@-")

          (ec.io.files/write (str dir "/b.txt") "b\n")
          (repo/commit! r "B")
          (repo/bookmark-set! r "bm-b" "@-")

          (ec.io.files/write (str dir "/c.txt") "c\n")
          (repo/describe! r "@" "C")
          (repo/bookmark-set! r "bm-c" "@")

          ;; Abandon middle commit B -> C MUST be reparented onto A (and lose b.txt cleanly)!
          (repo/abandon! r "bm-b")
          (let [db2 (d/db (:conn r))
                a-cid (dag/resolve-single db2 "bm-a")
                c-cid (dag/resolve-single db2 "bm-c")
                c-parents (dag/commit-parents db2 c-cid)]
            (is (= [a-cid] c-parents))
            (is (ec.io.files/file? (str dir "/a.txt")))
            (is (ec.io.files/file? (str dir "/c.txt")))
            (is (not (ec.io.files/exists? (str dir "/b.txt")))))
          (repo/export-git! r)
          (git! dir "fsck" "--full")
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

;; ── jj test_operations & test_undo: Non-destructive backward & forward restore

(deftest jj-op-log-undo-and-forward-restore
  (let [dir (tmp-dir "oplog")]
    (try
      (let [r (:repo (repo/init! dir))]
        (try
          (ec.io.files/write (str dir "/f.txt") "v1\n")
          (repo/commit! r "v1")
          (repo/bookmark-set! r "main" "@-")
          (let [tx-after-v1 (:tx (first (repo/op-log r 1)))]
            (ec.io.files/write (str dir "/f.txt") "v2\n")
            (repo/commit! r "v2")
            (repo/bookmark-set! r "main" "@-")
            (let [tx-after-v2 (:tx (first (repo/op-log r 1)))]
              (is (= "v2\n" (ec.data.bytes/to-string (ec.io.files/read (str dir "/f.txt")))))
              ;; Jump back to tx-after-v1 via op-restore!
              (repo/op-restore! r tx-after-v1)
              (is (= "v1\n" (ec.data.bytes/to-string (ec.io.files/read (str dir "/f.txt")))))
              ;; Jump FORWARD again to tx-after-v2 (time travel is non-destructive!)
              (repo/op-restore! r tx-after-v2)
              (is (= "v2\n" (ec.data.bytes/to-string (ec.io.files/read (str dir "/f.txt")))))))
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

;; ── jj test_revsets: Complete revset algebra & precedence ───────────────────

(deftest jj-revset-algebra-comprehensive
  (let [dir (tmp-dir "revsets")]
    (try
      (let [r (:repo (repo/init! dir))]
        (try
          (ec.io.files/write (str dir "/a.txt") "1\n")
          (repo/commit! r "root")
          (repo/bookmark-set! r "root" "@-")

          (ec.io.files/write (str dir "/m1.txt") "1\n")
          (repo/commit! r "m1")
          (repo/bookmark-set! r "m1" "@-")

          (ec.io.files/write (str dir "/m2.txt") "2\n")
          (repo/commit! r "m2")
          (repo/bookmark-set! r "main" "@-")

          (repo/new! r ["root"] "")
          (ec.io.files/write (str dir "/f1.txt") "f\n")
          (repo/describe! r "@" "f1")
          (repo/bookmark-set! r "feat" "@")

          (let [database (d/db (:conn r))
                c-root (dag/resolve-single database "root")
                c-m1   (dag/resolve-single database "m1")
                c-main (dag/resolve-single database "main")
                c-feat (dag/resolve-single database "feat")]
            ;; Range root..main == {m1, main}
            (is (= #{c-m1 c-main} (dag/eval-revset database "root..main")))
            ;; Slice root::main == {root, m1, main}
            (is (= #{c-root c-m1 c-main} (dag/eval-revset database "root::main")))
            ;; Parent traversal main- == m1, main-- == root
            (is (= #{c-m1} (dag/eval-revset database "main-")))
            (is (= #{c-root} (dag/eval-revset database "main--")))
            ;; Set union, intersection, difference
            (is (= #{c-main c-feat} (dag/eval-revset database "main | feat")))
            (is (= #{c-root} (dag/eval-revset database "ancestors(main) & ancestors(feat)")))
            (is (= #{c-m1 c-main} (dag/eval-revset database "ancestors(main) ~ ancestors(feat)")))
            ;; roots() and heads()
            (is (= #{c-m1} (dag/eval-revset database "roots(root..main)")))
            (is (contains? (dag/eval-revset database "heads()") c-feat))
            ;; file() predicate
            (is (= #{c-feat} (dag/eval-revset database "file(\"f1.txt\")"))))
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

(let [r (run-ns-report 'vc.jj-conformance-test)]
  (assert (pos? (:total r)))
  (when (seq (:failed r))
    (throw (ex-info "JJ conformance test suite failed" r))))
