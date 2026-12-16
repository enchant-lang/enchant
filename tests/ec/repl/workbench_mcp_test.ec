;; tests/ec/repl/workbench_mcp_test.ec — End-to-end tests for `ec mcp --workbench`
;; (`dev.mcp.workbench`): JSON-RPC 2.0 handshake, persistent & isolated `wb_eval`,
;; durable ECR2 bitemporal Datom working memory (`wb_memory_assert` / `wb_memory_query`),
;; uKanren + certified `logic.proof` solver (`wb_solve`), KVM microVM sandbox with
;; snapshot/restore (`wb_sandbox`), executable `.ec.org` notebooks (`wb_notebook`),
;; and live local HTTP browser dashboard (`wb_ui_preview`).

(ns ec.repl.workbench-mcp-test
  (:require [clojure.string :as str]
            [dev.mcp.workbench :as wb]))

(defn- assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(defn- rpc! [srv id method params]
  (let [req (ec.data.json/encode (cond-> {"jsonrpc" "2.0" "id" id "method" method}
                                   (some? params) (assoc "params" params)))
        raw (wb/handle-jsonrpc! srv req)]
    (ec.data.json/decode raw)))

(defn- call-wb! [srv id tool-name args]
  (let [resp (rpc! srv id "tools/call" {"name" tool-name "arguments" args})
        txt (get-in resp ["result" "content" 0 "text"])]
    (ec.data.json/decode txt)))

(let [tmp-dir (str "/tmp/ec-wb-test-" (ec.sys/pid) "-" (ec.sys/unique-id))
      nb-file (str tmp-dir "/report.ec.org")
      srv (wb/new-workbench "/tmp/non-enchant-repo" {:dir (str tmp-dir "/mem")})]
  (try
    ;; 1. MCP JSON-RPC 2.0 handshake & tool discovery
    (let [init (rpc! srv 1 "initialize" {"protocolVersion" "2024-11-05"})
          tl   (rpc! srv 2 "tools/list" nil)
          tool-names (set (map #(get % "name") (get-in tl ["result" "tools"])))]
      (assert-eq! "server name" (get-in init ["result" "serverInfo" "name"]) "enchant-workbench-mcp")
      (assert (str/includes? (get-in init ["result" "instructions"]) "wb_eval")
              "instructions describe workbench")
      (assert-eq! "7 workbench tools exposed"
                  tool-names
                  #{"wb_eval" "wb_memory_assert" "wb_memory_query"
                    "wb_solve" "wb_sandbox" "wb_notebook" "wb_ui_preview"}))

    ;; 2. Persistent scratchpad `wb_eval` + exact math + isolated Realm fork
    (let [e1 (call-wb! srv 3 "wb_eval" {"code" "(def budget 1000000000000000000000N) (+ budget 42N)"})
          e2 (call-wb! srv 4 "wb_eval" {"code" "(* 2N budget)"})
          e3 (call-wb! srv 5 "wb_eval" {"code" "(def leaked-var 999) (+ 1 2)" "isolated" true})]
      (assert-eq! "wb_eval exact BigInt" (get e1 "ok") true)
      (assert-eq! "wb_eval BigInt value" (get e1 "value") "1000000000000000000042N")
      (assert-eq! "wb_eval persisted def across turns" (get e2 "value") "2000000000000000000000N")
      (assert-eq! "isolated eval succeeded" (get e3 "value") "3")
      (assert-eq! "isolated flag reported" (get e3 "isolated") true))

    ;; 3. Durable ECR2 bitemporal Datom working memory + Datalog + as_of time-travel
    (let [a1 (call-wb! srv 6 "wb_memory_assert"
                       {"facts" [{"entity" "billing-api" "attr" "owner" "value" "payments-team"
                                  "tags" ["arch" "ts"] "source" "CODEOWNERS"}
                                 {"entity" "billing-api" "attr" "latency-ms" "value" 45
                                  "tags" ["perf"] "source" "datadog"}]})
          t1 (get a1 "basis_t")
          _  (call-wb! srv 7 "wb_memory_assert"
                       {"entity" "auth-proxy" "attr" "owner" "value" "security-team"
                        "tags" ["arch" "go"] "source" "README.md"})
          q-filter (call-wb! srv 8 "wb_memory_query" {"tag" "arch"})
          q-search (call-wb! srv 9 "wb_memory_query" {"search" "payments"})
          q-as-of  (call-wb! srv 10 "wb_memory_query" {"as_of" t1})
          q-dl     (call-wb! srv 11 "wb_memory_query"
                             {"query" "[:find ?e ?v :where [?id :wb.fact/entity ?e] [?id :wb.fact/attr \"owner\"] [?id :wb.fact/value ?v]]"})]
      (assert-eq! "asserted 2 initial facts" (get a1 "count") 2)
      (assert-eq! "tag filter finds both arch facts" (get q-filter "count") 2)
      (assert-eq! "search finds payments-team" (get q-search "count") 1)
      (assert-eq! "as_of t1 time-travel sees only 2 facts" (get q-as-of "count") 2)
      (assert-eq! "raw Datalog join finds both owners" (get q-dl "count") 2))

    ;; 4. Constraint solver (`logic` uKanren) + certified theorem prover (`logic.proof`)
    (let [s1 (call-wb! srv 12 "wb_solve"
                       {"mode" "search"
                        "code" "(run 5 q (fresh [a b] (conde [(== a :alice)] [(== a :bob)]) (conde [(== b :day)] [(== b :night)]) (== q [a b])))"})
          p1 (call-wb! srv 13 "wb_solve"
                       {"mode" "prove"
                        "statement" "{:vars {:admin :bool :mfa :bool :allow :bool} :assumptions [(=> allow (and admin mfa)) allow] :goal mfa}"})
          p2 (call-wb! srv 131 "wb_solve"
                       {"mode" "prove"
                        "statement" "{:vars {:admin :bool :mfa :bool :allow :bool} :assumptions [(=> allow (and admin mfa))] :goal mfa}"})]
      (assert-eq! "uKanren search ok" (get s1 "ok") true)
      (assert-eq! "uKanren found all 4 shift pairs" (get s1 "count") 4)
      (assert-eq! "logic.proof certified RBAC/MFA policy" (get p1 "ok") true)
      (assert-eq! "logic.proof status checked" (get p1 "status") "checked")
      (assert-eq! "unprovable policy rejected honestly" (get p2 "ok") false))

    ;; 5. Executable living `.ec.org` notebook (`wb_notebook`)
    (let [org-doc (str "#+title: Vendor Cost Analysis\n\n"
                       "* Monthly Total\n\n"
                       "#+begin_src enchant\n"
                       "(def seats 25)\n"
                       "(def unit-price 19.50M)\n"
                       "(* seats unit-price)\n"
                       "#+end_src\n\n"
                       "* Budget Assertion\n\n"
                       "#+begin_src enchant\n"
                       "(assert (< (* seats unit-price) 500.00M))\n"
                       ":within-budget\n"
                       "#+end_src\n")
          nb (call-wb! srv 14 "wb_notebook" {"action" "create" "file" nb-file "content" org-doc})]
      (assert-eq! "notebook ran cleanly" (get nb "ok") true)
      (assert-eq! "notebook ran 2 cells" (get nb "cells_total") 2)
      (assert-eq! "cell 0 exact decimal math" (get-in nb ["results" 0 "value"]) "487.50M")
      (assert-eq! "cell 1 assertion passed" (get-in nb ["results" 1 "value"]) ":within-budget"))

    ;; 6. Live local browser dashboard (`wb_ui_preview`) served over real HTTP!
    (let [ui (call-wb! srv 15 "wb_ui_preview" {"title" "Repo Architecture Facts"
                                               "memory_filter" {"tag" "arch"}})
          url (get ui "url")
          resp (ec.http/request {:method "GET" :url url :timeout-ms 2000})]
      (assert-eq! "ui preview ok" (get ui "ok") true)
      (assert-eq! "ui preview rendered 2 rows" (get ui "rows_count") 2)
      (assert-eq! "dashboard HTTP 200" (:status resp) 200)
      (assert (str/includes? (:body resp) "billing-api") "dashboard HTML includes Datom fact"))

    ;; 7. Hardware-isolated KVM microVM sandbox (`wb_sandbox`): snapshot + undo!
    (let [caps (call-wb! srv 16 "wb_sandbox" {"action" "capabilities"})]
      (assert-eq! "capabilities returned ok" (get caps "ok") true)
      (if (get caps "ecvm_ready?")
        (let [r1 (call-wb! srv 17 "wb_sandbox" {"action" "exec" "cmd" "echo clean-v1 > /tmp/state.txt && uname -s"})
              sn (call-wb! srv 18 "wb_sandbox" {"action" "snapshot"})
              _  (call-wb! srv 19 "wb_sandbox" {"action" "exec" "cmd" "echo CORRUPTED > /tmp/state.txt && cat /tmp/state.txt"})
              rs (call-wb! srv 20 "wb_sandbox" {"action" "restore"})
              r2 (call-wb! srv 21 "wb_sandbox" {"action" "exec" "cmd" "cat /tmp/state.txt"})
              st (call-wb! srv 22 "wb_sandbox" {"action" "stop"})]
          (assert-eq! "KVM sandbox ran Linux" (get r1 "output") "Linux")
          (assert-eq! "KVM snapshot ok" (get sn "ok") true)
          (assert-eq! "KVM restore ok" (get rs "ok") true)
          (assert-eq! "KVM restore undid guest mutation!" (get r2 "output") "clean-v1")
          (assert-eq! "KVM stop ok" (get st "stopped") true))
        ;; On non-KVM hosts, explicit realm fallback works cleanly
        (let [rf (call-wb! srv 17 "wb_sandbox" {"action" "exec" "cmd" "(+ 20 22)" "fallback" "realm"})]
          (assert-eq! "realm fallback ok" (get rf "ok") true)
          (assert-eq! "realm fallback kvm? false" (get rf "kvm?") false)
          (assert-eq! "realm fallback value" (get rf "output") "42"))))

    ;; 7b. Polyglot wb_eval file/JSON/sh/discovery helpers + helpful error hints
    (let [jf (str tmp-dir "/sample.json")
          r1 (call-wb! srv 25 "wb_eval" {"code" (str "(spit " (pr-str jf) " (to-json {:suite \"unit\" :ms [10 40 20]})) (get (read-json " (pr-str jf) ") \"suite\")")})
          r2 (call-wb! srv 26 "wb_eval" {"code" "(:exit (sh \"true\"))"})
          r3 (call-wb! srv 27 "wb_eval" {"code" "(contains? (apropos \"json\") \"read-json\")"})
          r4 (call-wb! srv 28 "wb_eval" {"code" "(contains? (:helpers (wb-help)) \"slurp\")"})
          r5 (call-wb! srv 29 "wb_eval" {"code" "(definitely-nonexistent-fn-xyz 1)"})]
      (assert-eq! "spit + to-json + read-json works in wb_eval" (get r1 "ok") true)
      (assert-eq! "read-json decoded suite" (get r1 "value") "\"unit\"")
      (assert-eq! "sh helper returns exit 0" (get r2 "value") "0")
      (assert-eq! "apropos finds read-json" (get r3 "value") "true")
      (assert-eq! "wb-help documents slurp" (get r4 "value") "true")
      (assert-eq! "unknown symbol returns ok=false" (get r5 "ok") false)
      (assert-eq! "unknown symbol includes discovery hint" (string? (get r5 "hint")) true))

    ;; 7c. wb_solve mode='partition' (balanced test-shard / bin-packing solver) + search syntax hint
    (let [part (call-wb! srv 31 "wb_solve"
                         {"mode" "partition"
                          "bins" 2
                          "items" [{"name" "a.test.ts" "weight" 10}
                                   {"name" "b.test.ts" "weight" 8}
                                   {"name" "c.test.ts" "weight" 6}
                                   {"name" "d.test.ts" "weight" 4}]})
          bad-s (call-wb! srv 32 "wb_solve" {"mode" "search" "code" "(logic/run* [q] (=== q 1))"})]
      (assert-eq! "partition ok" (get part "ok") true)
      (assert-eq! "partition bins_count" (get part "bins_count") 2)
      (assert-eq! "partition optimal makespan=14" (get part "makespan") 14)
      (assert-eq! "bad uKanren syntax returns ok=false" (get bad-s "ok") false)
      (assert-eq! "bad uKanren returns syntax hint" (string? (get bad-s "hint")) true))

    (wb/close-workbench! srv)

    ;; 8. Verify ECR2 durable Datom memory survived workbench restart!
    (let [srv2 (wb/new-workbench "/tmp/non-enchant-repo" {:dir (str tmp-dir "/mem")})]
      (try
        (let [q (call-wb! srv2 30 "wb_memory_query" {"entity" "auth-proxy"})]
          (assert-eq! "ECR2 persisted facts across workbench restart!" (get q "count") 1)
          (assert-eq! "persisted value matches" (get-in q ["facts" 0 "value"]) "security-team"))
        (finally
          (wb/close-workbench! srv2))))
    (finally
      (wb/close-workbench! srv)
      (ec.io.files/rm-rf tmp-dir))))

(ec.os/poll [] 100)
(assert-eq! "zero leaked KVM child processes" (ec.kvm/spawned-count) 0)
(println "ALL ec mcp --workbench (eval, ECR2 Datom memory, solver, KVM sandbox, notebook, live UI) tests passed!")
:ok
