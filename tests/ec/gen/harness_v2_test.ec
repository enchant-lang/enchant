;; tests/ec/gen/harness_v2_test.ec — Native verification of gen.harness v2
;; (Datom-backed Task Mesh: mesh, bus, cap, stream, durable reopen, and
;; backwards compatibility with existing gen.harness helpers).

(ns ec.gen.harness-v2-test
  (:require [datom]
            [gateway.policy :as gw-policy]
            [gen.harness :as h]
            [gen.harness.mesh :as mesh]
            [gen.harness.bus :as bus]
            [gen.harness.cap :as cap]
            [gen.harness.stream :as stream]))

(defn- assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(defn- wait-until! [pred timeout-ms]
  (let [deadline (+ (ec.core.time/system-time :millisecond) timeout-ms)]
    (loop []
      (cond
        (pred) true
        (>= (ec.core.time/system-time :millisecond) deadline) false
        :else (do (ec.os/poll [] 10) (recur))))))

;; ── 1. Backwards Compatibility of Existing `gen.harness` APIs ────────────────

(assert-eq! "parse-http-url"
            (h/parse-http-url "http://127.0.0.1:18080/deepseek")
            {:host "127.0.0.1" :port 18080 :path "/deepseek"})

(assert-eq! "parse-json-from-text fenced"
            (h/parse-json-from-text "Here:\n```json\n{\"ready\":true,\"n\":3}\n```")
            {"ready" true "n" 3})

(assert-eq! "content-of ok"
            (h/content-of "{\"choices\":[{\"message\":{\"content\":\"hi\"},\"finish_reason\":\"stop\"}]}")
            {:ok "hi"})

(assert-eq! "extract-enchant-cells"
            (h/extract-enchant-cells "prose\n#+begin_src enchant\n(+ 1 2)\n#+end_src\nend")
            ["(+ 1 2)"])

(assert-eq! "clean-short-title"
            (h/clean-short-title "\"Fix task mesh!\"")
            "Fix task mesh")

;; ── 2. `gen.harness.mesh` — DAG, Concurrency, Leases, Fencing & Kill-Switch ──

(let [{:keys [conn] :as m} (h/open-mesh!)]
  (try
    (let [lp (mesh/create-loop! conn "loop-dag" {:max-concurrency 2})]
      (assert-eq! "loop created active" (:loop/state lp) :active)
      (assert-eq! "loop initial epoch" (:loop/epoch lp) 1)
      (assert-eq! "loop max-concurrency" (:loop/max-concurrency lp) 2))

    ;; Root planner task starts immediately (:running) with epoch-1 lease
    (let [root (mesh/spawn-task! conn {:id "t-root"
                                       :loop "loop-dag"
                                       :role :planner
                                       :profile :multiverse-plan
                                       :holder "worker-a"
                                       :budget {:max-steps 3 :max-tokens 100}})]
      (assert-eq! "root running" (:task/state root) :running)
      (assert-eq! "root lease epoch" (get-in root [:task/lease :epoch]) 1)

      ;; Reject duplicate task id and self-cycle
      (assert-eq! "duplicate task id rejected"
                  (:error (mesh/spawn-task! conn {:id "t-root" :loop "loop-dag"}))
                  :duplicate-task-id)
      (assert-eq! "self-parent rejected"
                  (:error (mesh/spawn-task! conn {:id "t-self" :loop "loop-dag" :parent "t-self"}))
                  :dag-cycle)

      ;; Fan-out 3 child tasks with max-concurrency 2 (root occupies slot 1):
      ;; 1 child starts :running, 2 start :queued!
      (let [fo (mesh/fan-out! conn "loop-dag" "t-root"
                              [{:id "t-c1" :role :builder :profile :ecvm-sandbox :holder "w1"}
                               {:id "t-c2" :role :builder :profile :ecvm-sandbox :holder "w2"}
                               {:id "t-c3" :role :verifier :profile :verify-only :depends-on ["t-c1" "t-c2"]}])]
        (assert-eq! "fan-out zero errors" (count (:errors fo)) 0)
        (assert-eq! "fan-out 1 running" (mapv :task/id (:running fo)) ["t-c1"])
        (assert-eq! "fan-out 2 queued" (mapv :task/id (:queued fo)) ["t-c2" "t-c3"])

        ;; Verify DAG structure
        (let [g (mesh/dag conn "loop-dag")]
          (assert-eq! "dag node count" (count (:nodes g)) 4)
          (assert-eq! "dag ready count (t-c2 ready, t-c3 blocked by deps)"
                      (mapv :task/id (:ready g)) ["t-c2"]))

        ;; Cannot claim while at max-concurrency (root + t-c1 = 2)
        (assert-eq! "claim blocked at cap" (mesh/claim-next! conn "loop-dag" "w2") nil)

        ;; Complete root -> frees a slot -> claim-next! claims t-c2 (NOT t-c3 whose deps aren't done)
        (mesh/complete-task! conn "t-root" {:plan :ok})
        (let [claimed (mesh/claim-next! conn "loop-dag" "w2")]
          (assert-eq! "claimed t-c2" (:task/id claimed) "t-c2")
          (assert-eq! "t-c2 state running" (:task/state claimed) :running)
          (assert-eq! "t-c2 lease holder" (get-in claimed [:task/lease :holder]) "w2"))

        ;; Lease renewal checks holder & epoch
        (assert-eq! "wrong holder rejected"
                    (:error (mesh/renew-lease! conn "t-c2" "wrong-worker" 10000))
                    :holder-mismatch)
        (assert-eq! "right holder renews"
                    (:ok (mesh/renew-lease! conn "t-c2" "w2" 20000))
                    true)

        ;; Crash recovery: reap expired leases deterministically via :now-ms
        (let [future-ms (+ (get-in (mesh/task conn "t-c1") [:task/lease :expires-ms]) 5000)
              reaped (mesh/reap-expired! conn "loop-dag" {:now-ms future-ms :requeue? true})]
          (assert (contains? (set (:reaped reaped)) "t-c1") "t-c1 reaped on expiry")
          (assert-eq! "t-c1 requeued" (:task/state (mesh/task conn "t-c1")) :queued))

        ;; Claim t-c1 again and complete both t-c1 & t-c2 -> t-c3 becomes claimable!
        (mesh/claim-next! conn "loop-dag" "w1-retry")
        (mesh/complete-task! conn "t-c1" {:built 1})
        (mesh/complete-task! conn "t-c2" {:built 2})
        (let [c3 (mesh/claim-next! conn "loop-dag" "w3")]
          (assert-eq! "t-c3 claimed after deps done" (:task/id c3) "t-c3")
          (assert-eq! "t-c3 running" (:task/state c3) :running))

        ;; Budget check: step-check! enforces :max-steps and :max-tokens
        (let [b-task (mesh/spawn-task! conn {:id "t-budget"
                                             :loop "loop-dag"
                                             :role :builder
                                             :budget {:max-steps 2 :max-tokens 50}})]
          (assert-eq! "step 1 ok" (:ok (mesh/step-check! conn "t-budget" {:steps 1 :tokens 20})) true)
          (assert-eq! "step 2 ok" (:ok (mesh/step-check! conn "t-budget" {:steps 1 :tokens 20})) true)
          (let [over (mesh/step-check! conn "t-budget" {:steps 1 :tokens 5})]
            (assert-eq! "step 3 halts on budget" (:ok over) false)
            (assert-eq! "halt reason budget" (:halt over) :budget-exceeded)
            (assert-eq! "task stopped on budget" (:task/state (:task over)) :stopped)))

        ;; Fencing: fence-loop! increments epoch & fences active tasks (t-c3)
        (let [fres (mesh/fence-loop! conn "loop-dag" "replan")]
          (assert-eq! "epoch incremented to 2" (:epoch fres) 2)
          (assert-eq! "t-c3 fenced" (:fenced-tasks fres) ["t-c3"])
          (assert-eq! "stale worker rejected"
                      (:ok (mesh/step-check! conn "t-c3" {:epoch 1 :steps 1}))
                      false))

        ;; Unfence under epoch 2 -> new task gets epoch 2, stale epoch-1 check fails
        (mesh/unfence-loop! conn "loop-dag")
        (let [t2 (mesh/spawn-task! conn {:id "t-e2" :loop "loop-dag" :role :builder})]
          (assert-eq! "new task has epoch 2" (get-in t2 [:task/lease :epoch]) 2)
          (let [stale (mesh/step-check! conn "t-e2" {:epoch 1})]
            (assert-eq! "stale epoch-1 rejected on epoch-2 task" (:halt stale) :stale-epoch)))

        ;; Global kill-switch: stop-all! halts active tasks and blocks new spawns
        (let [t3 (mesh/spawn-task! conn {:id "t-killme" :loop "loop-dag" :role :builder})
              stopped (mesh/stop-all! conn "emergency")]
          (assert-eq! "stop-all killed" (:killed? stopped) true)
          (assert (contains? (set (:stopped-tasks stopped)) (:task/id t3)) "t-killme stopped")
          (assert-eq! "step-check halts on kill-switch"
                      (:halt (mesh/step-check! conn "t-killme"))
                      :global-kill-switch)
          (assert-eq! "spawn blocked during kill-switch"
                      (:error (mesh/spawn-task! conn {:loop "loop-dag"}))
                      :global-kill-switch)
          (mesh/reset-kill-switch! conn)
          (assert-eq! "kill-switch cleared" (mesh/killed? conn) false))))
    (finally
      (h/close-mesh! m))))

;; ── 3. `gen.harness.bus` — Typed Messages, Subscriptions, Steer & Blackboard ─

(let [{:keys [conn] :as m} (h/open-mesh!)]
  (try
    ;; Reject invalid kind
    (assert-eq! "invalid kind rejected"
                (:error (bus/post! conn {:loop "L1" :from "t1" :kind :chat :body "nope"}))
                :invalid-kind)

    ;; Reactive subscription by role (zero polling via datom/watch)
    (let [received (atom [])
          sub (bus/subscribe! conn {:loop "L1" :role :verifier}
                              (fn [msg] (swap! received conj msg)))]
      (try
        ;; Post all 6 canonical kinds
        (let [m1 (bus/post! conn {:id "m-1" :loop "L1" :from "t-plan" :to :builder :kind :plan :body {:steps [:a :b]}})
              m2 (bus/post! conn {:loop "L1" :from "t-build" :to :verifier :kind :evidence :body {:tests 12}})
              m3 (bus/post! conn {:loop "L1" :from "t-ver" :to :builder :kind :objection :body {:issue "nil guard"}})
              m4 (bus/steer! conn "L1" "Focus on latency first" {:source :mobile :from "mobile-op"})
              m5 (bus/post! conn {:loop "L1" :from "t-ver" :to :publisher :kind :verdict :body {:approved true}})]
          (assert (< (:msg/seq m1) (:msg/seq m2) (:msg/seq m3) (:msg/seq m4) (:msg/seq m5))
                  "message sequences strictly monotonic")
          ;; Immutability check: duplicate :msg/id rejected
          (assert-eq! "append-only rejects duplicate id"
                      (:error (bus/post! conn {:id "m-1" :loop "L1" :from "t-plan" :kind :plan :body {}}))
                      :immutable-message)

          ;; Wait for zero-polling watch delivery to verifier subscriber
          ;; (should see m2 addressed to :verifier + m4 broadcast steer)
          (assert (wait-until! #(>= (count @received) 2) 2000)
                  "reactive bus subscriber received targeted + broadcast messages")
          (assert-eq! "subscriber kinds"
                      (set (map :msg/kind @received))
                      #{:evidence :steer})

          ;; Inbox queries by role, cursor, and steers
          (let [ver-inbox (bus/inbox conn {:loop "L1" :role :verifier})
                st-only (bus/steers conn "L1")]
            (assert-eq! "verifier inbox count" (count ver-inbox) 2)
            (assert-eq! "steers count" (count st-only) 1)
            (assert-eq! "steer source mobile" (:msg/source (first st-only)) :mobile)
            (assert-eq! "after-seq cursor"
                        (count (bus/inbox conn {:loop "L1" :after-seq (:msg/seq m3)}))
                        2)))

        ;; Content-addressed per-loop Blackboard
        (let [a1 (bus/put-artifact! conn {:loop "L1" :key "patch" :author "t-build" :content "diff v1"})
              a2 (bus/put-artifact! conn {:loop "L1" :key "patch" :author "t-build" :content "diff v2"})
              bb (bus/blackboard conn "L1")]
          (assert-eq! "artifact v1" (:artifact/version a1) 1)
          (assert-eq! "artifact v2" (:artifact/version a2) 2)
          (assert-eq! "sha256 length" (count (:artifact/digest a2)) 64)
          (assert-eq! "digest matches content" (:artifact/digest a2) (bus/digest-of "diff v2"))
          (assert-eq! "get-artifact by ref" (:artifact/content (bus/get-artifact conn (:artifact/ref a1))) "diff v1")
          (assert-eq! "latest-artifact returns v2" (:artifact/ref (bus/latest-artifact conn "L1" "patch")) (:artifact/ref a2))
          (assert-eq! "artifacts-by-digest finds a2" (count (bus/artifacts-by-digest conn (:artifact/digest a2))) 1)
          (assert-eq! "blackboard map points to v2" (get-in bb ["patch" :artifact/version]) 2)
          ;; put-artifact! announced :artifact messages onto the bus
          (assert-eq! "artifact announcements posted"
                      (count (bus/inbox conn {:loop "L1" :kind :artifact}))
                      2))
        (finally
          ((:unsubscribe! sub)))))
    (finally
      (h/close-mesh! m))))

;; ── 4. `gen.harness.cap` — All 5 Profiles, Zero Host Eval, Gateway & ECVM ────

(let [{:keys [conn] :as m} (h/open-mesh!)]
  (try
    (mesh/create-loop! conn "L-cap" {:max-concurrency 6})
    (let [gw-calls (atom [])
          ecvm-calls (atom [])
          pub-calls (atom [])
          policy (gw-policy/build
                  {:routes {"llm" {:upstream "http://127.0.0.1:18080"
                                   :operations {"GET" ["/models"]
                                                "POST" ["/chat/completions"]}}
                            "deploy" {:upstream "http://127.0.0.1:18081"
                                      :operations {"POST" ["/release"]}}}}
                  {})
          mock-gw (fn [svc req] (swap! gw-calls conj [svc req]) {:status 200 :body {:ok true}})
          mock-ecvm (fn [cmd opts] (swap! ecvm-calls conj [cmd opts]) {:exit 0 :output (str "ran: " cmd)})
          mock-pub (fn [req] (swap! pub-calls conj req) {:published true :approval (:approval req)})]

      ;; Zero ambient host eval across EVERY profile
      (doseq [pname (keys cap/PROFILES)]
        (let [r (cap/make-runner conn {:loop-id "L-cap" :profile pname})
              res (cap/invoke! r :host/eval {:code "(+ 1 2)"})]
          (assert-eq! (str "ambient eval denied for " pname) (:denied res) true)
          (assert-eq! (str "ambient eval reason for " pname) (:reason res) :ambient-eval-forbidden)))

      ;; :read-facts — read Datom + gateway GET allowed; bus/post, gateway POST, ecvm denied
      (let [r (cap/make-runner conn {:loop-id "L-cap" :profile :read-facts
                                     :policy policy :gateway-fn mock-gw :ecvm-fn mock-ecvm})]
        (assert-eq! "read-facts datom/query ok"
                    (contains? (cap/invoke! r :datom/query {:query '[:find ?id :where [?e :loop/id ?id]]}) :ok)
                    true)
        (assert-eq! "read-facts gateway GET allowed"
                    (get-in (cap/invoke! r :gateway/call {:service :llm :method :get :path "/models"}) [:ok :status])
                    200)
        (assert-eq! "read-facts gateway POST denied"
                    (:reason (cap/invoke! r :gateway/call {:service :llm :method :post :path "/chat/completions"}))
                    :gateway-method-not-permitted)
        (assert-eq! "read-facts bus/post denied"
                    (:denied (cap/invoke! r :bus/post {:kind :plan :body {}}))
                    true)
        (assert-eq! "read-facts ecvm denied"
                    (:denied (cap/invoke! r :ecvm/exec {:cmd "echo hi"}))
                    true))

      ;; :multiverse-plan — speculative Datom `datom/with` leaves live DB untouched!
      (let [r (cap/make-runner conn {:loop-id "L-cap" :profile :multiverse-plan
                                     :policy policy :gateway-fn mock-gw})
            spec-res (cap/invoke! r :datom/speculate
                                  {:tx-data [{:db/id -1 :loop/id "ghost-loop" :loop/state :active :loop/epoch 1}]})]
        (assert (some? (datom/entity (:db-after (:ok spec-res)) [:loop/id "ghost-loop"]))
                "speculative db contains ghost-loop")
        (assert (nil? (datom/entity (datom/db conn) [:loop/id "ghost-loop"]))
                "live db untouched by multiverse speculation")
        ;; Gateway policy blocks undeclared paths even when method is allowed
        (assert-eq! "gateway policy blocks forbidden path"
                    (:reason (cap/invoke! r :gateway/call {:service :llm :method :post :path "/admin/reset"}))
                    :gateway-policy-denied)
        ;; Can post :plan, cannot post :verdict
        (assert (some? (:ok (cap/invoke! r :bus/post {:kind :plan :body {:ok 1}})))
                "multiverse-plan can post :plan")
        (assert-eq! "multiverse-plan cannot post :verdict"
                    (:reason (cap/invoke! r :bus/post {:kind :verdict :body {:ok 1}}))
                    :msg-kind-not-permitted))

      ;; :ecvm-sandbox — executes in ECVM sandbox, fails closed when unbound
      (let [r-unbound (cap/make-runner conn {:loop-id "L-cap" :profile :ecvm-sandbox})
            r-bound (cap/make-runner conn {:loop-id "L-cap" :profile :ecvm-sandbox :ecvm-fn mock-ecvm})]
        (assert-eq! "ecvm unbound errors safely (no host fallback)"
                    (:error (cap/invoke! r-unbound :ecvm/exec {:cmd "ls"}))
                    :ecvm-not-bound)
        (assert-eq! "ecvm sandbox executes via adapter"
                    (get-in (cap/invoke! r-bound :ecvm/exec {:cmd "ec test"}) [:ok :exit])
                    0))

      ;; :verify-only — sandbox runs with :read-only? true, can emit :verdict, cannot publish
      (let [r (cap/make-runner conn {:loop-id "L-cap" :profile :verify-only :ecvm-fn mock-ecvm})]
        (cap/invoke! r :ecvm/exec {:cmd "ec verify"})
        (assert-eq! "verify-only passes read-only sandbox flag"
                    (:read-only? (second (last @ecvm-calls)))
                    true)
        (assert (some? (:ok (cap/invoke! r :bus/post {:kind :verdict :body {:pass true}})))
                "verify-only can post :verdict")
        (assert-eq! "verify-only cannot publish"
                    (:denied (cap/invoke! r :publish/emit {:target "prod"}))
                    true))

      ;; :publish-approved — requires explicit Datom approval bound to target/digest
      (let [art (bus/put-artifact! conn {:loop "L-cap" :key "release" :author "t-b" :content "v1.0"})
            dig (:artifact/digest art)
            r (cap/make-runner conn {:loop-id "L-cap" :profile :publish-approved
                                     :policy policy :gateway-fn mock-gw :publish-fn mock-pub})]
        ;; Denied without approval
        (assert-eq! "publish denied without approval"
                    (:reason (cap/invoke! r :publish/emit {:target "prod" :digest dig}))
                    :approval-required)
        ;; Grant approval bound to exact digest
        (let [appr (cap/approve! conn {:loop "L-cap" :action :publish/emit
                                       :target "prod" :digest dig :approver "verifier-1"})]
          ;; Wrong digest still denied!
          (assert-eq! "publish denied on mismatched digest"
                      (:reason (cap/invoke! r :publish/emit {:target "prod" :digest "wrong-sha"}))
                      :approval-required)
          ;; Exact digest succeeds!
          (assert-eq! "publish succeeds with matching approval"
                      (get-in (cap/invoke! r :publish/emit {:target "prod" :digest dig}) [:ok :published])
                      true)
          ;; Revoking approval blocks subsequent publish!
          (cap/revoke-approval! conn (:approval/id appr))
          (assert-eq! "publish denied after revoke"
                      (:reason (cap/invoke! r :publish/emit {:target "prod" :digest dig}))
                      :approval-required)))

      ;; Audit trail recorded both allowed and denied attempts in Datom
      (let [denied-logs (cap/audit-log conn {:loop "L-cap" :allowed? false})
            allowed-logs (cap/audit-log conn {:loop "L-cap" :allowed? true})]
        (assert (>= (count denied-logs) 10) "denied capability calls recorded in Datom audit log")
        (assert (>= (count allowed-logs) 6) "allowed capability calls recorded in Datom audit log")))
    (finally
      (h/close-mesh! m))))

;; ── 5. `gen.harness.stream` — Zero-Polling DBSP + UI Atom + MCP Sinks ────────

(let [ui-state (atom (stream/initial-ui-state "L-stream"))
      mcp-events (atom [])
      task-watch-events (atom [])
      {:keys [conn] :as m} (h/open-mesh!
                            {:stream-opts {:loop "L-stream"
                                           :ui-atom ui-state
                                           :mcp-emit #(swap! mcp-events conj %)}})]
  (try
    (let [tw (stream/watch-tasks! conn {:loop "L-stream"} #(swap! task-watch-events conj %))]
      (try
        (mesh/create-loop! conn "L-stream" {:max-concurrency 3})
        (let [t1 (mesh/spawn-task! conn {:id "st-1" :loop "L-stream" :role :planner :profile :multiverse-plan})
              t2 (mesh/spawn-task! conn {:id "st-2" :loop "L-stream" :parent "st-1" :role :builder :profile :ecvm-sandbox})]
          (bus/put-artifact! conn {:loop "L-stream" :key "spec" :author "st-1" :content {:goal "ship"}})
          (bus/steer! conn "L-stream" "Add metrics" {:source :mobile})
          (mesh/complete-task! conn (:task/id t1) {:ok true})

          ;; Wait for zero-polling reactive sinks to settle
          (assert (wait-until! #(and (= :done (get-in @ui-state [:tasks "st-1" :state]))
                                     (= :running (get-in @ui-state [:tasks "st-2" :state]))
                                     (>= (count (:messages @ui-state)) 2)
                                     (some? (get-in @ui-state [:artifacts ["L-stream" "spec"]])))
                               3000)
                  "UI atom received compact task, message, and artifact deltas reactively")

          ;; Verify O(Delta) DBSP incremental counts
          (assert-eq! "DBSP incremental summary counts"
                      ((:counts (:stream m)))
                      {:total 2 :by-state {:done 1 :running 1}})

          ;; Verify MCP JSON-RPC 2.0 notifications emitted
          (assert (> (count @mcp-events) 0) "MCP sink emitted notifications")
          (assert-eq! "MCP notification method"
                      (get (first @mcp-events) "method")
                      "notifications/harness/delta")
          (assert-eq! "MCP jsonrpc version"
                      (get (first @mcp-events) "jsonrpc")
                      "2.0")

          ;; Verify datom/watch targeted task watcher fired on state transitions
          (assert (wait-until! #(some (fn [e] (and (= (:id e) "st-1") (= (:state e) :done)))
                                      @task-watch-events)
                               2000)
                  "watch-tasks! observed st-1 -> :done transition"))
        (finally
          ((:close! tw)))))
    (finally
      (h/close-mesh! m))))

;; ── 6. End-to-End Multi-Agent Control Loop (`h/run-task!`) + Durable Reopen ──

(let [dir (str "/tmp/ec-harness-v2-" (ec.sys/pid) "-" (ec.sys/unique-id))]
  (try
    (let [{:keys [conn] :as m} (h/open-mesh! {:dir dir})]
      (try
        (mesh/create-loop! conn "L-e2e" {:max-concurrency 2})
        ;; Planner runs 2 steps, reads an injected mobile steer on step 2, puts plan artifact
        (let [planner (mesh/spawn-task! conn {:id "p-1" :loop "L-e2e" :role :planner :profile :multiverse-plan})
              res (h/run-task!
                   conn
                   (:task/id planner)
                   (fn [{:keys [step runner steers]}]
                     (if (= step 1)
                       (do
                         ;; Operator injects mid-flight steer from mobile during step 1
                         (bus/steer! conn "L-e2e" "Include rollback plan" {:source :mobile :to :planner})
                         {:continue {:seen 1} :tokens 40})
                       (do
                         (assert-eq! "planner received mid-flight mobile steer"
                                     (count steers) 1)
                         (let [art (:ok (cap/invoke! runner :bus/put-artifact
                                                     {:key "plan"
                                                      :content {:steps [:build :verify :rollback]}}))]
                           {:done {:artifact-ref (:artifact/ref art)
                                   :digest (:artifact/digest art)}
                            :tokens 60})))))]
          (assert-eq! "run-task! completed" (:status res) :done)
          (assert-eq! "budget tracked steps" (get-in res [:task :task/budget :steps-used]) 2)
          (assert-eq! "budget tracked tokens" (get-in res [:task :task/budget :tokens-used]) 100))
        (finally
          (h/close-mesh! m))))

    ;; Reopen durable Datom store and verify tasks, messages, and blackboard survived restart!
    (let [{:keys [conn] :as m2} (h/open-mesh! {:dir dir})]
      (try
        (assert-eq! "task persisted across restart"
                    (:task/state (mesh/task conn "p-1"))
                    :done)
        (assert-eq! "blackboard artifact persisted"
                    (:artifact/content (bus/latest-artifact conn "L-e2e" "plan"))
                    {:steps [:build :verify :rollback]})
        (assert-eq! "steer message persisted"
                    (count (bus/steers conn "L-e2e"))
                    1)
        (finally
          (h/close-mesh! m2))))
    (finally
      (ec.io.files/rm-rf dir)
      (ec.io.files/rm-rf (str dir ".blobs")))))

(println "ALL gen.harness v2 (mesh, bus, cap, stream) tests passed!")
:ok
