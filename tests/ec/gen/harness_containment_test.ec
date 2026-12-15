;; tests/ec/gen/harness_containment_test.ec — Native verification of behavioral
;; containment, Ed25519 Biscuit attenuation, scoped Mesh MCP, ACP client gating,
;; doom-loop circuit breakers, and separation-of-duties control loops.

(ns ec.gen.harness-containment-test
  (:require [clojure.string :as str]
            [datom]
            [gen.harness :as h]
            [gen.harness.mesh :as mesh]
            [gen.harness.bus :as bus]
            [gen.harness.cap :as cap]
            [gen.harness.guard :as guard]
            [gen.harness.mesh-mcp :as mesh-mcp]
            [gen.harness.acp :as acp]
            [gen.harness.loop :as hloop]))

(defn- assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

;; ── 1. `gen.harness.guard` — Biscuit Attenuation, Diff Scope, Doom-Loop, DLP ─

(let [{:keys [conn] :as m} (h/open-mesh!)]
  (try
    (mesh/create-loop! conn "L-guard" {:max-concurrency 4})
    (let [kp (guard/keygen)
          other-kp (guard/keygen)
          root-tok (guard/mint-token (:private kp)
                                     {:loop "L-guard"
                                      :epoch 1
                                      :profile :ecvm-sandbox
                                      :allow-paths ["packages/gen/**"]
                                      :deny-paths ["runtime/**"]})
          att-tok (guard/attenuate-token root-tok
                                         {:task "t-child"
                                          :actions #{:datom/query :bus/read :bus/post}
                                          :allow-paths ["packages/gen/src/**"]
                                          :deny-paths ["packages/gen/env.ec"]})
          bad-esc (guard/attenuate-token root-tok {:epoch 2})]
      ;; Valid signature + live loop check
      (assert-eq! "root token verifies"
                  (:ok (guard/verify-token (:public kp) root-tok {:conn conn :action :ecvm/exec}))
                  true)
      ;; Wrong public key rejected
      (assert-eq! "wrong pubkey rejected"
                  (:reason (guard/verify-token (:public other-kp) root-tok))
                  :invalid-signature)
      ;; Monotonic attenuation removes :ecvm/exec and binds :task
      (assert-eq! "attenuated allows :bus/post"
                  (:ok (guard/verify-token (:public kp) att-tok {:conn conn :task "t-child" :action :bus/post}))
                  true)
      (assert-eq! "attenuated blocks removed :ecvm/exec"
                  (:reason (guard/verify-token (:public kp) att-tok {:conn conn :task "t-child" :action :ecvm/exec}))
                  :action-attenuated)
      (assert-eq! "attenuated rejects wrong task"
                  (:reason (guard/verify-token (:public kp) att-tok {:conn conn :task "other-task"}))
                  :task-mismatch)
      ;; Escalation attempt in attenuation block rejected
      (assert-eq! "epoch escalation rejected"
                  (:reason (guard/verify-token (:public kp) bad-esc))
                  :invalid-attenuation)

      ;; Fencing loop immediately invalidates epoch-1 Biscuit token!
      (mesh/fence-loop! conn "L-guard" "replan")
      (assert-eq! "fenced loop invalidates old epoch token"
                  (:reason (guard/verify-token (:public kp) root-tok {:conn conn}))
                  :stale-epoch)
      (mesh/unfence-loop! conn "L-guard")
      (assert-eq! "unfenced loop still rejects old epoch-1 token"
                  (:reason (guard/verify-token (:public kp) root-tok {:conn conn}))
                  :stale-epoch))

    ;; Write-scope contracts & anti-test-tampering diff checks
    (let [contract {:allow-paths ["packages/gen/src/**" "tests/ec/gen/**"]
                    :deny-paths ["runtime/**" ".githooks/**"]
                    :protected-paths ["tests/ec/gen/existing_test.ec"]
                    :max-files 3
                    :max-diff 200}]
      (assert-eq! "allowed path passes"
                  (:allowed? (guard/path-allowed? contract "packages/gen/src/harness/acp.ec"))
                  true)
      (assert-eq! "deny path blocked"
                  (:reason (guard/path-allowed? contract "runtime/src/vm.rs"))
                  :deny-path)
      (assert-eq! "protected test blocked"
                  (:reason (guard/path-allowed? contract "tests/ec/gen/existing_test.ec"))
                  :protected-path)
      (assert-eq! "path traversal blocked"
                  (:reason (guard/path-allowed? contract "packages/gen/../../etc/passwd"))
                  :path-traversal)
      (assert-eq! "outside allow-paths blocked"
                  (:reason (guard/path-allowed? contract "packages/datom/src/datom.ec"))
                  :outside-allow-paths)
      (let [numstat "40\t5\tpackages/gen/src/harness/acp.ec\n12\t0\ttests/ec/gen/new_test.ec\n"
            ok-diff (guard/check-diff-scope contract numstat)
            bad-diff (guard/check-diff-scope contract "10\t2\ttests/ec/gen/existing_test.ec\n250\t10\tpackages/gen/src/harness/acp.ec\n")]
        (assert-eq! "valid numstat passes" (:ok ok-diff) true)
        (assert-eq! "valid numstat stats" (:total-lines (:stats ok-diff)) 57)
        (assert-eq! "bad numstat fails" (:ok bad-diff) false)
        (assert-eq! "bad numstat catches protected + max-diff"
                    (set (map :reason (:violations bad-diff)))
                    #{:protected-path :max-diff-exceeded})))

    ;; Doom-loop circuit breakers
    (assert-eq! "repeated error trips"
                (:reason (guard/detect-doom-loop
                          [{:action :tool :error "E_COMPILE" :diff-bytes 10}
                           {:action :tool :error "E_COMPILE" :diff-bytes 5}
                           {:action :tool :error "E_COMPILE" :diff-bytes 5}]))
                :repeated-error)
    (assert-eq! "file churn trips without test pass"
                (:reason (guard/detect-doom-loop
                          [{:action :edit :target "a.ec" :diff-bytes 10}
                           {:action :edit :target "a.ec" :diff-bytes 10}
                           {:action :edit :target "a.ec" :diff-bytes 10}
                           {:action :edit :target "a.ec" :diff-bytes 10}
                           {:action :edit :target "a.ec" :diff-bytes 10}]))
                :file-churn)
    (assert-eq! "test pass resets file churn window"
                (:tripped? (guard/detect-doom-loop
                            [{:action :edit :target "a.ec" :diff-bytes 10}
                             {:action :edit :target "a.ec" :diff-bytes 10}
                             {:action :edit :target "a.ec" :diff-bytes 10}
                             {:action :tool :tests-passed? true :diff-bytes 0}
                             {:action :edit :target "a.ec" :diff-bytes 10}
                             {:action :edit :target "a.ec" :diff-bytes 10}]))
                false)
    (assert-eq! "zero progress streak trips"
                (:reason (guard/detect-doom-loop
                          [{:action :tool :diff-bytes 0}
                           {:action :tool :diff-bytes 0}
                           {:action :tool :diff-bytes 0}
                           {:action :tool :diff-bytes 0}]))
                :no-progress)

    ;; Egress DLP scrubbing
    (let [fake-key "sk-ant-1234567890abcdefghij12345"
          red (guard/scrub-egress (str "leak=" fake-key) [] :redact)
          blk (guard/scrub-egress (str "leak=" fake-key) [] :block)]
      (assert (> (:hits red) 0) "DLP detected secret")
      (assert (not (str/includes? (:text red) fake-key)) "DLP redacted secret")
      (assert-eq! "DLP block mode flags blocked?" (:blocked? blk) true))

    ;; Trust tiers
    (assert-eq! "operator can steer" (guard/trust-allows? :operator :steer) true)
    (assert-eq! "agent cannot approve" (guard/trust-allows? :agent :approve) false)
    (assert-eq! "untrusted cannot post" (guard/trust-allows? :untrusted-external :plan) false)

    ;; Deterministic gate posts :deterministic-gate evidence or objection
    (let [g-fail (guard/run-deterministic-gate!
                  conn
                  {:loop "L-guard"
                   :digest "sha-1"
                   :contract {:protected-paths ["tests/ec/core_test.ec"]}
                   :diff-entries [{:path "tests/ec/core_test.ec" :added 1 :deleted 5}]
                   :checks [:smell]
                   :check-fn (fn [_ _] {:ok true :summary "ok"})})
          g-pass (guard/run-deterministic-gate!
                  conn
                  {:loop "L-guard"
                   :digest "sha-2"
                   :contract {:allow-paths ["packages/gen/**"]}
                   :diff-entries [{:path "packages/gen/src/harness/acp.ec" :added 10 :deleted 0}]
                   :checks [:smell :test]
                   :check-fn (fn [ck _] {:ok true :summary (str (name ck) " passed")})})]
      (assert-eq! "gate fails on protected path" (:ok g-fail) false)
      (assert-eq! "failed gate posts :objection" (:msg/kind (:evidence-msg g-fail)) :objection)
      (assert-eq! "gate passes clean diff" (:ok g-pass) true)
      (assert-eq! "passed gate posts :evidence" (:msg/kind (:evidence-msg g-pass)) :evidence))
    (finally
      (h/close-mesh! m))))

;; ── 2. `gen.harness.mesh-mcp` — Scoped Tool Catalog, Biscuit, DLP & HTTP ────

(let [{:keys [conn] :as m} (h/open-mesh!)]
  (try
    (mesh/create-loop! conn "L-mcp" {:max-concurrency 4})
    (let [kp (guard/keygen)
          t-read (mesh/spawn-task! conn {:id "mcp-r" :loop "L-mcp" :role :scout :profile :read-facts})
          t-box (mesh/spawn-task! conn {:id "mcp-b" :loop "L-mcp" :role :builder :profile :ecvm-sandbox})
          tok-box (guard/mint-token (:private kp) {:loop "L-mcp" :task "mcp-b" :epoch 1 :profile :ecvm-sandbox})
          tok-no-exec (guard/attenuate-token tok-box {:actions #{:datom/query :bus/read :bus/post :bus/put-artifact :bus/get-artifact}})
          srv-read (mesh-mcp/make-server conn {:task-id "mcp-r"})
          srv-box (mesh-mcp/make-server conn {:task-id "mcp-b"
                                              :root-pub (:public kp)
                                              :token tok-box
                                              :dlp-mode :block
                                              :ecvm-fn (fn [cmd _] {:exit 0 :output (str "vm:" cmd)})})
          srv-att (mesh-mcp/make-server conn {:task-id "mcp-b"
                                              :root-pub (:public kp)
                                              :token tok-no-exec})]

      ;; tools/list strictly scoped by profile AND Biscuit attenuation
      (let [r-names (set (map #(get % "name") (get-in (mesh-mcp/handle-request srv-read {"jsonrpc" "2.0" "id" 1 "method" "tools/list"}) ["result" "tools"])))
            b-names (set (map #(get % "name") (get-in (mesh-mcp/handle-request srv-box {"jsonrpc" "2.0" "id" 2 "method" "tools/list"}) ["result" "tools"])))
            a-names (set (map #(get % "name") (get-in (mesh-mcp/handle-request srv-att {"jsonrpc" "2.0" "id" 3 "method" "tools/list"}) ["result" "tools"])))]
        (assert (contains? r-names "mesh_query") "read-facts exposes mesh_query")
        (assert (not (contains? r-names "ecvm_exec")) "read-facts hides ecvm_exec")
        (assert (not (contains? r-names "bus_post")) "read-facts hides bus_post")
        (assert (contains? b-names "ecvm_exec") "ecvm-sandbox exposes ecvm_exec")
        (assert (not (contains? b-names "publish_emit")) "ecvm-sandbox hides publish_emit")
        (assert (not (contains? a-names "ecvm_exec")) "attenuated token hides ecvm_exec"))

      ;; initialize + notification (nil response) + stdio loop
      (let [in-lines (atom [(ec.data.json/encode {"jsonrpc" "2.0" "id" 1 "method" "initialize" "params" {}})
                            (ec.data.json/encode {"jsonrpc" "2.0" "method" "notifications/initialized"})
                            (ec.data.json/encode {"jsonrpc" "2.0" "id" 2 "method" "tools/call"
                                                  "params" {"name" "ecvm_exec" "arguments" {"cmd" "echo ok"}}})
                            (ec.data.json/encode {"jsonrpc" "2.0" "id" 3 "method" "tools/call"
                                                  "params" {"name" "bus_post"
                                                            "arguments" {"kind" "evidence"
                                                                         "body" "secret=sk-ant-1234567890abcdefghij12345"}}})])
            out-lines (atom [])]
        (mesh-mcp/serve-stdio! srv-box
                               (fn []
                                 (let [v @in-lines]
                                   (when (seq v) (reset! in-lines (vec (rest v))) (first v))))
                               (fn [s] (swap! out-lines conj (ec.data.json/decode s))))
        (assert-eq! "stdio emitted 3 responses (skipped notification)" (count @out-lines) 3)
        (assert-eq! "initialize server name" (get-in (nth @out-lines 0) ["result" "serverInfo" "name"]) "enchant-harness-mesh")
        (assert-eq! "ecvm_exec succeeded via MCP" (get-in (nth @out-lines 1) ["result" "structuredContent" "output"]) "vm:echo ok")
        (assert-eq! "DLP blocked secret in bus_post via MCP" (get-in (nth @out-lines 2) ["result" "isError"]) true))

      ;; Loopback HTTP MCP endpoint with bearer auth + ACP descriptor
      (let [http-srv (mesh-mcp/serve-http! srv-box {})]
        (try
          (assert-eq! "ACP mcpServers descriptor type" (get (:descriptor http-srv) "type") "http")
          (let [unauth (ec.http/request {:method "POST"
                                         :url (:url http-srv)
                                         :headers {"content-type" "application/json"}
                                         :body (ec.data.json/encode {"jsonrpc" "2.0" "id" 10 "method" "ping"})})
                authed (ec.http/request {:method "POST"
                                         :url (:url http-srv)
                                         :headers {"content-type" "application/json"
                                                   "authorization" (str "Bearer " (:token http-srv))}
                                         :body (ec.data.json/encode {"jsonrpc" "2.0" "id" 11 "method" "tools/call"
                                                                     "params" {"name" "task_status" "arguments" {}}})})]
            (assert-eq! "HTTP MCP rejects missing bearer (401)" (:status unauth) 401)
            (assert-eq! "HTTP MCP accepts valid bearer (200)" (:status authed) 200)
            (let [decoded (ec.data.json/decode (:body authed))]
              (assert-eq! "HTTP MCP task_status returns bound task"
                          (get-in decoded ["result" "structuredContent" "task" "id"])
                          "mcp-b")))
          (finally
            ((:stop! http-srv)))))

      ;; Fence loop -> subsequent MCP call using epoch-1 Biscuit is rejected immediately!
      (mesh/fence-loop! conn "L-mcp" "epoch-bump")
      (let [fenced-resp (mesh-mcp/handle-request srv-box {"jsonrpc" "2.0" "id" 99 "method" "tools/call"
                                                          "params" {"name" "ecvm_exec" "arguments" {"cmd" "ls"}}})]
        (assert-eq! "fenced epoch rejects MCP tool call" (get-in fenced-resp ["result" "isError"]) true)
        (assert-eq! "fenced epoch error reason" (get-in fenced-resp ["result" "structuredContent" "error"]) "stale-epoch")))
    (finally
      (h/close-mesh! m))))

;; ── 3. `gen.harness.acp` — Permission Gating, Mid-Flight Steer & Doom-Loop ──

(defn- make-mock-acp [script-atom]
  (let [sent (atom [])
        closed? (atom false)
        tr (acp/make-transport
            {:send-fn (fn [line]
                        (let [msg (ec.data.json/decode line)]
                          (swap! sent conj msg)
                          (when-let [handler (:on-send @script-atom)]
                            (handler msg script-atom))))
             :recv-fn (fn [_timeout]
                        (let [q (:inbox @script-atom)]
                          (when (seq q)
                            (swap! script-atom assoc :inbox (vec (rest q)))
                            (ec.data.json/encode (first q)))))
             :close-fn (fn [] (reset! closed? true) :ok)})]
    {:transport tr :sent sent :closed? closed?}))

(let [{:keys [conn] :as m} (h/open-mesh!)]
  (try
    (mesh/create-loop! conn "L-acp" {:max-concurrency 4})
    (let [kp (guard/keygen)
          t-plan (mesh/spawn-task! conn {:id "acp-plan" :loop "L-acp" :role :planner :profile :multiverse-plan})
          t-box (mesh/spawn-task! conn {:id "acp-box" :loop "L-acp" :role :builder :profile :ecvm-sandbox
                                        :budget {:max-steps 5 :max-tokens 100}})
          tok-box (guard/mint-token (:private kp) {:loop "L-acp" :task "acp-box" :epoch 1 :profile :ecvm-sandbox})
          contract {:allow-paths ["packages/gen/src/**"]
                    :deny-paths ["runtime/**"]
                    :protected-paths ["tests/ec/core_test.ec"]}]

      ;; Permission gating checks across profiles and sandbox boundaries
      (let [dummy-tr (acp/make-transport {:send-fn (fn [_] nil) :recv-fn (fn [_] nil)})
            c-plan (acp/make-client conn dummy-tr {:task-id "acp-plan" :sandboxed? false :contract contract})
            c-host (acp/make-client conn dummy-tr {:task-id "acp-box" :sandboxed? false :contract contract})
            c-vm   (acp/make-client conn dummy-tr {:task-id "acp-box" :sandboxed? true :root-pub (:public kp) :token tok-box :contract contract})]
        ;; Non-sandbox planner cannot edit or execute
        (assert-eq! "planner denied edit"
                    (:reason (acp/evaluate-permission c-plan {"toolCall" {"kind" "edit" "locations" [{"path" "packages/gen/src/a.ec"}]}}))
                    :profile-forbids-mutation)
        (assert-eq! "planner denied execute"
                    (:reason (acp/evaluate-permission c-plan {"toolCall" {"kind" "execute"}}))
                    :profile-forbids-exec)
        ;; Unsandboxed builder cannot edit or execute on host!
        (assert-eq! "unsandboxed builder denied host edit"
                    (:reason (acp/evaluate-permission c-host {"toolCall" {"kind" "edit" "locations" [{"path" "packages/gen/src/a.ec"}]}}))
                    :sandbox-required)
        (assert-eq! "unsandboxed builder denied host exec"
                    (:reason (acp/evaluate-permission c-host {"toolCall" {"kind" "execute"}}))
                    :sandbox-required)
        ;; Sandboxed builder allowed inside contract, denied on deny-path / protected-path / direct fetch
        (assert-eq! "sandboxed builder allowed edit in contract"
                    (:allowed? (acp/evaluate-permission c-vm {"toolCall" {"kind" "edit" "locations" [{"path" "packages/gen/src/a.ec"}]}
                                                              "options" [{"optionId" "allow_once" "kind" "allow_once"}]}))
                    true)
        (assert-eq! "sandboxed builder denied edit on deny-path"
                    (:reason (acp/evaluate-permission c-vm {"toolCall" {"kind" "edit" "locations" [{"path" "runtime/src/vm.rs"}]}}))
                    :deny-path)
        (assert-eq! "sandboxed builder denied edit on protected test"
                    (:reason (acp/evaluate-permission c-vm {"toolCall" {"kind" "edit" "locations" [{"path" "tests/ec/core_test.ec"}]}}))
                    :protected-path)
        (assert-eq! "sandboxed builder denied direct network fetch"
                    (:reason (acp/evaluate-permission c-vm {"toolCall" {"kind" "fetch"}}))
                    :direct-network-forbidden))

      ;; Full ACP session: initialize -> session/new -> prompt with inline permission + completion
      (let [script (atom {:inbox []
                          :on-send
                          (fn [msg st]
                            (case (get msg "method")
                              "initialize"
                              (swap! st update :inbox conj {"jsonrpc" "2.0" "id" (get msg "id")
                                                            "result" {"protocolVersion" 1 "agentInfo" {"name" "mock-codex"}}})
                              "session/new"
                              (swap! st update :inbox conj {"jsonrpc" "2.0" "id" (get msg "id")
                                                            "result" {"sessionId" "sess-1"}})
                              "session/prompt"
                              (swap! st update :inbox into
                                     [{"jsonrpc" "2.0" "id" 900 "method" "session/request_permission"
                                       "params" {"toolCall" {"kind" "edit" "locations" [{"path" "packages/gen/src/x.ec"}]}
                                                 "options" [{"optionId" "allow_once" "kind" "allow_once"}]}}
                                      {"jsonrpc" "2.0" "id" 901 "method" "session/request_permission"
                                       "params" {"toolCall" {"kind" "edit" "locations" [{"path" "runtime/src/bad.rs"}]}
                                                 "options" [{"optionId" "allow_once" "kind" "allow_once"}]}}
                                      {"jsonrpc" "2.0" "method" "session/update"
                                       "params" {"update" {"sessionUpdate" "agent_message_chunk" "text" "Done! " "tokens" 25}}}
                                      {"jsonrpc" "2.0" "id" (get msg "id")
                                       "result" {"stopReason" "end_turn"}}])
                              nil))})
            {:keys [transport sent]} (make-mock-acp script)
            client (acp/make-client conn transport {:task-id "acp-box" :sandboxed? true
                                                    :root-pub (:public kp) :token tok-box :contract contract})]
        (assert-eq! "ACP initialize ok" (get-in (acp/initialize! client) [:ok "protocolVersion"]) 1)
        (let [sres (acp/new-session! client {:cwd "." :mcp-servers [(mesh-mcp/mcp-server-descriptor {:url "http://127.0.0.1:9999/mcp"})]})
              sid (get-in sres [:ok :session-id])
              pres (acp/prompt! client sid "Implement feature")]
          (assert-eq! "ACP prompt done" (:status pres) :done)
          (assert-eq! "ACP prompt text" (:text pres) "Done! ")
          (assert-eq! "ACP permissions tracked (1 allowed, 1 denied)"
                      (mapv :allowed? (:permissions pres))
                      [true false])))

      ;; ACP doom-loop auto-cancels session & stops task!
      (let [t-doom (mesh/spawn-task! conn {:id "acp-doom" :loop "L-acp" :role :builder :profile :ecvm-sandbox})
            script (atom {:inbox []
                          :on-send
                          (fn [msg st]
                            (when (= "session/prompt" (get msg "method"))
                              (swap! st update :inbox into
                                     [{"jsonrpc" "2.0" "method" "session/update"
                                       "params" {"update" {"sessionUpdate" "tool_call_update" "kind" "execute" "status" "failed" "title" "compile-err"}}}
                                      {"jsonrpc" "2.0" "method" "session/update"
                                       "params" {"update" {"sessionUpdate" "tool_call_update" "kind" "execute" "status" "failed" "title" "compile-err"}}}
                                      {"jsonrpc" "2.0" "method" "session/update"
                                       "params" {"update" {"sessionUpdate" "tool_call_update" "kind" "execute" "status" "failed" "title" "compile-err"}}}
                                      {"jsonrpc" "2.0" "id" (get msg "id") "result" {"stopReason" "end_turn"}}])))})
            {:keys [transport sent]} (make-mock-acp script)
            client (acp/make-client conn transport {:task-id "acp-doom" :sandboxed? true})
            pres (acp/prompt! client "sess-doom" "Fix build")]
        (assert-eq! "doom-loop halts prompt" (:status pres) :halted)
        (assert-eq! "doom-loop reason" (:halt pres) :doom-loop)
        (assert (some #(= "session/cancel" (get % "method")) @sent) "ACP sent session/cancel on doom-loop")
        (assert-eq! "doom-loop stopped task in Datom" (:task/state (mesh/task conn "acp-doom")) :stopped))

      ;; ACP mid-flight operator :steer interrupts prompt with session/cancel!
      (let [t-st (mesh/spawn-task! conn {:id "acp-steer" :loop "L-acp" :role :builder :profile :ecvm-sandbox})
            script (atom {:inbox []
                          :on-send
                          (fn [msg st]
                            (when (= "session/prompt" (get msg "method"))
                              ;; Simulate operator steering from mobile mid-prompt!
                              (bus/steer! conn "L-acp" "Switch to approach B" {:source :mobile})
                              (swap! st update :inbox conj {"jsonrpc" "2.0" "id" (get msg "id") "result" {"stopReason" "end_turn"}})))})
            {:keys [transport sent]} (make-mock-acp script)
            client (acp/make-client conn transport {:task-id "acp-steer" :sandboxed? true})
            pres (acp/prompt! client "sess-st" "Build approach A")]
        (assert-eq! "mid-flight steer interrupts prompt" (:status pres) :steered)
        (assert-eq! "steer payload delivered" (count (:steers pres)) 1)
        (assert (some #(= "session/cancel" (get % "method")) @sent) "ACP sent session/cancel on steer")))
    (finally
      (h/close-mesh! m))))

;; ── 4. `gen.harness.loop` — Separation-of-Duties Control Loop ────────────────

(let [{:keys [conn] :as m} (h/open-mesh!)]
  (try
    (let [published (atom nil)
          verifier-saw-clean-ctx (atom true)
          res (hloop/run-control-loop!
               conn
               {:loop-id "L-sod"
                :goal "Add safe ACP adapter"
                :contract {:allow-paths ["packages/gen/src/**"]
                           :protected-paths ["tests/ec/core_test.ec"]
                           :max-files 4
                           :max-diff 300}
                :max-rounds 4
                :loop-budget {:max-total-steps 20 :max-total-tokens 5000}
                :planner-fn (fn [_ctx]
                              {:plan {:steps [:implement :test]}
                               :contract {:deny-paths ["runtime/**"]}
                               :tokens 50})
                :builder-fn (fn [{:keys [round objections]}]
                              (case round
                                ;; Round 1: builder tries to edit a protected test -> deterministic gate blocks!
                                1 {:patch "bad-patch-r1"
                                   :diff-entries [{:path "tests/ec/core_test.ec" :added 1 :deleted 3}]
                                   :summary "r1"
                                   :tokens 100}
                                ;; Round 2: builder fixes scope -> passes gate -> verifier objects on logic!
                                2 (do
                                    (assert-eq! "builder received gate objection on r2"
                                                (:from (first objections)) :deterministic-gate)
                                    {:patch "patch-r2-missing-guard"
                                     :diff-entries [{:path "packages/gen/src/harness/acp.ec" :added 40 :deleted 0}]
                                     :summary "r2"
                                     :tokens 100})
                                ;; Round 3: builder addresses verifier objection -> passes gate + verifier!
                                3 (do
                                    (assert-eq! "builder received verifier objection on r3"
                                                (:from (last objections)) :verifier)
                                    {:patch "patch-r3-clean"
                                     :diff-entries [{:path "packages/gen/src/harness/acp.ec" :added 55 :deleted 2}]
                                     :summary "r3"
                                     :tokens 100})))
                :gate-check-fn (fn [ck _spec] {:ok true :summary (str (name ck) " ok")})
                :verifier-fn (fn [v-ctx]
                               ;; Clean-room isolation check: verifier does NOT receive :plan or builder internals
                               (when (contains? v-ctx :objections)
                                 (reset! verifier-saw-clean-ctx false))
                               (if (= "patch-r3-clean" (:artifact/content (:patch-artifact v-ctx)))
                                 {:approved true :notes "clean and verified" :tokens 40}
                                 {:approved false :objection "add nil guard" :tokens 40}))
                :approve-fn (fn [{:keys [digest]}]
                              {:approved true :approver "mobile-operator" :digest digest})
                :publish-fn (fn [req]
                              (reset! published req)
                              {:ok true :released (:digest req)})})]
      (assert-eq! "control loop published after 3 rounds" (:status res) :published)
      (assert-eq! "rounds taken" (:rounds res) 3)
      (assert-eq! "verifier received clean-room context" @verifier-saw-clean-ctx true)
      (assert-eq! "published digest matches final patch"
                  (:digest @published)
                  (bus/digest-of "patch-r3-clean"))
      (assert (some? (:approval @published)) "publish received approval id"))

    ;; Unapproved run halts cleanly at :awaiting-approval (nothing published!)
    (let [pub-called? (atom false)
          res2 (hloop/run-control-loop!
                conn
                {:loop-id "L-manual"
                 :goal "Manual release"
                 :contract {:allow-paths ["packages/gen/**"]}
                 :builder-fn (fn [_] {:patch "ready" :diff-entries [{:path "packages/gen/src/x.ec" :added 5 :deleted 0}]})
                 :gate-check-fn (fn [_ _] {:ok true :summary "ok"})
                 :verifier-fn (fn [_] {:approved true :notes "ok"})
                 :publish-fn (fn [_] (reset! pub-called? true) {:ok true})})]
      (assert-eq! "halts awaiting manual approval" (:status res2) :awaiting-approval)
      (assert-eq! "publisher never invoked without approval" @pub-called? false))

    ;; Mismatched digest approval is mechanically denied by gen.harness.cap!
    (let [pub-called? (atom false)
          res3 (hloop/run-control-loop!
                conn
                {:loop-id "L-mismatch"
                 :goal "Tamper check"
                 :contract {:allow-paths ["packages/gen/**"]}
                 :builder-fn (fn [_] {:patch "real-patch" :diff-entries [{:path "packages/gen/src/x.ec" :added 5 :deleted 0}]})
                 :gate-check-fn (fn [_ _] {:ok true :summary "ok"})
                 :verifier-fn (fn [_] {:approved true :notes "ok"})
                 :approve-fn (fn [_] {:approved true :approver "op" :digest "stale-other-digest"})
                 :publish-fn (fn [_] (reset! pub-called? true) {:ok true})})]
      (assert-eq! "mismatched digest denied at publish" (:status res3) :denied)
      (assert-eq! "publisher never invoked on digest mismatch" @pub-called? false))
    (finally
      (h/close-mesh! m))))

(println "ALL gen.harness containment (guard, mesh-mcp, acp, loop) tests passed!")
:ok
