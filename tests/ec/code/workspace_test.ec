(ns workspace-test
  (:require [workbench.workspace :as w] [workbench.notebook :as book]
            [workbench.mcp.notebook :as harness] [workbench.notebook.witness :as wi] [dev.source.change :as delta]
            [dev.mcp.server :as mcp] [clojure.string :as str]))
(defn check [label ok]
  (when-not ok (throw (str "Failed " label)))
  (println "PASS" label))
(def path "research/prototypes/folio/journey.ec.org")
(def source (ec.io.files/read path))
(def doc (book/document source))
(def fare (book/cell doc "fare"))
(def addr (w/address fare))
(def req {:op :thread :address addr})
(def next-code "(defn fare [km] (-> 2 (* km) inc))")
(def changed (w/trial source [req]))
(check "Unicode inverse" (let [s "旅😀a" ch [[1 2 "xy"]]]
                            (= s (delta/apply-change (delta/apply-change s ch) (delta/invert s ch)))))
(check "Deduce and reproduce" (= :thread (:op (w/learn doc addr next-code))))
(check "Refuse unsupported demonstrations" (:error (w/learn doc addr "(+ 1 2)")))
(check "Bounded context" (= "fare" (:more (w/context doc "fare" 2))))
(check "Exact source preservation" (= (:source changed) (str/replace source (:code fare) next-code)))
(check "Only the observed example passes" (= {:expected 14 :actual 14 :verdict :proven}
                                           (select-keys (first (:witnesses changed)) [:expected :actual :verdict])))
(check "Playback" (= [6 7 7 14 14] (mapv :value (:steps (first (:witnesses changed))))))
(check "Multiple choices" (= 2 (count (w/opportunities doc :thread))))
(check "Batch" (= 2 (count (:receipts (w/trial source (w/opportunities doc :thread))))))
(check "Duplicate target" (= :duplicate (:error (w/trial source [req req]))))
(check "Stale target" (= :stale (:error (w/trial (:source changed) [req]))))
(check "Ambiguous target" (= :ambiguous (:error (w/trial (str source "\n" source) [req]))))
(check "Frozen" (= :protected (:error (w/trial (str/replace source ":id fare" ":id fare :frozen") [req]))))
(check "Prose relocation" (= (str "新しい 🪴\n" (:source changed))
                           (:source (w/trial (str "新しい 🪴\n" source) [req]))))
(check "CRLF" (= (str/replace (:source changed) "\n" "\r\n")
                (:source (w/trial (str/replace source "\n" "\r\n") [req]))))
(check "Refutation" (= :refuted (:verdict (first (wi/run (book/document (str/replace source "= 14" "= 13")))))))
(check "No arbitrary calls" (= :unknown (:verdict (first (wi/run (book/document
  "#+begin_src enchant :id a\n(= 1 (ec.sys/exit 1))\n#+end_src"))))))
(check "No infinite recursion" (= :unknown (:verdict (first (wi/run (book/document
  "#+begin_src enchant :id a\n(defn f [a] (f a))\n#+end_src\n#+begin_src enchant :id b\n(= 1 (f 1))\n#+end_src"))))))
(check "MCP stale basis" (= :stale (:error (harness/query source {"action" "trial" "basis" "old"}))))
(let [response (mcp/handle-jsonrpc! {:root "." :notebook harness/request}
                 (ec.data.json/encode {:jsonrpc "2.0" :id 1 :method "tools/call"
                    :params {:name "enchant_notebook" :arguments {:action "trial" :cell "fare"
                             :file path :operation "thread"}}}))
      receipt (ec.data.json/decode (get-in (ec.data.json/decode response) ["result" "content" 0 "text"]))]
  (check "Same MCP receipt" (= next-code (get-in receipt ["receipts" 0 "after"]))))
(check "Editor and notebook advertised once" (= ["enchant_notebook" "enchant_edit"]
  (vec (filter #{"enchant_notebook" "enchant_edit"} (map :name mcp/tool-specs)))))
