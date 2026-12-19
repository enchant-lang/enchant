;; tests/ec/repl/workbench_mcp_test.ec — End-to-end tests for the 7 domain-first
;; Enchanted workbench verbs (`inspect`, `change`, `remember`, `recall`, `verify`,
;; `scratchpad`, `board`) unified into `dev.mcp.server`.

(ns ec.repl.workbench-mcp-test
  (:require [clojure.string :as str]
            [dev.mcp.server :as mcp]
            [dev.mcp.workbench.env :as wb-env]
            [dev.mcp.workbench.view :as wb-view]
            [dev.source.treesitter :as ts]
            [ui.render.session :as live]))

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

(let [tmp-dir (str "/tmp/ec-wb-v3-" (ec.sys/pid) "-" (ec.sys/unique-id))
      repo-dir (str tmp-dir "/acme-shop")
      mem-dir (str tmp-dir "/mem")
      ts-file (str repo-dir "/payments.ts")
      py-file (str repo-dir "/billing.py")
      js-file (str repo-dir "/config.json")
      ec-file (str repo-dir "/sample.ec")]
  (ec.io.files/mkdir-p repo-dir)
  (ec.io.files/write (str repo-dir "/pyproject.toml") "[project]\nname = \"acme-shop\"\n")
  (ec.io.files/write ts-file
                     (str "// brace in comment: { }\n"
                          "export function charge(amount: number) {\n"
                          "  const re = /;\\s*charset=(?:\"([^\"]+)\")/i;\n"
                          "  const clean = \"file://x\".replace(/^file:\\/\\//, \"\");\n"
                          "  const note = \"not a { brace }\";\n"
                          "  return amount + 1;\n"
                          "}\n\n"
                          "export const mergeHeaders = (a = {}, b = {}) => {\n"
                          "  return { ...a, ...b };\n"
                          "};\n\n"
                          "const isMergeable = (v: unknown) => Boolean(v);\n\n"
                          "export class Ledger {\n"
                          "  total() { return 0; }\n"
                          "}\n"))
  (ec.io.files/write py-file
                     (str "def compute_tax(amount):\n"
                          "    \"\"\"Docstring with { unmatched ( quotes \" inside.\"\"\"\n"
                          "    return amount * 2\n\n"
                          "class Invoice:\n"
                          "    def __init__(self):\n"
                          "        self.total = 0\n\n"
                          "class Receipt:\n"
                          "    def __init__(self):\n"
                          "        self.total = 1\n"))
  (ec.io.files/write (str repo-dir "/lib.rs")
                     (str "pub struct Buffer;\n\n"
                          "impl Buffer {\n"
                          "    pub fn fmt_num<'a>(buf: &'a mut [u8]) -> &'a str {\n"
                          "        let ch = '{';\n"
                          "        \"ok\"\n"
                          "    }\n"
                          "}\n"))
  (ec.io.files/write js-file
                     "{\n  \"service\": \"payments\",\n  \"retries\": 3\n}\n")
  (ec.io.files/write ec-file
                     "(ns sample)\n(defn double-it [x] (* x 2))\n")

  (let [srv (mcp/new-server repo-dir {:workbench? true :dir mem-dir})]
    (try
      ;; 1. Unified dev.mcp.server exposes the 7 clean domain-first verbs
      (let [init (rpc! srv 1 "initialize" {"protocolVersion" "2024-11-05"})
            tl   (rpc! srv 2 "tools/list" nil)
            names (set (map #(get % "name") (get-in tl ["result" "tools"])))]
        (assert-eq! "server name" (get-in init ["result" "serverInfo" "name"]) "enchant-workbench-mcp")
        (assert-eq! "7 domain-first Enchanted verbs"
                    names
                    #{"inspect" "change" "remember" "recall" "verify" "scratchpad" "board"}))

      ;; 2. `scratchpad`: captured stdout, safe *1 on lists, live #json/#time/#d reader literals!
      (let [e1 (call-tool! srv 3 "scratchpad"
                           {"code" "(println \"captured-not-leaked\") (list 1 2 3)"})
            e2 (call-tool! srv 4 "scratchpad"
                           {"code" "(count *1)"})
            e3 (call-tool! srv 5 "scratchpad"
                           {"code" "(let [j #json|{\"k\":42}| t #time\"2026-06-15\" q #d[:find ?e :where [?e :wb.fact/id _]]] [(get j \"k\") (int? (:from t)) (vector? q)])"})]
        (assert-eq! "scratchpad captured ok" (get e1 "ok") true)
        (assert (str/includes? (get e1 "out") "captured-not-leaked") "stdout captured instead of corrupting JSON-RPC")
        (assert-eq! "safe *1 bound list cleanly" (get e2 "value") "3")
        (assert-eq! "live #json/#time/#d reader literals work in scratchpad!" (get e3 "value") "[42 true true]"))

      ;; 3. `verify` mode='sandbox': fail-closed TenantCaps (denies shell & disk writes!)
      (let [f-ok   (call-tool! srv 6 "verify" {"mode" "sandbox" "code" "(+ 20 22)"})
            f-cmd  (call-tool! srv 7 "verify" {"mode" "sandbox" "code" "(sh \"true\")"})
            f-fs   (call-tool! srv 8 "verify" {"mode" "sandbox" "code" (str "(spit " (pr-str (str repo-dir "/nope.txt")) " \"x\")")})]
        (assert-eq! "pure sandbox succeeds" (get-in f-ok ["result" "value"]) 42)
        (assert-eq! "sandbox denies shell command via TenantCaps" (get-in f-cmd ["result" "ok"]) false)
        (assert (str/includes? (str (get-in f-cmd ["result" "error"])) "capability-denied")
                "sandbox cmd failure is :capability-denied")
        (assert-eq! "sandbox denies disk write via TenantCaps" (get-in f-fs ["result" "ok"]) false)
        (assert-eq! "sandbox did not create file on disk" (ec.io.files/exists? (str repo-dir "/nope.txt")) false))

      ;; 4. `remember` & `recall`: true ECR2 (:paged-ranges) + human ISO dates + 2D bitemporal!
      (let [a1 (call-tool! srv 9 "remember"
                           {"entity" "stripe-gateway" "attr" "fee-bps" "value" 290
                            "valid_from" "2025-01-01" "valid_to" "2026-01-01"
                            "tags" ["finance"] "source" "contract-2025"})
            t1 (get a1 "step")
            _  (call-tool! srv 10 "remember"
                           {"entity" "stripe-gateway" "attr" "fee-bps" "value" 245
                            "valid_from" "2026-01-01"
                            "tags" ["finance"] "source" "contract-2026"})
            q-25 (call-tool! srv 11 "recall" {"entity" "stripe-gateway" "on" "2025-06-15"})
            q-26 (call-tool! srv 12 "recall" {"entity" "stripe-gateway" "on" "2026-06-15"})
            q-t1 (call-tool! srv 13 "recall" {"entity" "stripe-gateway" "as_of" t1 "on" "2025-06-15"})
            tr   (call-tool! srv 14 "recall" {"kind" "transcript"})]
        (assert-eq! "ECR2 layout reported" (get a1 "layout") "paged-ranges")
        (assert-eq! "2025 effective date sees 290" (get-in q-25 ["facts" 0 "value"]) 290)
        (assert-eq! "2026 effective date sees 245" (get-in q-26 ["facts" 0 "value"]) 245)
        (assert-eq! "bitemporal (as_of t1 + on 2025-06-15) sees 290" (get-in q-t1 ["facts" 0 "value"]) 290)
        (assert (>= (get tr "cells_count") 3) "all scratchpad cells auto-recorded to .ec.org"))

      ;; 5. `inspect`: repo auto-detection + auto-index + structural node slice + warm LSP!
      (let [ts-ready? (and (:ok (ts/ensure-grammar! :ts))
                           (:ok (ts/ensure-grammar! :python))
                           (:ok (ts/ensure-grammar! :rust))
                           (:ok (ts/ensure-grammar! :json)))
            repo-idx (call-tool! srv 15 "inspect" {"scope" "repo"})
            ec-node  (call-tool! srv 151 "inspect" {"file" "sample.ec" "node" "double-it"})
            syms-rec (call-tool! srv 17 "recall" {"kind" "symbols"})
            dl-syms  (call-tool! srv 18 "recall" {"datalog" "[:find ?f ?n :where [?e :code.sym/file ?f] [?e :code.sym/name ?n]]"})]
        (assert-eq! "repo auto-detected python stack" (get-in repo-idx ["stack" "primary"]) "python")
        (assert (>= (get repo-idx "files_indexed") 4) "auto-discovered and indexed repo files")
        (assert (str/includes? (get ec-node "text") "(* x 2)") "native Enchant structural node slice returns exact body")
        (assert (>= (get syms-rec "count") 2) "recall kind=symbols lists indexed symbols")
        (assert (>= (get dl-syms "count") 2) "Datalog queries indexed symbols!")
        (when ts-ready?
          (let [ts-node (call-tool! srv 16 "inspect" {"file" "payments.ts" "node" "charge"})]
            (assert (str/includes? (get ts-node "text") "not a { brace }") "structural node slice returns exact body")
            (assert (>= (get syms-rec "count") 6) "recall kind=symbols lists polyglot symbols")
            (assert (>= (get dl-syms "count") 6) "Datalog queries indexed polyglot symbols!")
            ;; 5b. Recall kind=stats, file-filtered recall with limit/truncated, per-file imports, and wb-edges!
            (let [st-rec (call-tool! srv 187 "recall" {"kind" "stats"})
                  py-rec (call-tool! srv 188 "recall" {"kind" "symbols" "file" "billing.py" "limit" 2})
                  wb-e   (call-tool! srv 189 "scratchpad" {"code" "(vector? (wb-edges \"billing.py\"))"})
                  tq-dir (call-tool! srv 190 "inspect" {"files" ["billing.py"] "query" "ts_query"
                                                        "ts_query" "(function_definition name: (identifier) @fn)"})
                  bal-ok (call-tool! srv 191 "inspect" {"file" "sample.ec" "query" "balance"})]
              (assert-eq! "recall kind=stats ok" (get st-rec "ok") true)
              (assert (>= (get st-rec "files_count") 4) "stats reports indexed files count")
              (assert-eq! "file-filtered recall honors limit" (get py-rec "count") 2)
              (assert (>= (get py-rec "total") 3) "file-filtered recall reports total")
              (assert-eq! "file-filtered recall marks truncated?" (get py-rec "truncated?") true)
              (assert-eq! "wb-edges helper works in scratchpad" (get wb-e "value") "true")
              (assert (>= (get tq-dir "count") 1) "ts_query supports files array")
              (assert (string? (get-in tq-dir ["matches" 0 "captures_map" "fn"])) "ts_query includes captures_map")
              (assert-eq! "balance diagnostics ok on sample.ec" (get bal-ok "balanced?") true))
            ;; 5a. Dogfooded CST accuracy: TS default `{}` arrow params, one-line arrow, qualified names, search!
            (let [mh  (call-tool! srv 181 "inspect" {"file" "payments.ts" "node" "mergeHeaders"})
                  im  (call-tool! srv 182 "inspect" {"file" "payments.ts" "node" "isMergeable"})
                  rec (call-tool! srv 183 "inspect" {"file" "billing.py" "node" "Receipt.__init__"})
                  ib  (call-tool! srv 184 "inspect" {"file" "lib.rs" "node" "impl:Buffer"})
                  bf  (call-tool! srv 185 "inspect" {"file" "lib.rs" "node" "Buffer.fmt_num"})
                  sr  (call-tool! srv 186 "inspect" {"search" "compute_tax"})]
              (assert (str/includes? (get mh "text") "return { ...a, ...b };") "TS default {} param skipped cleanly")
              (assert-eq! "TS one-line arrow does not swallow next class"
                          (count (str/split-lines (get im "text"))) 1)
              (assert (str/includes? (get rec "text") "self.total = 1") "Python qualified Class.__init__ resolved!")
              (assert-eq! "Rust impl:Buffer resolved to impl block" (get-in ib ["node" "kind"]) "impl")
              (assert-eq! "Rust Buffer.fmt_num resolved via qname" (get-in bf ["node" "qname"]) "Buffer.fmt_num")
              (assert (>= (get sr "count") 1) "inspect search finds matches with enclosing symbol"))
            ;; 5a2. Tree-sitter call graph, incremental sync, and live S-expression TSQuery!
            (let [tsq (call-tool! srv 188 "inspect" {"query" "ts_query" "file" "payments.ts"
                                                     "ts_query" "(function_declaration name: (identifier) @fn)"})]
              (when (= "tree-sitter" (get ts-node "engine"))
                (assert (>= (get tsq "count") 1) "live Tree-sitter S-expression TSQuery matched TS function!")))))
        (let [idx2 (call-tool! srv 187 "inspect" {"scope" "repo"})
              imps (call-tool! srv 189 "inspect" {"query" "imports"})]
          (assert-eq! "incremental repo re-index skips all unchanged files"
                      (get idx2 "skipped_unchanged") (get repo-idx "files_indexed"))
          (assert-eq! "imports query ok" (get imps "ok") true))

      ;; 5b. Warm LSP (`ec lsp`) -> symbols + hover + references
      (let [ec-bin (cond
                     (ec.io.files/exists? "runtime/target/release/enchant-native")
                     (ec.io.files/expand-path "runtime/target/release/enchant-native" (ec.sys/cwd))
                     (ec.io.files/exists? "bin/ec")
                     (ec.io.files/expand-path "bin/ec" (ec.sys/cwd))
                     :else nil)]
        (when ec-bin
          (let [lsp-cmd [ec-bin "lsp"]
                lsp-idx (call-tool! srv 19 "inspect" {"file" "sample.ec" "lsp" lsp-cmd})
                hov     (call-tool! srv 20 "inspect" {"file" "sample.ec" "query" "hover" "lsp" lsp-cmd "line" 2 "character" 7})
                refs    (call-tool! srv 21 "inspect" {"file" "sample.ec" "query" "references" "lsp" lsp-cmd "line" 2 "character" 7})]
            (assert-eq! "warm LSP index ok" (get lsp-idx "ok") true)
            (assert-eq! "warm LSP source tag" (get lsp-idx "source") "lsp")
            (assert-eq! "warm LSP hover ok" (get hov "ok") true)
            (assert-eq! "warm LSP references ok" (get refs "ok") true))))

      ;; 6. `change`: stale basis rejected, failed verify AUTO-ROLLBACK + recorded as 'blocked', commit + diff + undo!
      (if ts-ready?
        (let [ts-b (get (call-tool! srv 22 "inspect" {"file" "payments.ts"}) "basis")
              js-b (get (call-tool! srv 23 "inspect" {"file" "config.json"}) "basis")
              py-b (get (call-tool! srv 24 "inspect" {"file" "billing.py"}) "basis")
              orig-ts (ec.io.files/read ts-file)
              orig-js (ec.io.files/read js-file)
              orig-py (ec.io.files/read py-file)
              stale-r (call-tool! srv 25 "change"
                                  {"label" "stale"
                                   "edits" [{"file" "payments.ts" "basis" "0000bad" "node" "charge"
                                             "text" "export function charge(amount: number) { return amount + 2; }"}]})
              fail-r  (call-tool! srv 26 "change"
                                  {"label" "broken-python"
                                   "verify" "auto"
                                   "edits" [{"file" "billing.py" "basis" py-b "node" "compute_tax"
                                             "text" "def compute_tax(amount):\n    return === broken"}]})]
          (assert-eq! "stale basis rejected" (get stale-r "ok") false)
          (assert-eq! "broken python blocked by auto-detected verifier" (get fail-r "ok") false)
          (assert-eq! "broken python auto-rolled back" (get fail-r "rolled_back") true)
          (assert-eq! "billing.py untouched after auto-rollback" (ec.io.files/read py-file) orig-py)
          ;; Passing multi-file edit verified by auto-detected verifier, then undone bit-for-bit
          (let [pass-r (call-tool! srv 27 "change"
                                   {"label" "bump-charge-and-retries"
                                    "verify" "auto"
                                    "edits" [{"file" "payments.ts" "basis" ts-b "node" "charge"
                                              "text" "export function charge(amount: number) { return amount + 2; }"}
                                             {"file" "config.json" "basis" js-b "node" "retries"
                                              "text" "\"retries\": 5"}]})
                chgs   (call-tool! srv 28 "recall" {"kind" "changes"})]
            (assert-eq! "passing multi-file change committed" (get pass-r "ok") true)
            (assert (str/includes? (ec.io.files/read ts-file) "amount + 2") "payments.ts updated")
            (assert (str/includes? (ec.io.files/read js-file) "\"retries\": 5") "config.json updated")
            (assert (>= (get chgs "count") 2) "both blocked and committed changes recorded in Datom!")
            (let [undo-r (call-tool! srv 29 "change" {"undo" (get pass-r "tx_id")})]
              (assert-eq! "undo succeeded" (get undo-r "ok") true)
              (assert-eq! "payments.ts bit-for-bit restored" (ec.io.files/read ts-file) orig-ts)
              (assert-eq! "config.json bit-for-bit restored" (ec.io.files/read js-file) orig-js)))
          ;; 6b. Structural insert (`after` + `append_inside`), transactional `create: true`, and zero repo pollution!
          (let [rs-b (get (call-tool! srv 291 "inspect" {"file" "lib.rs"}) "basis")
                orig-rs (ec.io.files/read (str repo-dir "/lib.rs"))
                ins-r (call-tool! srv 292 "change"
                                  {"label" "append-method-and-create-helper"
                                   "verify" "auto"
                                   "edits" [{"file" "lib.rs" "basis" rs-b
                                             "node" "impl:Buffer" "position" "append_inside"
                                             "text" "    pub fn ok() -> bool { true }"}
                                            {"file" "helper.py" "create" true
                                             "text" "def helper():\n    return 1\n"}]})]
            (assert-eq! "append_inside + create committed" (get ins-r "ok") true)
            (assert (str/includes? (ec.io.files/read (str repo-dir "/lib.rs")) "pub fn ok()") "appended inside impl Buffer")
            (assert-eq! "created helper.py exists" (ec.io.files/exists? (str repo-dir "/helper.py")) true)
            (assert-eq! "zero .enchant-cache pollution inside target repo"
                        (ec.io.files/exists? (str repo-dir "/.enchant-cache")) false)
            (let [u2 (call-tool! srv 293 "change" {"undo" (get ins-r "tx_id")})]
              (assert-eq! "undo append_inside + create ok" (get u2 "ok") true)
              (assert-eq! "lib.rs restored" (ec.io.files/read (str repo-dir "/lib.rs")) orig-rs)
              (assert-eq! "created helper.py deleted on undo" (ec.io.files/exists? (str repo-dir "/helper.py")) false)))
          ;; 6c. Pillar 2 (Speculative competing candidates + promote='best') & Pillar 5 (Human Approval Gate)!
          (let [py-b2 (get (call-tool! srv 294 "inspect" {"file" "billing.py"}) "basis")
                spec-r (call-tool! srv 295 "change"
                                   {"label" "speculate-tax-rate"
                                    "verify" "auto"
                                    "promote" "best"
                                    "candidates"
                                    [{"label" "bad-syntax"
                                      "edits" [{"file" "billing.py" "basis" py-b2 "node" "compute_tax"
                                                "text" "def compute_tax(:\n    return ==="}]}
                                     {"label" "good-tax"
                                      "edits" [{"file" "billing.py" "basis" py-b2 "node" "compute_tax"
                                                "text" "def compute_tax(amount):\n    return amount * 3"}]}]})]
            (assert-eq! "speculation winner promoted" (get spec-r "winner") "good-tax")
            (assert (str/includes? (ec.io.files/read py-file) "amount * 3") "promoted candidate applied")
            (call-tool! srv 296 "change" {"undo" (get-in spec-r ["promoted" "tx_id"])})
            (assert-eq! "billing.py restored after speculation undo" (ec.io.files/read py-file) orig-py)
            (let [apr-r (call-tool! srv 297 "change"
                                    {"label" "gated-tax-edit"
                                     "require_approval" true
                                     "verify" "auto"
                                     "edits" [{"file" "billing.py" "basis" py-b2 "node" "compute_tax"
                                               "text" "def compute_tax(amount):\n    return amount * 4"}]})]
              (assert-eq! "gated change awaits approval" (get apr-r "status") "pending-approval")
              (assert (string? (get apr-r "review_token")) "dev.review issued cryptographic review_token")
              (assert (string? (get apr-r "review_digest")) "dev.review issued candidate digest")
              (assert-eq! "disk untouched while awaiting approval" (ec.io.files/read py-file) orig-py)
              (let [app-r (call-tool! srv 298 "change" {"approve" (get apr-r "tx_id")})]
                (assert-eq! "approved change applied" (get app-r "ok") true)
                (assert-eq! "approval returned matching review_token" (get app-r "review_token") (get apr-r "review_token"))
                (assert (str/includes? (ec.io.files/read py-file) "amount * 4") "approved edit on disk")
                (call-tool! srv 299 "change" {"undo" (get apr-r "tx_id")})
                (assert-eq! "billing.py restored after approved undo" (ec.io.files/read py-file) orig-py)))))
        ;; Without libtree-sitter (minimal CI runners), exercise full structural change/undo/approval on native Enchant!
        (let [ec-b (get (call-tool! srv 22 "inspect" {"file" "sample.ec"}) "basis")
              orig-ec (ec.io.files/read ec-file)
              stale-r (call-tool! srv 25 "change"
                                  {"label" "stale"
                                   "edits" [{"file" "sample.ec" "basis" "0000bad" "node" "double-it"
                                             "text" "(defn double-it [x] (* x 3))"}]})
              pass-r  (call-tool! srv 27 "change"
                                  {"label" "triple-it"
                                   "edits" [{"file" "sample.ec" "basis" ec-b "node" "double-it"
                                             "text" "(defn double-it [x] (* x 3))"}]})]
          (assert-eq! "stale basis rejected" (get stale-r "ok") false)
          (assert-eq! "native Enchant structural change committed" (get pass-r "ok") true)
          (assert (str/includes? (ec.io.files/read ec-file) "(* x 3)") "sample.ec updated")
          (let [undo-r (call-tool! srv 29 "change" {"undo" (get pass-r "tx_id")})]
            (assert-eq! "undo succeeded" (get undo-r "ok") true)
            (assert-eq! "sample.ec bit-for-bit restored" (ec.io.files/read ec-file) orig-ec))))

      ;; 7. `verify`: exact optimal partition (makespan=6, beating LPT's 7), certified proof, uKanren!
      (let [opt-p (call-tool! srv 30 "verify" {"mode" "optimize" "bins" 2 "weights" [3 3 2 2 2]})
            prf-p (call-tool! srv 31 "verify"
                              {"mode" "prove"
                               "statement" "{:vars {:admin :bool :mfa :bool :allow :bool} :assumptions [(=> allow (and admin mfa)) allow] :goal mfa}"})
            src-p (call-tool! srv 32 "verify"
                              {"mode" "search"
                               "code" "(run 5 q (conde [(=== q :a)] [(=== q :b)]))"})]
        (assert-eq! "exact optimize optimality" (get opt-p "optimality") "exact")
        (assert-eq! "exact optimize makespan=6" (get opt-p "makespan") 6)
        (assert-eq! "certified proof ok" (get prf-p "ok") true)
        (assert-eq! "uKanren search found 2" (get src-p "count") 2))

      ;; 8. `board`: human-first live UI (ISO dates, diffs, blocked shield, Show formula toggle!)
      (let [vw (call-tool! srv 33 "board" {"host" "127.0.0.1" "port" 0})
            url (get vw "url")
            sess (:session @(:view-handle (:workbench srv)))
            r-home (ec.http/request {:method "GET" :url url :timeout-ms 2000})
            pin-file (if ts-ready? "billing.py" "sample.ec")
            pin-sym  (if ts-ready? "compute_tax" "double-it")]
        (assert-eq! "board started" (get vw "ok") true)
        (assert-eq! "overview HTTP 200" (:status r-home) 200)
        (assert (str/includes? (:body r-home) "acme-shop Workbench") "renders plain-English repo title")
        (when ts-ready?
          (assert (str/includes? (:body r-home) "1 blocked") "surfaces auto-blocked safety count"))
        ;; Pillar 4 & 5: Human pin from browser UI immediately whispers on agent `inspect`!
        (live/dispatch! sess [:wb/pin-draft "Never change signature"])
        (live/dispatch! sess [:wb/pin-submit pin-sym])
        (let [sl-wh (call-tool! srv 331 "inspect" {"file" pin-file "node" pin-sym})]
          (assert-eq! "UI human pin whispered first on inspect"
                      (get-in sl-wh ["whispers" 0 "value"]) "Never change signature"))
        (live/dispatch! sess [:wb/tab :txs])
        (let [r-tx (ec.http/request {:method "GET" :url url :timeout-ms 2000})]
          (when ts-ready?
            (assert (str/includes? (:body r-tx) "Blocked · Auto-Rolled Back") "Changes tab shows blocked shield"))
          (assert (str/includes? (:body r-tx) "@@ line") "Changes tab renders unified diff"))
        (live/dispatch! sess [:wb/tab :memory])
        (let [r-mem (ec.http/request {:method "GET" :url url :timeout-ms 2000})]
          (assert (str/includes? (:body r-mem) "2025-01-01") "Knowledge tab formats human ISO dates!"))
        (live/dispatch! sess [:wb/tab :transcript])
        (let [r-tr1 (ec.http/request {:method "GET" :url url :timeout-ms 2000})]
          (assert (str/includes? (:body r-tr1) "Show formula") "Audit Log leads with results and hides formula by default")
          (assert (str/includes? (:body r-tr1) "captured-not-leaked") "Audit Log shows result output"))
        (live/dispatch! sess [:wb/toggle-formula "c1"])
        (let [r-tr2 (ec.http/request {:method "GET" :url url :timeout-ms 2000})]
          (assert (str/includes? (:body r-tr2) "Hide formula") "Formula toggle expands code cleanly"))
        (let [st (call-tool! srv 34 "board" {"stop" true})]
          (assert-eq! "board stopped cleanly" (get st "stopped") true)))

      ;; 9. Zero-link Nix tool resolver check (pure data, no side effects)
      (assert-eq! "format-date-ms civil conversion" (wb-view/format-date-ms 1735689600000) "2025-01-01")
      (when (wb-env/nix-available?)
        (let [res (wb-env/resolve-tool repo-dir "definitely-not-on-path-xyz" ["cargo" "rustc"] {:allow-nix? true})]
          (assert-eq! "Nix fallback source" (:source res) :nix)
          (assert-eq! "Nix argv shape" (first (:argv res)) "nix")
          (assert-eq! "Nix multi-package bundle" (:nix-pkgs res) ["cargo" "rustc"])))

      ;; Queue one pending dev.review approval before shutdown to verify restart durability!
      (let [tgt-file (if ts-ready? "billing.py" "sample.ec")
            tgt-path (if ts-ready? py-file ec-file)
            tgt-node (if ts-ready? "compute_tax" "double-it")
            tgt-text (if ts-ready? "def compute_tax(amount):\n    return amount * 9" "(defn double-it [x] (* x 9))")
            tgt-mark (if ts-ready? "amount * 9" "(* x 9)")
            tgt-b    (get (call-tool! srv 341 "inspect" {"file" tgt-file}) "basis")
            orig-tgt (ec.io.files/read tgt-path)
            pending-r (call-tool! srv 342 "change"
                                  {"label" "durable-review-across-restart"
                                   "require_approval" true
                                   "edits" [{"file" tgt-file "basis" tgt-b "node" tgt-node
                                             "text" tgt-text}]})]
        (assert-eq! "pre-restart review pending" (get pending-r "status") "pending-approval")
        (mcp/close-server! srv)

        ;; 10. Verify ECR2 durable store & dev.review approval survived full server restart!
        (let [srv2 (mcp/new-server repo-dir {:workbench? true :dir mem-dir})]
          (try
            (let [q (call-tool! srv2 35 "recall" {"entity" "stripe-gateway" "on" "2026-06-15"})
                  app2 (call-tool! srv2 36 "change" {"approve" (get pending-r "tx_id")})]
              (assert-eq! "ECR2 persisted bitemporal fact across restart!" (get q "count") 1)
              (assert-eq! "persisted value=245" (get-in q ["facts" 0 "value"]) 245)
              (assert-eq! "dev.review approval succeeded after full server restart!" (get app2 "ok") true)
              (assert-eq! "dev.review token matched across restart" (get app2 "review_token") (get pending-r "review_token"))
              (assert (str/includes? (ec.io.files/read tgt-path) tgt-mark) "post-restart approved edit on disk")
              (call-tool! srv2 37 "change" {"undo" (get pending-r "tx_id")})
              (assert-eq! "file restored after post-restart undo" (ec.io.files/read tgt-path) orig-tgt))
            (finally
              (mcp/close-server! srv2))))))
      (finally
        (mcp/close-server! srv)
        (ec.io.files/rm-rf tmp-dir)))))

(ec.os/poll [] 100)
(assert-eq! "zero leaked child processes" (ec.kvm/spawned-count) 0)
(println "ALL domain-first Enchanted workbench tests passed!")
:ok
