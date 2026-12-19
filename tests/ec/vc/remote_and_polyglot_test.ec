(ns vc.remote-and-polyglot-test
  "End-to-end conformance tests for:
   1. Polyglot structural 3-way merge & :def/* indexing (TypeScript, Rust, Python, Go)
   2. Native Datom-to-Datom replication (bare repos, clone, push, pull, proofs + Change IDs)
   3. Concurrent push auto-merge over native wire protocol (zero non-fast-forward rejections!)
   4. Plain SSH folder transport (`user@host:/path` -> `evc upload-pack` / `evc receive-pack`)
   5. Live `evchub` HTTP server (`vc.hub/start!`, clone/push/pull, JSON push-wave, opt-in Git export)."
  (:require [clojure.test :refer [deftest is run-ns-report]]
            [clojure.string :as str]
            [datom :as d]
            [vc.merge :as m]
            [vc.polyglot :as poly]
            [vc.proto :as proto]
            [vc.hub :as hub]
            [vc.dag :as dag]
            [vc.repo :as repo]))

(defn- tmp-dir [prefix]
  (let [p (str (ec.sys/tmp-dir) "/evc-rp-" prefix "-" (ec.sys/pid) "-" (ec.sys/unique-id))]
    (ec.io.files/mkdir-p p)
    p))

;; ── 1. Polyglot Structural 3-Way Merge (TS, Rust, Python, Go) ───────────────

(deftest polyglot-typescript-rust-python-go-structural-merge
  ;; TypeScript: two branches edit sibling functions & add sibling exports in same file!
  (let [base (str "export function charge(amount: number) {\n  return amount + 1;\n}\n\n"
                  "export class Ledger {\n  total() { return 0; }\n}\n")
        ours (str "export function charge(amount: number) {\n  return amount + 10;\n}\n\n"
                  "export class Ledger {\n  total() { return 0; }\n}\n\n"
                  "export function refund(id: string) {\n  return id;\n}\n")
        theirs (str "export function charge(amount: number) {\n  return amount + 1;\n}\n\n"
                    "export class Ledger {\n  total() { return 42; }\n}\n\n"
                    "export const audit = (x: number) => {\n  return x * 2;\n};\n")
        res (m/merge-polyglot-text :ts base ours theirs)]
    (is (:ok? res))
    (is (zero? (:conflicts res)))
    (is (str/includes? (:text res) "return amount + 10;"))
    (is (str/includes? (:text res) "return 42;"))
    (is (str/includes? (:text res) "export function refund"))
    (is (str/includes? (:text res) "export const audit")))

  ;; Rust (with `'a` lifetime annotations & `impl` blocks!): zero conflicts on siblings!
  (let [base (str "pub struct Buffer;\n\n"
                  "impl Buffer {\n    pub fn fmt<'a>(s: &'a str) -> &'a str { s }\n}\n\n"
                  "pub fn alpha() -> i32 {\n    1\n}\n")
        ours (str "pub struct Buffer;\n\n"
                  "impl Buffer {\n    pub fn fmt<'a>(s: &'a str) -> &'a str { s }\n}\n\n"
                  "pub fn alpha() -> i32 {\n    100\n}\n\n"
                  "pub fn beta() -> i32 {\n    2\n}\n")
        theirs (str "pub struct Buffer;\n\n"
                    "impl Buffer {\n    pub fn fmt<'a>(s: &'a str) -> &'a str { \"ok\" }\n}\n\n"
                    "pub fn alpha() -> i32 {\n    1\n}\n\n"
                    "pub fn gamma() -> i32 {\n    3\n}\n")
        res (m/merge-polyglot-text :rs base ours theirs)]
    (is (:ok? res))
    (is (zero? (:conflicts res)))
    (is (str/includes? (:text res) "100"))
    (is (str/includes? (:text res) "\"ok\""))
    (is (str/includes? (:text res) "pub fn beta"))
    (is (str/includes? (:text res) "pub fn gamma")))

  ;; Python (decorated functions + triple-quoted docstrings + classes): zero conflicts!
  (let [base (str "def compute_tax(amount):\n    \"\"\"Tax helper.\"\"\"\n    return amount * 0.1\n\n"
                  "class Invoice:\n    def total(self):\n        return 0\n")
        ours (str "def compute_tax(amount):\n    \"\"\"Tax helper.\"\"\"\n    return amount * 0.2\n\n"
                  "class Invoice:\n    def total(self):\n        return 0\n\n"
                  "def discount(x):\n    return x - 5\n")
        theirs (str "def compute_tax(amount):\n    \"\"\"Tax helper.\"\"\"\n    return amount * 0.1\n\n"
                    "class Invoice:\n    def total(self):\n        return 99\n\n"
                    "class Receipt:\n    def ok(self):\n        return True\n")
        res (m/merge-polyglot-text :py base ours theirs)]
    (is (:ok? res))
    (is (zero? (:conflicts res)))
    (is (str/includes? (:text res) "amount * 0.2"))
    (is (str/includes? (:text res) "return 99"))
    (is (str/includes? (:text res) "def discount"))
    (is (str/includes? (:text res) "class Receipt")))

  ;; Go (functions & method receivers): zero conflicts!
  (let [base (str "package math\n\nfunc Add(a, b int) int {\n\treturn a + b\n}\n\n"
                  "func (c *Calc) Reset() {\n\tc.n = 0\n}\n")
        ours (str "package math\n\nfunc Add(a, b int) int {\n\treturn a + b + 0\n}\n\n"
                  "func (c *Calc) Reset() {\n\tc.n = 0\n}\n\n"
                  "func Sub(a, b int) int {\n\treturn a - b\n}\n")
        theirs (str "package math\n\nfunc Add(a, b int) int {\n\treturn a + b\n}\n\n"
                    "func (c *Calc) Reset() {\n\tc.n = 1\n}\n\n"
                    "func Mul(a, b int) int {\n\treturn a * b\n}\n")
        res (m/merge-polyglot-text :go base ours theirs)]
    (is (:ok? res))
    (is (zero? (:conflicts res)))
    (is (str/includes? (:text res) "a + b + 0"))
    (is (str/includes? (:text res) "c.n = 1"))
    (is (str/includes? (:text res) "func Sub"))
    (is (str/includes? (:text res) "func Mul"))))

(deftest polyglot-defs-indexed-in-datom-revsets-and-diff
  (let [dir (tmp-dir "polydefs")]
    (try
      (let [r (:repo (repo/init! dir))]
        (try
          (ec.io.files/write (str dir "/payments.ts")
            "export function charge(n: number) {\n  return n + 1;\n}\n")
          (repo/commit! r "add payments.ts")
          (let [database (d/db (:conn r))
                hits (dag/eval-revset database "def(\"ts/charge\")")]
            (is (pos? (count hits))))
          (ec.io.files/write (str dir "/payments.ts")
            "export function charge(n: number) {\n  return n + 2;\n}\n\nexport function refund() {\n  return true;\n}\n")
          (let [df (repo/diff r "@")
                p0 (first (:patches df))
                ops (into {} (map (fn [d] [(:def d) (:op d)]) (:def-changes p0)))]
            (is (= :modified (get ops "ts/charge")))
            (is (= :added (get ops "ts/refund"))))
          (finally (repo/close! r))))
      (finally (ec.io.files/rm-rf dir)))))

;; ── 2. Native Datom-to-Datom Replication + Concurrent Push Auto-Merge ───────

(deftest native-bare-clone-push-pull-proofs-and-concurrent-auto-merge
  (let [bare (tmp-dir "bare-remote")
        dev-a (tmp-dir "dev-a")
        dev-b (tmp-dir "dev-b")]
    (try
      ;; 1. Initialize bare Datom-native SHA-256 remote (zero .git/!)
      (let [br (:repo (repo/init! bare {:bare? true}))]
        (repo/close! br))
      (is (not (ec.io.files/dir? (str bare "/.git"))))

      ;; 2. Dev A creates pure evc repo, commits TS file, attaches :tests proof, pushes to bare remote!
      (let [ra (:repo (repo/init! dev-a))]
        (try
          (ec.io.files/write (str dev-a "/payments.ts")
            "export function charge(n: number) {\n  return n + 1;\n}\n\nexport function settle(n: number) {\n  return n;\n}\n")
          (repo/commit! ra "initial payments")
          (repo/attest! ra "main" :tests :pass "all green")
          (repo/remote-add! ra "origin" bare)
          (let [pr (repo/push! ra ["origin" "main"])]
            (is (:ok pr))
            (is (= :local (:transport pr)))
            (is (= :ok (get-in pr [:results "refs/heads/main" :status]))))

          ;; 3. Dev B clones directly from bare remote (zero .git/!) and gets BOTH files AND :proof/*!
          (let [cl (repo/clone! bare dev-b)
                rb (:repo cl)]
            (try
              (is (not (ec.io.files/dir? (str dev-b "/.git"))))
              (is (ec.io.files/file? (str dev-b "/payments.ts")))
              (is (= 1 (:imported-proofs cl)))
              (let [proofs (dag/eval-revset (d/db (:conn rb)) "proof(\"pass\")")]
                (is (= 1 (count proofs))))

              ;; 4. Concurrent push to SAME `main` editing sibling functions in `payments.ts`!
              ;; Dev A edits `charge` and pushes
              (ec.io.files/write (str dev-a "/payments.ts")
                "export function charge(n: number) {\n  return n + 100;\n}\n\nexport function settle(n: number) {\n  return n;\n}\n")
              (repo/commit! ra "dev-a updates charge")
              (let [pa (repo/push! ra ["origin" "main"])]
                (is (:ok pa))
                (is (= :ok (get-in pa [:results "refs/heads/main" :status]))))

              ;; Dev B (WITHOUT pulling first!) edits `settle` in SAME file and pushes -> AUTO-MERGED!
              (ec.io.files/write (str dev-b "/payments.ts")
                "export function charge(n: number) {\n  return n + 1;\n}\n\nexport function settle(n: number) {\n  return n * 2;\n}\n")
              (repo/commit! rb "dev-b updates settle")
              (let [pb (repo/push! rb ["origin" "main"])]
                (is (:ok pb))
                (is (= :auto-merged (get-in pb [:results "refs/heads/main" :status]))))

              ;; Dev A pulls -> gets the auto-merged commit with BOTH edits cleanly!
              (let [pl (repo/pull! ra ["origin"])
                    txt (ec.data.bytes/to-string (ec.io.files/read (str dev-a "/payments.ts")))]
                (is (= :fast-forward (:action pl)))
                (is (str/includes? txt "return n + 100;"))
                (is (str/includes? txt "return n * 2;")))
              (finally (repo/close! rb))))
          (finally (repo/close! ra))))
      (finally
        (ec.io.files/rm-rf bare)
        (ec.io.files/rm-rf dev-a)
        (ec.io.files/rm-rf dev-b)))))

;; ── 3. Plain SSH URL Parsing & Framed Wire Protocol Round-Trip ──────────────

(deftest ssh-url-parsing-and-wire-packet-roundtrip
  (is (= {:transport :ssh :host "alice@srv.dev" :port nil :path "/srv/repos/app.evc" :url "alice@srv.dev:/srv/repos/app.evc"}
         (proto/parse-remote-url "alice@srv.dev:/srv/repos/app.evc")))
  (is (= {:transport :ssh :host "alice@srv.dev" :port "2222" :path "/srv/repos/app" :url "ssh://alice@srv.dev:2222/srv/repos/app"}
         (proto/parse-remote-url "ssh://alice@srv.dev:2222/srv/repos/app")))
  (is (= {:transport :http :url "http://127.0.0.1:8080/acme"}
         (proto/parse-remote-url "http://127.0.0.1:8080/acme/")))
  (is (= {:transport :git :url "https://github.com/org/repo.git"}
         (proto/parse-remote-url "https://github.com/org/repo.git")))
  ;; Framed zlib+base64 wire packet round-trips binary payloads cleanly
  (let [sample {:v 1 :op :upload-pack :have #{"abc"} :blobs {"k" (ec.data.bytes/from-iolist [0 1 255 42])}}
        wire (proto/encode-packet sample)
        back (proto/decode-packet wire)]
    (is (str/starts-with? wire "EVC1:"))
    (is (= :upload-pack (:op back)))
    (is (= 4 (ec.data.bytes/size (get-in back [:blobs "k"]))))))

;; ── 4. Live `evchub` HTTP Server (Clone, Push, Pull, Push-Wave, Export-Git) ─

(deftest evchub-http-server-clone-push-pull-wave-and-git-export
  (let [hub-root (tmp-dir "hub-root")
        dev-a (tmp-dir "hub-a")
        dev-b (tmp-dir "hub-b")
        h (hub/start! hub-root {:host "127.0.0.1" :port 0})]
    (try
      (let [repo-url (str (:url h) "/acme")]
        ;; 1. Create repo via HTTP API
        (let [cr (ec.http/request {:method "POST" :url (str (:url h) "/api/repos/acme") :body ""})]
          (is (= 201 (:status cr))))

        ;; 2. Push from Dev A to `http://127.0.0.1:<port>/acme` (with proof!)
        (let [ra (:repo (repo/init! dev-a))]
          (try
            (ec.io.files/write (str dev-a "/app.ec") "(ns app)\n(defn run [] :ok)\n")
            (repo/commit! ra "initial hub commit")
            (repo/attest! ra "main" :tests :pass "hub tests pass")
            (repo/remote-add! ra "origin" repo-url)
            (let [pr (repo/push! ra ["origin" "main"])]
              (is (:ok pr))
              (is (= :http (:transport pr))))

            ;; 3. Inspect `GET /acme/refs` JSON
            (let [rr (ec.http/request {:method "GET" :url (str repo-url "/refs")})
                  data (ec.data.json/decode (:body rr))]
              (is (= 200 (:status rr)))
              (is (= "acme" (get data "repo")))
              (is (= 1 (get data "proof-count"))))

            ;; 4. Clone from `evchub` into Dev B over HTTP!
            (let [cl (repo/clone! repo-url dev-b)
                  rb (:repo cl)]
              (try
                (is (= :http (:transport cl)))
                (is (= 1 (:imported-proofs cl)))
                (is (ec.io.files/file? (str dev-b "/app.ec")))

                ;; 5. Submit JSON multi-agent `POST /acme/push-wave` directly to `evchub`!
                (let [wave-body (ec.data.json/encode
                                  {"bookmark" "main"
                                   "pushes" [{"id" "agent-1" "message" "add a1"
                                              "updates" {"agents/a1.txt" {"content" "from agent 1\n"}}}
                                             {"id" "agent-2" "message" "add a2"
                                              "updates" {"agents/a2.txt" {"content" "from agent 2\n"}}}]})
                      wr (ec.http/request {:method "POST" :url (str repo-url "/push-wave") :body wave-body})
                      wdata (ec.data.json/decode (:body wr))]
                  (is (= 200 (:status wr)))
                  (is (= 2 (count (get wdata "accepted")))))

                ;; 6. Dev B pulls the push-wave commits over HTTP!
                (let [pl (repo/pull! rb ["origin"])]
                  (is (= :fast-forward (:action pl)))
                  (is (ec.io.files/file? (str dev-b "/agents/a1.txt")))
                  (is (ec.io.files/file? (str dev-b "/agents/a2.txt"))))

                ;; 7. Opt-in Git mirror export on `evchub` passes `git fsck --full`!
                (let [er (ec.http/request {:method "POST" :url (str repo-url "/export-git") :body ""})
                      edata (ec.data.json/decode (:body er))
                      [out code] (ec.sys/cmd "env" ["-u" "GIT_DIR" "-u" "GIT_WORK_TREE" "-u" "GIT_INDEX_FILE"
                                                    "-u" "GIT_COMMON_DIR" "-u" "GIT_OBJECT_DIRECTORY" "-u" "GIT_ALTERNATE_OBJECT_DIRECTORIES"
                                                    "git" "--git-dir" (get edata "git-dir") "fsck" "--full"] {})]
                  (is (= 200 (:status er)))
                  (is (zero? code) out))
                (finally (repo/close! rb))))
            (finally (repo/close! ra)))))
      (finally
        (hub/stop! h)
        (ec.io.files/rm-rf hub-root)
        (ec.io.files/rm-rf dev-a)
        (ec.io.files/rm-rf dev-b)))))

(let [r (run-ns-report 'vc.remote-and-polyglot-test)]
  (assert (pos? (:total r)))
  (when (seq (:failed r))
    (throw (ex-info "Remote & polyglot test suite failed" r))))
