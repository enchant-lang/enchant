(ns vc.mergiraf-sapling-conformance-test
  "Mergiraf structural merge torture tests, Patience diff alignment tests,
   and Sapling/Mercurial large-DAG + `logic` relational solver conformance tests."
  (:require [clojure.test :refer [deftest is run-ns-report]]
            [clojure.string :as str]
            [datom :as d]
            [vc.dag :as dag]
            [vc.merge :as m]
            [vc.logic :as evc-logic]
            [vc.repo :as repo]))

(defn- tmp-dir [prefix]
  (let [p (str (ec.sys/tmp-dir) "/evc-msc-" prefix "-" (ec.sys/pid) "-" (ec.sys/unique-id))]
    (ec.io.files/mkdir-p p)
    p))

;; ── Mergiraf structural S-expression torture tests ──────────────────────────

(deftest mergiraf-strings-comments-escapes-and-adjacent-defns
  ;; Tricky strings containing parens, escaped quotes, and semicolons!
  (let [base (str "(ns tricky)\n"
                  ";; comment with (unbalanced parens\n"
                  "(defn a [] \"str with ) and \\\" and ; inside\")\n"
                  "(defn b [] {:k [1 2 3]})\n"
                  "(defn c [] :original)\n")
        ;; Branch 1 edits `a`, deletes `c`, adds `d`
        ours (str "(ns tricky)\n"
                  ";; comment with (unbalanced parens\n"
                  "(defn a [] \"updated ) and \\\" and ; inside\")\n"
                  "(defn b [] {:k [1 2 3]})\n"
                  "(defn d [] :from-ours)\n")
        ;; Branch 2 edits `b` (immediately adjacent to `a` and `c`!), adds `e`
        theirs (str "(ns tricky)\n"
                    ";; comment with (unbalanced parens\n"
                    "(defn a [] \"str with ) and \\\" and ; inside\")\n"
                    "(defn b [] {:k [1 2 3 4]})\n"
                    "(defn c [] :original)\n"
                    "(defn e [] :from-theirs)\n")
        res (m/merge-sexp-text base ours theirs)]
    (is (:ok? res))
    (is (zero? (:conflicts res)))
    (is (str/includes? (:text res) "\"updated ) and \\\" and ; inside\""))
    (is (str/includes? (:text res) "{:k [1 2 3 4]}"))
    (is (not (str/includes? (:text res) "(defn c")))
    (is (str/includes? (:text res) "(defn d [] :from-ours)"))
    (is (str/includes? (:text res) "(defn e [] :from-theirs)"))))

(deftest mergiraf-localized-conflict-preserves-clean-siblings
  ;; Both sides edit `defn target` on the same line -> conflict ONLY inside `target`,
  ;; while sibling edits to `defn left` and `defn right` merge cleanly!
  (let [base   "(ns loc)\n(defn left [] 1)\n(defn target [] :base)\n(defn right [] 2)\n"
        ours   "(ns loc)\n(defn left [] 10)\n(defn target [] :ours)\n(defn right [] 2)\n"
        theirs "(ns loc)\n(defn left [] 1)\n(defn target [] :theirs)\n(defn right [] 20)\n"
        res (m/merge-sexp-text base ours theirs)]
    (is (not (:ok? res)))
    (is (= 1 (:conflicts res)))
    (is (str/includes? (:text res) "(defn left [] 10)"))
    (is (str/includes? (:text res) "(defn right [] 20)"))
    (is (str/includes? (:text res) "<<<<<<< Conflict"))))

;; ── Patience line diff & merge alignment ────────────────────────────────────

(deftest patience-line-merge-handles-repeated-delimiters-cleanly
  ;; Classic Patience test: repeated closing braces `}` + unique function headers
  (let [base   "fn alpha() {\n    return 1;\n}\n\nfn beta() {\n    return 2;\n}\n"
        ours   "fn alpha() {\n    return 10;\n}\n\nfn beta() {\n    return 2;\n}\n"
        theirs "fn alpha() {\n    return 1;\n}\n\nfn beta() {\n    return 20;\n}\n\nfn gamma() {\n    return 3;\n}\n"
        res (m/merge-lines base ours theirs)]
    (is (:ok? res))
    (is (zero? (:conflicts res)))
    (is (str/includes? (:text res) "return 10;"))
    (is (str/includes? (:text res) "return 20;"))
    (is (str/includes? (:text res) "fn gamma()"))))

;; ── Sapling DAG + Logic invariants over 25-commit diamond graph ─────────────

(deftest sapling-diamond-dag-lca-topo-sort-and-logic-proofs
  (let [dir (tmp-dir "sapling-dag")]
    (try
      (let [r (:repo (repo/init! dir))]
        (try
          ;; Build 10 linear base commits
          (dotimes [i 10]
            (ec.io.files/write (str dir "/seq.txt") (str "step " i "\n"))
            (repo/commit! r (str "base-" i)))
          (repo/bookmark-set! r "fork" "@-")

          ;; Branch L: 5 commits
          (dotimes [i 5]
            (ec.io.files/write (str dir "/left.txt") (str "L" i "\n"))
            (repo/commit! r (str "L-" i)))
          (repo/bookmark-set! r "left" "@-")

          ;; Branch R: 5 commits off fork
          (repo/new! r ["fork"] "")
          (dotimes [i 5]
            (ec.io.files/write (str dir "/right.txt") (str "R" i "\n"))
            (repo/commit! r (str "R-" i)))
          (repo/bookmark-set! r "right" "@-")

          ;; Merge left into right (diamond!)
          (repo/merge! r "left")
          (repo/commit! r "diamond-merge")
          (repo/bookmark-set! r "top" "@-")

          (let [database (d/db (:conn r))
                c-fork  (dag/resolve-single database "fork")
                c-left  (dag/resolve-single database "left")
                c-right (dag/resolve-single database "right")
                c-top   (dag/resolve-single database "top")]
            ;; Exact LCA of left & right is `fork`!
            (is (= c-fork (dag/lca database c-left c-right)))
            ;; Generation-pruned ancestor checks
            (is (dag/ancestor? database c-fork c-top))
            (is (dag/ancestor? database c-left c-top))
            (is (dag/ancestor? database c-right c-top))
            (is (not (dag/ancestor? database c-left c-right)))
            (is (not (dag/ancestor? database c-top c-fork)))
            ;; Ahead/behind counts
            (is (= {:ahead 5 :behind 5} (dag/ahead-behind database c-left c-right)))
            ;; Topological sort: every commit appears strictly before all of its parents!
            (let [ordered (dag/topo-sort database (dag/active-commits database))
                  pos-of (into {} (map-indexed (fn [i c] [c i]) ordered))]
              (doseq [c ordered
                      p (dag/commit-parents database c)]
                (when (contains? pos-of p)
                  (is (< (get pos-of c) (get pos-of p))))))
            ;; Formal invariants proved via `logic` across entire diamond graph!
            (let [inv (evc-logic/verify-invariants database)]
              (is (:ok? inv))
              (is (every? :proved? (:checks inv))))
            ;; μKanren finds BOTH paths from diamond top back to fork (via left AND via right)!
            (let [paths (evc-logic/find-paths database "top" "fork" 5 "default")]
              (is (= 2 (count paths)))))
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

(let [r (run-ns-report 'vc.mergiraf-sapling-conformance-test)]
  (assert (pos? (:total r)))
  (when (seq (:failed r))
    (throw (ex-info "Mergiraf/Sapling conformance test suite failed" r))))
