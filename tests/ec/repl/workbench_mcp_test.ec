;; tests/ec/repl/workbench_mcp_test.ec — End-to-end tests for sublimated
;; `ec mcp --workbench` unified into `dev.mcp.server` + `dev.source.polyglot`.

(ns ec.repl.workbench-mcp-test
  (:require [clojure.string :as str]
            [dev.mcp.server :as mcp]
            [dev.mcp.workbench :as wb]
            [dev.source.polyglot :as poly]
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

(let [tmp-dir (str "/tmp/ec-wb-subl-" (ec.sys/pid) "-" (ec.sys/unique-id))
      repo-dir (str tmp-dir "/ts-repo")
      mem-dir (str tmp-dir "/mem")
      ts-file (str repo-dir "/payments.ts")
      py-file (str repo-dir "/billing.py")
      js-file (str repo-dir "/config.json")
      ec-file (str repo-dir "/sample.ec")]
  (ec.io.files/mkdir-p repo-dir)
  (ec.io.files/write ts-file
                     (str "// brace in comment: { }\n"
                          "export function charge(amount: number) {\n"
                          "  const note = \"not a { brace }\";\n"
                          "  return amount + 1;\n"
                          "}\n\n"
                          "export class Ledger {\n"
                          "  total() { return 0; }\n"
                          "}\n"))
  (ec.io.files/write py-file
                     (str "def compute_tax(amount):\n"
                          "    return amount * 2\n\n"
                          "class Invoice:\n"
                          "    pass\n"))
  (ec.io.files/write js-file
                     "{\n  \"service\": \"payments\",\n  \"retries\": 3\n}\n")
  (ec.io.files/write ec-file
                     "(ns sample)\n(defn double-it [x] (* x 2))\n")

  (let [srv (mcp/new-server repo-dir {:workbench? true :dir mem-dir})]
    (try
      ;; 1. Unified dev.mcp.server handshake & tool surface
      (let [init (rpc! srv 1 "initialize" {"protocolVersion" "2024-11-05"})
            tl   (rpc! srv 2 "tools/list" nil)
            names (set (map #(get % "name") (get-in tl ["result" "tools"])))]
        (assert-eq! "server name" (get-in init ["result" "serverInfo" "name"]) "enchant-workbench-mcp")
        (assert (str/includes? (get-in init ["result" "instructions"]) "wb_code")
                "instructions describe wb_code")
        (assert (contains? names "enchant_repl_eval") "exposes unified enchant_repl_eval")
        (assert (contains? names "enchant_repl_debug") "exposes CL/Smalltalk debugger")
        (assert (contains? names "enchant_repl_fork") "exposes capability-sealed fork")
        (assert (contains? names "wb_code") "exposes wb_code")
        (assert (contains? names "wb_memory") "exposes wb_memory")
        (assert (contains? names "wb_reason") "exposes wb_reason"))

      ;; 2. Captured stdout, safe *1 on lists, exact math, AND live #json/#d/#time reader literals!
      (let [e1 (call-tool! srv 3 "enchant_repl_eval"
                           {"code" "(println \"captured-not-leaked\") (list 1 2 3)"})
            e2 (call-tool! srv 4 "enchant_repl_eval"
                           {"code" "(count *1)"})
            e3 (call-tool! srv 5 "enchant_repl_eval"
                           {"code" "(let [j #json|{\"k\":42}| t #time\"2026-06-15\" q #d[:find ?e :where [?e :wb.fact/id _]]] [(get j \"k\") (int? (:from t)) (vector? q)])"})]
        (assert-eq! "eval captured ok" (get e1 "ok") true)
        (assert (str/includes? (get e1 "out") "captured-not-leaked") "stdout captured instead of corrupting JSON-RPC")
        (assert-eq! "safe *1 bound list cleanly" (get e2 "value") "3")
        (assert-eq! "live #json/#time/#d reader literals work in REPL eval!" (get e3 "value") "[42 true true]"))

      ;; 3. Fail-closed TenantCaps on enchant_repl_fork (no side effects!)
      (let [f-ok   (call-tool! srv 6 "enchant_repl_fork" {"code" "(+ 20 22)"})
            f-cmd  (call-tool! srv 7 "enchant_repl_fork" {"code" "(sh \"true\")"})
            f-fs   (call-tool! srv 8 "enchant_repl_fork" {"code" (str "(spit " (pr-str (str repo-dir "/nope.txt")) " \"x\")")})]
        (assert-eq! "pure fork succeeds" (get-in f-ok ["result" "value"]) 42)
        (assert-eq! "fork denies shell command via TenantCaps" (get-in f-cmd ["result" "ok"]) false)
        (assert (str/includes? (str (get-in f-cmd ["result" "error"])) "capability-denied")
                "fork cmd failure is :capability-denied")
        (assert-eq! "fork denies disk write via TenantCaps" (get-in f-fs ["result" "ok"]) false)
        (assert-eq! "fork did not create file on disk" (ec.io.files/exists? (str repo-dir "/nope.txt")) false))

      ;; 4. Auto-recorded living `.ec.org` session transcript!
      (let [tr (call-tool! srv 9 "wb_memory" {"action" "transcript"})]
        (assert-eq! "transcript ok" (get tr "ok") true)
        (assert (>= (get tr "cells_count") 3) "all REPL evals auto-recorded into .ec.org transcript")
        (assert (ec.io.files/exists? (get tr "path")) "session.ec.org written to disk"))

      ;; 5. True ECR2 (:paged-ranges) + true bitemporal valid-time + as-of time-travel!
      (let [a1 (call-tool! srv 10 "wb_memory"
                           {"action" "assert"
                            "entity" "pricing" "attr" "tier-a" "value" 100
                            "valid_from" 1000 "valid_to" 2000})
            t1 (get a1 "basis_t")
            a2 (call-tool! srv 11 "wb_memory"
                           {"action" "assert"
                            "entity" "pricing" "attr" "tier-a" "value" 150
                            "valid_from" 2000})
            q-v1 (call-tool! srv 12 "wb_memory" {"action" "query" "entity" "pricing" "valid_at" 1500})
            q-v2 (call-tool! srv 13 "wb_memory" {"action" "query" "entity" "pricing" "valid_at" 2500})
            q-t1 (call-tool! srv 14 "wb_memory" {"action" "query" "entity" "pricing" "as_of" t1 "valid_at" 1500})]
        (assert-eq! "ECR2 layout reported" (get a1 "layout") "paged-ranges")
        (assert-eq! "valid_at 1500 sees 100" (get-in q-v1 ["facts" 0 "value"]) 100)
        (assert-eq! "valid_at 2500 sees 150" (get-in q-v2 ["facts" 0 "value"]) 150)
        (assert-eq! "bitemporal (as_of t1 + valid_at 1500) sees 100" (get-in q-t1 ["facts" 0 "value"]) 100))

      ;; 6. Polyglot lossless CST (`wb_code` tree + node slice & index) on TS, Python, JSON
      (let [ts-tree (call-tool! srv 15 "wb_code" {"action" "tree" "file" "payments.ts"})
            ts-node (call-tool! srv 151 "wb_code" {"action" "tree" "file" "payments.ts" "node" "charge"})
            py-tree (call-tool! srv 16 "wb_code" {"action" "tree" "file" "billing.py"})
            js-tree (call-tool! srv 17 "wb_code" {"action" "tree" "file" "config.json"})
            idx-cst (call-tool! srv 18 "wb_code" {"action" "index" "files" ["payments.ts" "billing.py" "config.json"]})
            dl-syms (call-tool! srv 19 "wb_memory"
                                {"action" "query"
                                 "query" "[:find ?f ?n :where [?e :code.sym/file ?f] [?e :code.sym/name ?n]]"})]
        (assert-eq! "TS tree balanced despite braces in strings/comments" (get ts-tree "balanced?") true)
        (assert (str/includes? (get ts-node "text") "not a { brace }") "structural node slice returns exact body")
        (assert-eq! "TS outline names" (set (map #(get % "name") (get ts-tree "outline"))) #{"charge" "Ledger"})
        (assert-eq! "Python outline names" (set (map #(get % "name") (get py-tree "outline"))) #{"compute_tax" "Invoice"})
        (assert-eq! "JSON outline keys" (set (map #(get % "name") (get js-tree "outline"))) #{"service" "retries"})
        (assert-eq! "CST indexed 6 symbols into Datom" (get idx-cst "symbols_total") 6)
        (assert (>= (get dl-syms "count") 6) "Datalog queries indexed polyglot symbols!"))

      ;; 6b. Warm persistent LSP client over stdio (`ec lsp`) -> Datom code graph + hover + references!
      (let [ec-bin (cond
                     (ec.io.files/exists? "runtime/target/release/enchant-native")
                     (ec.io.files/expand-path "runtime/target/release/enchant-native" (ec.sys/cwd))
                     (ec.io.files/exists? "bin/ec")
                     (ec.io.files/expand-path "bin/ec" (ec.sys/cwd))
                     :else nil)]
        (when ec-bin
          (let [lsp-cmd [ec-bin "lsp"]
                lsp-idx (call-tool! srv 20 "wb_code"
                                    {"action" "index" "file" "sample.ec" "lsp_cmd" lsp-cmd})
                hov     (call-tool! srv 201 "wb_code"
                                    {"action" "hover" "file" "sample.ec" "lsp_cmd" lsp-cmd "line" 2 "character" 7})
                refs    (call-tool! srv 202 "wb_code"
                                    {"action" "references" "file" "sample.ec" "lsp_cmd" lsp-cmd "line" 2 "character" 7})]
            (assert-eq! "warm LSP index ok" (get lsp-idx "ok") true)
            (assert-eq! "warm LSP source tag" (get-in lsp-idx ["files" 0 "source"]) "lsp")
            (assert-eq! "warm LSP reused session" (get-in lsp-idx ["files" 0 "warm?"]) true)
            (assert (>= (get lsp-idx "symbols_total") 1) "warm LSP extracted symbols into Datom")
            (assert-eq! "warm LSP hover ok" (get hov "ok") true)
            (assert-eq! "warm LSP references ok" (get refs "ok") true))))

      ;; 7. Atomic multi-file `wb_code` tx: stale basis rejected, failed verify AUTO-ROLLBACK, pass + undo!
      (let [ts-b (get (call-tool! srv 21 "wb_code" {"action" "tree" "file" "payments.ts"}) "basis")
            js-b (get (call-tool! srv 22 "wb_code" {"action" "tree" "file" "config.json"}) "basis")
            orig-ts (ec.io.files/read ts-file)
            orig-js (ec.io.files/read js-file)
            ;; 7a. Stale basis refused
            stale-r (call-tool! srv 23 "wb_code"
                                {"action" "tx" "label" "stale-test"
                                 "edits" [{"file" "payments.ts" "basis" "0000bad" "node" "charge"
                                           "text" "export function charge(amount: number) { return amount + 2; }"}]})
            ;; 7b. Unbalanced edit refused before touching disk
            unbal-r (call-tool! srv 24 "wb_code"
                                {"action" "tx" "label" "unbal-test"
                                 "edits" [{"file" "payments.ts" "basis" ts-b "node" "charge"
                                           "text" "export function charge(amount: number) { return amount + 2;"}]})
            ;; 7c. Failing verify gate AUTOMATICALLY rolls back BOTH files bit-for-bit!
            fail-r  (call-tool! srv 25 "wb_code"
                                {"action" "tx" "label" "fail-gate"
                                 "verify" ["false"]
                                 "edits" [{"file" "payments.ts" "basis" ts-b "node" "charge"
                                           "text" "export function charge(amount: number) { return amount + 99; }"}
                                          {"file" "config.json" "basis" js-b "node" "retries"
                                           "text" "\"retries\": 9"}]})]
        (assert-eq! "stale basis rejected" (get stale-r "ok") false)
        (assert-eq! "unbalanced TS edit rejected" (get unbal-r "ok") false)
        (assert-eq! "failed verify returned ok=false" (get fail-r "ok") false)
        (assert-eq! "failed verify auto-rolled back" (get fail-r "rolled_back") true)
        (assert-eq! "payments.ts unchanged after auto-rollback" (ec.io.files/read ts-file) orig-ts)
        (assert-eq! "config.json unchanged after auto-rollback" (ec.io.files/read js-file) orig-js)
        ;; 7d. Passing verify gate runs in workspace root (:cd) and commits BOTH files atomically!
        (let [pass-r (call-tool! srv 26 "wb_code"
                                 {"action" "tx" "label" "bump-charge-and-retries"
                                  "verify" ["test" "-f" "payments.ts"]
                                  "edits" [{"file" "payments.ts" "basis" ts-b "node" "charge"
                                            "text" "export function charge(amount: number) { return amount + 2; }"}
                                           {"file" "config.json" "basis" js-b "node" "retries"
                                            "text" "\"retries\": 5"}]})]
          (assert-eq! "passing tx committed" (get pass-r "ok") true)
          (assert (str/includes? (ec.io.files/read ts-file) "amount + 2") "payments.ts updated atomically")
          (assert (str/includes? (ec.io.files/read js-file) "\"retries\": 5") "config.json updated atomically")
          (let [undo-r (call-tool! srv 27 "wb_code" {"action" "undo" "tx_id" (get pass-r "tx_id")})]
            (assert-eq! (str "undo succeeded (" (pr-str undo-r) ")") (get undo-r "ok") true)
            (assert-eq! "payments.ts bit-for-bit restored" (ec.io.files/read ts-file) orig-ts)
            (assert-eq! "config.json bit-for-bit restored" (ec.io.files/read js-file) orig-js))))

      ;; 8. Honest `wb_reason`: exact optimal partition (beating greedy LPT!), certified proof, uKanren!
      (let [opt-p (call-tool! srv 28 "wb_reason" {"mode" "partition" "bins" 2 "weights" [3 3 2 2 2]})
            prf-p (call-tool! srv 29 "wb_reason"
                              {"mode" "prove"
                               "statement" "{:vars {:admin :bool :mfa :bool :allow :bool} :assumptions [(=> allow (and admin mfa)) allow] :goal mfa}"})
            src-p (call-tool! srv 30 "wb_reason"
                              {"mode" "search"
                               "code" "(run 5 q (conde [(=== q :a)] [(=== q :b)]))"})]
        (assert-eq! "exact partition optimality" (get opt-p "optimality") "exact")
        (assert-eq! "exact partition makespan=6 (LPT would get 7!)" (get opt-p "makespan") 6)
        (assert-eq! "certified proof ok" (get prf-p "ok") true)
        (assert-eq! "uKanren search found 2" (get src-p "count") 2))

      ;; 9. Live interactive `ui.render.portable` Workbench View (SSR + live event dispatch + time-travel!)
      (let [vw (call-tool! srv 301 "wb_memory" {"action" "view" "host" "127.0.0.1" "port" 0})
            url (get vw "url")
            sess (:session @(:view-handle (:workbench srv)))
            r-home (ec.http/request {:method "GET" :url url :timeout-ms 2000})]
        (assert-eq! "live workbench view started" (get vw "ok") true)
        (assert-eq! (str "overview HTTP 200 (" (:body r-home) ")") (:status r-home) 200)
        (assert (str/includes? (:body r-home) "Enchant Polyglot Workbench") "renders workbench title")
        ;; Drive tabs, clickable symbol source inspection, live filtering, and 2D bitemporal time-travel!
        (live/dispatch! sess [:wb/tab :code])
        (let [r-code (ec.http/request {:method "GET" :url url :timeout-ms 2000})]
          (assert (str/includes? (:body r-code) "payments.ts") "Code tab shows payments.ts")
          (assert (str/includes? (:body r-code) "billing.py") "Code tab shows billing.py"))
        (live/dispatch! sess [:wb/select-sym "payments.ts#charge#2"])
        (let [r-sel (ec.http/request {:method "GET" :url url :timeout-ms 2000})]
          (assert (str/includes? (:body r-sel) "not a { brace }") "Clicking symbol renders inline source preview"))
        (live/dispatch! sess [:wb/filter "payments"])
        (let [r-filt (ec.http/request {:method "GET" :url url :timeout-ms 2000})]
          (assert (str/includes? (:body r-filt) "payments.ts") "Filter keeps payments.ts")
          (assert (not (str/includes? (:body r-filt) "billing.py")) "Filter hides billing.py"))
        (live/dispatch! sess [:wb/filter ""])
        (live/dispatch! sess [:wb/tab :memory])
        (live/dispatch! sess [:wb/valid-at 1500])
        (let [r-vt (ec.http/request {:method "GET" :url url :timeout-ms 2000})]
          (assert (str/includes? (:body r-vt) "valid-at=1500") "Valid-time slice indicator renders")
          (assert (str/includes? (:body r-vt) "100") "Valid-time slice shows 100"))
        (live/dispatch! sess [:wb/time-step -1])
        (let [r-tt (ec.http/request {:method "GET" :url url :timeout-ms 2000})]
          (assert (str/includes? (:body r-tt) "TIME-TRAVEL") "Time-travel indicator renders on step back"))
        (live/dispatch! sess [:wb/tab :transcript])
        (let [r-tr (ec.http/request {:method "GET" :url url :timeout-ms 2000})]
          (assert (str/includes? (:body r-tr) "captured-not-leaked") "Transcript tab renders living .ec.org cells")
          (assert (str/includes? (:body r-tr) "#+RESULTS: c1") "Transcript tab renders #+RESULTS: output"))
        (let [st (call-tool! srv 302 "wb_memory" {"action" "view" "stop" true})]
          (assert-eq! "live view stopped cleanly" (get st "stopped") true)))

      (mcp/close-server! srv)

      ;; 10. Verify ECR2 durable store persisted across restart!
      (let [srv2 (mcp/new-server repo-dir {:workbench? true :dir mem-dir})]
        (try
          (let [q (call-tool! srv2 31 "wb_memory" {"action" "query" "entity" "pricing" "valid_at" 2500})]
            (assert-eq! "ECR2 persisted bitemporal fact across restart!" (get q "count") 1)
            (assert-eq! "persisted value=150" (get-in q ["facts" 0 "value"]) 150))
          (finally
            (mcp/close-server! srv2))))
      (finally
        (mcp/close-server! srv)
        (ec.io.files/rm-rf tmp-dir)))))

(ec.os/poll [] 100)
(assert-eq! "zero leaked child processes" (ec.kvm/spawned-count) 0)
(println "ALL sublimated ec mcp --workbench tests passed!")
:ok
