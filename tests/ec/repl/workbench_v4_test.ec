;; tests/ec/repl/workbench_v4_test.ec — Comprehensive tests for Workbench MCP v4:
;;   - True multi-hunk unified diffs (3 context lines)
;;   - Token-lean `inspect` shaping (`depth`, `signatures_only`, `filter`), batch `nodes` & cross-file `slices`
;;   - Silent unchanged-file omission on `scope="repo"` (unless `verbose=true`)
;;   - Dialect aliasing (`.pyj`, `.recipe`, `.pyx`, `.mjs`, `.hpp`, `.sql`, `.jsonc`)
;;   - Reverse-indexed `callers`/`importers`, O(files) `stats`, hybrid index-backed `search`
;;   - Multi-root workspaces (`roots`) + cross-root Datalog joins + `wb-roots` + path-escape guard
;;   - Graph-driven `verify="affected"` targeted test execution & auto-rollback
;;   - Parallel `ec.ts/query-batch` parity (when Tree-sitter grammar is present)

(ns ec.repl.workbench-v4-test
  (:require [clojure.string :as str]
            [dev.mcp.server :as mcp]
            [dev.mcp.workbench.diff :as wb-diff]
            [dev.source.polyglot :as poly]
            [dev.source.treesitter :as ts]))

(defn- assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(defn- rpc! [srv id method params]
  (let [req (ec.data.json/encode (cond-> {"jsonrpc" "2.0" "id" id "method" method}
                                   (some? params) (assoc "params" params)))
        raw (mcp/handle-jsonrpc! srv req)]
    (ec.data.json/decode raw)))

(defn- call-tool! [srv id tool-name args]
  (let [resp (rpc! srv id "tools/call" {"name" tool-name "arguments" args})
        txt (get-in resp ["result" "content" 0 "text"])]
    (ec.data.json/decode txt)))

;; 1. Dialect aliasing (pure, zero external deps)
(assert-eq! "dialect .pyj -> :python" (poly/detect-lang "src/pyj/book.pyj") :python)
(assert-eq! "dialect .recipe -> :python" (poly/detect-lang "recipes/news.recipe") :python)
(assert-eq! "dialect .pyx -> :python" (poly/detect-lang "ext/fast.pyx") :python)
(assert-eq! "dialect .mjs -> :js" (poly/detect-lang "lib/esm.mjs") :js)
(assert-eq! "dialect .hpp -> :cpp" (poly/detect-lang "include/vec.hpp") :cpp)
(assert-eq! "dialect .hh -> :cpp" (poly/detect-lang "include/vec.hh") :cpp)
(assert-eq! "dialect .sql -> :sql" (poly/detect-lang "db/schema.sql") :sql)
(assert-eq! "dialect .jsonc -> :json" (poly/detect-lang "tsconfig.jsonc") :json)

;; 2. True multi-hunk unified diff on far-apart edits (must stay tiny with 2 separate hunks!)
(let [before (str/join "\n" (mapv #(str "line-" %) (range 1 121)))
      after  (str/join "\n" (mapv (fn [n]
                                    (cond
                                      (= n 5)   "line-5-MODIFIED"
                                      (= n 110) "line-110-MODIFIED"
                                      :else     (str "line-" n)))
                                  (range 1 121)))
      dl     (wb-diff/build-diff-lines before after)
      hunks  (filterv #(str/starts-with? % "@@ line ") dl)]
  (assert-eq! "multi-hunk diff emits 2 distinct hunks" (count hunks) 2)
  (assert (< (count dl) 24) (str "multi-hunk diff stays compact (<24 lines), got " (count dl)))
  (assert (some #(= "- line-5" %) dl) "hunk 1 removes line-5")
  (assert (some #(= "+ line-110-MODIFIED" %) dl) "hunk 2 adds line-110-MODIFIED"))

;; 3. End-to-end v4 Workbench capabilities on a fresh temporary multi-root workspace
(let [tmp-dir  (str "/tmp/ec-wb-v4-" (ec.sys/pid) "-" (ec.sys/unique-id))
      root-a   (str tmp-dir "/app-py")
      root-b   (str tmp-dir "/port-ec")
      mem-dir  (str tmp-dir "/mem")
      ts-py?   (:ok (ts/ensure-grammar! :python))]
  (ec.io.files/mkdir-p root-a)
  (ec.io.files/mkdir-p root-b)

  ;; Primary root: Python + RapydScript (.pyj) + unit tests for `verify: "affected"`
  (ec.io.files/write (str root-a "/pyproject.toml") "[project]\nname = \"v4-demo\"\n")
  (ec.io.files/write (str root-a "/calc.py")
                     (str "class Calculator:\n"
                          "    def add(self, a, b):\n"
                          "        return a + b\n"
                          "    def sub(self, a, b):\n"
                          "        return a - b\n\n"
                          "def add_nums(a, b):\n"
                          "    return a + b\n"))
  (ec.io.files/write (str root-a "/service.py")
                     (str "from calc import add_nums\n\n"
                          "def compute_bill(x):\n"
                          "    return add_nums(x, 10)\n"))
  (ec.io.files/write (str root-a "/widget.pyj")
                     (str "class BookWidget:\n"
                          "    def render(self):\n"
                          "        return 'ok'\n"))
  (ec.io.files/write (str root-a "/test_service.py")
                     (str "import unittest\n"
                          "from service import compute_bill\n\n"
                          "class TestService(unittest.TestCase):\n"
                          "    def test_bill(self):\n"
                          "        self.assertEqual(compute_bill(5), 15)\n"))
  (ec.io.files/write (str root-a "/test_unrelated.py")
                     (str "import unittest\n\n"
                          "class TestUnrelated(unittest.TestCase):\n"
                          "    def test_must_not_run(self):\n"
                          "        self.fail('unrelated test must not be selected by verify=affected')\n"))

  ;; Keep a native symbol in each root even on fresh installs without the
  ;; optional Python grammar. Python-specific assertions below still use ts-py?.
  (ec.io.files/write (str root-a "/bridge.ec")
                     "(ns app.bridge)\n(defn identity-value [x] x)\n")

  ;; Secondary root: native Enchant port for multi-root Datalog parity joins
  (ec.io.files/write (str root-b "/calc.ec")
                     (str "(ns port.calc)\n\n"
                          "(defn add-nums [a b] (+ a b))\n"
                          "(defn sub-nums [a b] (- a b))\n"))

  (let [srv (mcp/new-server root-a {:workbench? true :dir mem-dir
                                    :roots {"port" root-b}})]
    (try
      ;; 3a. Multi-root indexing + silent unchanged omission + verbose override
      (let [idx-a (call-tool! srv 1 "inspect" {"scope" "repo" "max_files" 20})
            idx-b (call-tool! srv 2 "inspect" {"scope" "repo" "root" "port" "max_files" 20})
            idx-a2 (call-tool! srv 3 "inspect" {"scope" "repo" "max_files" 20})
            idx-av (call-tool! srv 4 "inspect" {"scope" "repo" "max_files" 20 "verbose" true})]
        (assert-eq! "primary root indexed ok" (get idx-a "ok") true)
        (assert-eq! "secondary root indexed ok" (get idx-b "ok") true)
        (assert-eq! "re-index omits unchanged files by default" (count (get idx-a2 "files")) 0)
        (assert (>= (get idx-a2 "skipped_unchanged") 5) "re-index still reports skipped_unchanged count")
        (assert (>= (count (get idx-av "files")) 5) "verbose=true returns unchanged file entries"))

      ;; 3b. O(files) stats + multi-root Datalog join + wb-roots helper + path-escape guard
      (let [st (call-tool! srv 5 "recall" {"kind" "stats"})
            dl (call-tool! srv 6 "recall"
                           {"datalog" "[:find ?r (count ?e) :where [?f :wb.file/root ?r] [?f :wb.file/path ?p] [?e :code.sym/file ?p]]"})
            wr (call-tool! srv 7 "scratchpad" {"code" "(contains? (wb-roots) \"port\")"})
            esc (call-tool! srv 8 "inspect" {"file" "../../etc/passwd"})]
        (assert-eq! "stats ok" (get st "ok") true)
        (assert (>= (get-in st ["roots" "default"]) 5) "stats tracks default root file count")
        (assert-eq! "stats tracks port root file count" (get-in st ["roots" "port"]) 1)
        (assert-eq! "multi-root Datalog ok" (get dl "ok") true)
        (assert (>= (get dl "count") 2) "Datalog aggregates symbols across both roots")
        (assert-eq! "wb-roots helper in scratchpad sees port root" (get wr "value") "true")
        (assert-eq! "path escape fails closed" (get esc "ok") false))

      ;; 3c. Cross-file & cross-root batch `slices` + shaped outline (`depth`, `signatures_only`, `filter`)
      (let [xs (call-tool! srv 9 "inspect"
                           {"slices" [{"file" "calc.py" "depth" "top" "signatures_only" true}
                                      {"root" "port" "file" "calc.ec" "node" "add-nums"}]})]
        (assert-eq! "cross-root slices ok" (get xs "ok") true)
        (assert-eq! "cross-root slices count=2" (get xs "count") 2)
        (assert (str/includes? (get-in xs ["slices" 1 "text"]) "(+ a b)")
                "cross-root slice fetched Enchant fn body from secondary root"))

      (when ts-py?
        ;; 3d. Shaped outline, batch `nodes`, `.pyj` parsing, reverse-indexed graph, hybrid search, parallel query-batch
        (let [cls (call-tool! srv 10 "inspect" {"file" "calc.py" "depth" "classes"})
              top (call-tool! srv 11 "inspect" {"file" "calc.py" "depth" "top" "signatures_only" true})
              flt (call-tool! srv 12 "inspect" {"file" "calc.py" "filter" "sub" "signatures_only" true})
              bn  (call-tool! srv 13 "inspect" {"file" "calc.py" "nodes" ["Calculator.add" "add_nums"]})
              pyj (call-tool! srv 14 "inspect" {"file" "widget.pyj" "node" "BookWidget.render"})
              cal (call-tool! srv 15 "inspect" {"query" "callers" "node" "add_nums"})
              imp (call-tool! srv 16 "inspect" {"query" "importers" "node" "calc"})
              sr  (call-tool! srv 17 "inspect" {"search" "compute_bill"})]
          (assert-eq! "depth=classes returns only Calculator" (get cls "outline_count") 1)
          (assert-eq! "depth=top excludes Calculator.add/sub" (get top "outline_count") 2)
          (assert (string? (get-in top ["outline" 0 "signature"])) "signatures_only returns signature line")
          (assert-eq! "filter=sub matches Calculator.sub" (get flt "outline_count") 1)
          (assert-eq! "batch nodes ok" (get bn "ok") true)
          (assert-eq! "batch nodes count=2" (get bn "count") 2)
          (assert-eq! ".pyj RapydScript parsed via python grammar" (get pyj "ok") true)
          (assert-eq! "reverse-indexed callers hit" (get cal "indexed?") true)
          (assert (>= (get cal "count") 1) "callers found compute_bill -> add_nums")
          (assert-eq! "reverse-indexed importers hit" (get imp "indexed?") true)
          (assert (>= (get imp "count") 1) "importers found service.py -> calc")
          (assert-eq! "hybrid search reused indexed outlines" (get sr "disk_parses") 0)
          (assert (>= (get sr "index_outlines_reused") 1) "hybrid search avoided redundant Tree-sitter re-parse"))

        ;; 3e. Parallel `ec.ts/query-batch` matches sequential `ec.ts/query`
        (let [scm "(function_definition name: (identifier) @fn)"
              s1  "def alpha():\n    return 1\n"
              s2  "def beta():\n    return 2\n"
              s3  "def gamma():\n    return 3\n"
              s4  "def delta():\n    return 4\n"
              br  (ec.ts/query-batch [["python" s1 scm 100]
                                      ["python" s2 scm 100]
                                      ["python" s3 scm 100]
                                      ["python" s4 scm 100]])]
          (assert-eq! "parallel query-batch returned 4 results" (count br) 4)
          (assert (every? :ok br) "all parallel query-batch results succeeded")
          (assert-eq! "batch[0] matched alpha" (get-in br [0 :matches 0 :captures 0 :text]) "alpha")
          (assert-eq! "batch[3] matched delta" (get-in br [3 :matches 0 :captures 0 :text]) "delta"))

        ;; 3f. Graph-driven `verify: "affected"` catches broken dependent test & skips unrelated failing test!
        (let [b0   (get (call-tool! srv 18 "inspect" {"file" "calc.py"}) "basis")
              orig (ec.io.files/read (str root-a "/calc.py"))
              bad  (call-tool! srv 19 "change"
                               {"label" "break-add-nums"
                                "verify" "affected"
                                "edits" [{"file" "calc.py" "basis" b0 "node" "add_nums"
                                          "text" "def add_nums(a, b):\n    return a - b"}]})
              after-bad (ec.io.files/read (str root-a "/calc.py"))
              wh   (call-tool! srv 20 "inspect" {"file" "calc.py" "node" "add_nums"})
              good (call-tool! srv 21 "change"
                               {"label" "valid-add-nums"
                                "verify" "affected"
                                "edits" [{"file" "calc.py" "basis" b0 "node" "add_nums"
                                          "text" "def add_nums(a, b):\n    return (a + b)"}]})]
          (assert-eq! "verify=affected blocked broken edit" (get bad "ok") false)
          (assert-eq! "verify=affected auto-rolled back" (get bad "rolled_back") true)
          (assert-eq! "verify=affected selected ONLY test_service.py" (get bad "affected_tests") ["test_service.py"])
          (assert-eq! "calc.py restored bit-for-bit after rollback" after-bad orig)
          (assert (>= (count (get wh "whispers")) 1) "blocked edit distilled institutional whisper")
          (assert-eq! "verify=affected committed valid edit (ignoring failing test_unrelated.py!)" (get good "ok") true)
          (assert-eq! "valid edit ran only test_service.py" (get good "affected_tests") ["test_service.py"])))

      (finally
        (mcp/close-server! srv)
        (ec.sys/cmd "rm" ["-rf" tmp-dir] {})))))

(println "workbench_v4_test: all assertions passed!")
