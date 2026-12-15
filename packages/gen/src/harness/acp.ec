;; gen.harness.acp — Native ACP (Agent Client Protocol) JSON-RPC 2.0 Client
;;
;; Controls ACP-compatible coding agents (Codex, Claude Code, Antigravity, etc.)
;; over stdio/PTY or ECVM vsock while mechanically enforcing `gen.harness` v2
;; containment invariants:
;;   - `session/new` attaches the per-task capability-scoped `gen.harness.mesh-mcp` server.
;;   - `session/request_permission` callbacks are gated fail-closed through
;;     `gen.harness.cap`, `gen.harness.guard` (Biscuit + write-scope contracts),
;;     and `:sandboxed?` (ECVM requirement for built-in edit/execute tools).
;;   - `session/update` streams token/tool telemetry into `mesh/step-check!` and
;;     `guard/detect-doom-loop`, triggering instant `session/cancel` + lease
;;     teardown on kill-switch, epoch fence, budget exhaustion, or thrashing.
;;   - Mid-flight operator `:steer` messages on `gen.harness.bus` interrupt and
;;     redirect the active prompt cleanly.

(ns ^:native gen.harness.acp
  "Native ACP JSON-RPC 2.0 client with permission gating, budgets, and steering."
  (:require [clojure.string :as str]
            [datom]
            [ecvm.control.client :as ecvm-client]
            [gen.harness.mesh :as mesh]
            [gen.harness.bus :as bus]
            [gen.harness.cap :as cap]
            [gen.harness.guard :as guard]))

(def ACP-PROTOCOL-VERSION 1)

(def ^:private MUTATING-KINDS
  #{"edit" "write" "delete" "move" "patch"})

(def ^:private EXEC-KINDS
  #{"execute" "shell" "terminal" "bash" "command"})

(def ^:private NETWORK-KINDS
  #{"fetch" "web" "http"})

(def ^:private READ-KINDS
  #{"read" "search" "think" "inspect"})

(defn- now-ms []
  (ec.core.time/system-time :millisecond))

(defn- gen-id [prefix]
  (str prefix "-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6))))

;; ── Line-Framed JSON-RPC 2.0 Transport ───────────────────────────────────────

(defn make-transport
  "Construct a newline-delimited JSON-RPC 2.0 transport.

   Accepts one of:
     {:send-fn (fn [line] ...) :recv-fn (fn [timeout-ms] line-or-nil) :close-fn (fn [] ...)}
     {:fd <unix/tcp/vsock fd>}
     {:pty-id <ec.pty/spawn id>}"
  [opts]
  (cond
    (and (fn? (:send-fn opts)) (fn? (:recv-fn opts)))
    {:send! (:send-fn opts)
     :recv! (:recv-fn opts)
     :close! (or (:close-fn opts) (fn [] :ok))}

    (int? (:fd opts))
    (let [fd (:fd opts)
          buf (atom "")]
      {:send! (fn [line] (ec.unix/write fd (str line "\n")))
       :recv! (fn [timeout-ms]
                (let [deadline (+ (now-ms) (or timeout-ms 5000))]
                  (loop []
                    (let [cur @buf
                          nl (str/index-of cur "\n")]
                      (cond
                        (and nl (>= nl 0))
                        (let [line (subs cur 0 nl)]
                          (reset! buf (subs cur (inc nl)))
                          line)

                        (>= (now-ms) deadline)
                        nil

                        :else
                        (let [ev (try (ec.pty/poll [] [fd] (min 50 (max 1 (- deadline (now-ms)))))
                                      (catch _ {:fds []}))]
                          (if (> (count (or (:fds ev) [])) 0)
                            (let [chunk (try (ec.unix/read fd 16384) (catch _ :closed))]
                              (if (or (= chunk :closed) (= chunk :eof) (nil? chunk))
                                nil
                                (do (swap! buf str (str chunk)) (recur))))
                            (recur))))))))
       :close! (fn [] (try (ec.unix/close fd) (catch _ nil)) :ok)})

    (int? (:pty-id opts))
    (let [pid (:pty-id opts)
          buf (atom "")]
      {:send! (fn [line] (ec.pty/write pid (str line "\n")))
       :recv! (fn [timeout-ms]
                (let [deadline (+ (now-ms) (or timeout-ms 5000))]
                  (loop []
                    (let [cur @buf
                          nl (str/index-of cur "\n")]
                      (cond
                        (and nl (>= nl 0))
                        (let [line (str/trim (subs cur 0 nl))]
                          (reset! buf (subs cur (inc nl)))
                          line)

                        (>= (now-ms) deadline)
                        nil

                        :else
                        (do
                          (try (ec.pty/poll [pid] [] (min 50 (max 1 (- deadline (now-ms))))) (catch _ nil))
                          (let [chunk (try (ec.pty/read pid) (catch _ nil))]
                            (when (and (string? chunk) (> (count chunk) 0))
                              (swap! buf str chunk)))
                          (if (try (ec.pty/alive? pid) (catch _ false))
                            (recur)
                            nil)))))))
       :close! (fn []
                 (try (ec.pty/kill pid) (catch _ nil))
                 (try (ec.pty/close pid) (catch _ nil))
                 :ok)})

    :else
    (throw (ex-info "make-transport requires :send-fn/:recv-fn, :fd, or :pty-id"
                    {:keys (vec (keys (or opts {})))}))))

;; ── Client State & Low-Level JSON-RPC I/O ────────────────────────────────────

(defn make-client
  "Create an ACP client bound to Datom `conn`, `transport`, and task containment options.

   `opts`:
     :task-id        — bound mesh task id
     :loop-id        — bound loop id (inferred from `:task-id` when omitted)
     :profile        — capability profile (inferred from task or `:read-facts`)
     :sandboxed?     — true ONLY when the ACP agent process runs inside an ECVM sandbox
     :root-pub       — optional Ed25519 root public key for Biscuit verification
     :token          — optional Biscuit token bound to this task
     :contract       — optional write-scope contract `{:allow-paths :deny-paths :protected-paths}`
     :doom-opts      — optional overrides for `guard/detect-doom-loop`
     :ecvm-vm        — optional ECVM lease atom closed on halt/cancel
     :kill-on-halt?  — close transport + ECVM lease immediately on halt (default true)
     :on-update      — optional `(fn [update-map] ...)` callback"
  [conn transport opts]
  (let [tid (:task-id opts)
        t (when tid (mesh/task conn tid))
        prof (or (:profile opts) (:task/profile t) :read-facts)
        lid (or (:loop-id opts) (:task/loop t))]
    {:conn conn
     :transport transport
     :task-id tid
     :loop-id lid
     :profile prof
     :sandboxed? (boolean (:sandboxed? opts))
     :root-pub (:root-pub opts)
     :token (:token opts)
     :contract (or (:contract opts) {})
     :doom-opts (or (:doom-opts opts) {})
     :ecvm-vm (:ecvm-vm opts)
     :kill-on-halt? (if (contains? opts :kill-on-halt?) (boolean (:kill-on-halt? opts)) true)
     :on-update (:on-update opts)
     :next-id (atom 0)
     :steer-cursor (atom 0)
     :telemetry (atom [])}))

(defn- send-msg! [client msg]
  ((:send! (:transport client)) (ec.data.json/encode msg)))

(defn- recv-msg! [client timeout-ms]
  (when-let [line ((:recv! (:transport client)) timeout-ms)]
    (let [t (str/trim (str line))]
      (when (> (count t) 0)
        (try (ec.data.json/decode t) (catch _ nil))))))

(defn- next-rpc-id! [client]
  (swap! (:next-id client) inc))

(defn- record-perm-audit! [client action allowed? reason meta-val]
  (when-let [conn (:conn client)]
    (try
      (datom/transact! conn [{:db/id -1
                              :cap.audit/id (gen-id "aud")
                              :cap.audit/loop (str (or (:loop-id client) ""))
                              :cap.audit/task (str (or (:task-id client) ""))
                              :cap.audit/profile (:profile client)
                              :cap.audit/action action
                              :cap.audit/allowed? (boolean allowed?)
                              :cap.audit/reason (str (or reason ""))
                              :cap.audit/meta (or meta-val {})
                              :cap.audit/at (now-ms)}])
      (catch _ nil))))

;; ── Mechanical `session/request_permission` Gating ───────────────────────────

(defn- extract-paths [tool-call]
  (let [locs (or (get tool-call "locations") [])
        loc-paths (keep #(when (map? %) (get % "path")) locs)
        raw-in (get tool-call "rawInput")
        in-path (when (map? raw-in)
                  (or (get raw-in "path") (get raw-in "file_path") (get raw-in "file")))]
    (vec (distinct (remove #(or (nil? %) (= "" %))
                           (cond-> (vec loc-paths)
                             in-path (conj in-path)))))))

(defn- pick-allow-option [options]
  (or (some (fn [o]
              (when (and (map? o)
                         (contains? #{"allow_once" "allow_always"} (get o "kind")))
                (get o "optionId")))
            (or options []))
      (some (fn [o]
              (when (and (map? o) (string? (get o "optionId")))
                (get o "optionId")))
            (or options []))
      "allow_once"))

(defn evaluate-permission
  "Mechanically evaluate an ACP `session/request_permission` request against the
   task's kill-switch, Biscuit token, capability profile, sandbox boundary, and
   write-scope contract. Records every decision in Datom `:cap.audit/*`.

   Returns `{:allowed? bool :reason kw :response acp-result-map}`."
  [client params]
  (let [conn (:conn client)
        prof (:profile client)
        sandboxed? (:sandboxed? client)
        contract (:contract client)
        tool-call (or (get params "toolCall") {})
        kind (str/lower-case (str (or (get tool-call "kind") "other")))
        title (str (or (get tool-call "title") ""))
        paths (extract-paths tool-call)
        options (or (get params "options") [])
        deny (fn [reason msg]
               (record-perm-audit! client :acp/permission false reason {:kind kind :title title :paths paths})
               {:allowed? false
                :reason reason
                :message msg
                :response {"outcome" {"outcome" "cancelled"}}})
        allow (fn [reason]
                (record-perm-audit! client :acp/permission true reason {:kind kind :title title :paths paths})
                {:allowed? true
                 :reason reason
                 :response {"outcome" {"outcome" "selected"
                                       "optionId" (pick-allow-option options)}}})]
    (cond
      ;; 1. Kill-switch and task state gate
      (and conn (mesh/killed? conn (:loop-id client)))
      (deny :killed "mesh or loop kill-switch is active")

      (and conn (:task-id client)
           (let [t (mesh/task conn (:task-id client))]
             (and t (not= :running (:task/state t)))))
      (deny :task-not-running "task is no longer running")

      ;; 2. Biscuit token cryptographic & epoch check
      (and (:root-pub client) (:token client)
           (not (:ok (guard/verify-token (:root-pub client) (:token client)
                                         {:conn conn
                                          :loop (:loop-id client)
                                          :task (:task-id client)}))))
      (deny :biscuit-invalid "Biscuit token invalid, expired, or stale epoch")

      ;; 3. Direct network fetch always blocked inside agent (must use gateway)
      (contains? NETWORK-KINDS kind)
      (deny :direct-network-forbidden "direct network access forbidden; use gateway via MCP")

      ;; 4. Mutating built-in tools (edit/write/delete/move)
      (contains? MUTATING-KINDS kind)
      (cond
        (not= prof :ecvm-sandbox)
        (deny :profile-forbids-mutation (str "profile " prof " forbids built-in " kind))

        (not sandboxed?)
        (deny :sandbox-required "built-in file mutation requires :sandboxed? true (ECVM)")

        :else
        (let [bad-path (some (fn [p]
                               (let [chk (guard/path-allowed? contract p)]
                                 (when-not (:allowed? chk) chk)))
                             paths)]
          (if bad-path
            (deny (:reason bad-path) (str "path denied by contract: " (:path bad-path)))
            (allow :sandbox-mutation-allowed))))

      ;; 5. Shell / execute built-in tools
      (contains? EXEC-KINDS kind)
      (cond
        (not (contains? #{:ecvm-sandbox :verify-only} prof))
        (deny :profile-forbids-exec (str "profile " prof " forbids built-in " kind))

        (not sandboxed?)
        (deny :sandbox-required "built-in shell execution requires :sandboxed? true (ECVM)")

        :else
        (allow :sandbox-exec-allowed))

      ;; 6. Read / search tools (still block :deny-paths)
      (contains? READ-KINDS kind)
      (let [denied-read (some (fn [p]
                                (some #(when (guard/path-matches? % p) p)
                                      (or (:deny-paths contract) [])))
                              paths)]
        (if denied-read
          (deny :deny-path (str "read blocked on deny-path: " denied-read))
          (allow :read-allowed)))

      ;; 7. Fail-closed on unknown tool kinds
      :else
      (deny :unknown-tool-kind (str "unrecognized ACP tool kind: " kind)))))

;; ── ACP Handshake, Session, Cancel & Reactive Prompt Pump ────────────────────

(defn initialize!
  "Perform ACP `initialize` handshake declaring profile-scoped client capabilities."
  ([client] (initialize! client {}))
  ([client opts]
   (let [id (next-rpc-id! client)
         allow-write? (and (= :ecvm-sandbox (:profile client)) (:sandboxed? client))
         allow-term? (and (contains? #{:ecvm-sandbox :verify-only} (:profile client)) (:sandboxed? client))
         req {"jsonrpc" "2.0"
              "id" id
              "method" "initialize"
              "params" {"protocolVersion" ACP-PROTOCOL-VERSION
                        "clientCapabilities" {"fs" {"readTextFile" true
                                                    "writeTextFile" allow-write?}
                                              "terminal" allow-term?}
                        "clientInfo" {"name" "enchant-harness-v2" "version" "2.0.0"}}}]
     (send-msg! client req)
     (let [resp (recv-msg! client (or (:timeout-ms opts) 5000))]
       (cond
         (nil? resp) {:error :timeout :message "ACP initialize timed out"}
         (contains? resp "error") {:error :rpc-error :details (get resp "error")}
         :else {:ok (get resp "result")})))))

(defn new-session!
  "Open an ACP session (`session/new`) injecting per-task `mcp-servers` descriptors."
  [client {:keys [cwd mcp-servers timeout-ms]}]
  (let [id (next-rpc-id! client)
        req {"jsonrpc" "2.0"
             "id" id
             "method" "session/new"
             "params" {"cwd" (or cwd ".")
                       "mcpServers" (vec (or mcp-servers []))}}]
    (send-msg! client req)
    (let [resp (recv-msg! client (or timeout-ms 5000))]
      (cond
        (nil? resp) {:error :timeout :message "ACP session/new timed out"}
        (contains? resp "error") {:error :rpc-error :details (get resp "error")}
        :else {:ok {:session-id (get-in resp ["result" "sessionId"])
                    :raw (get resp "result")}}))))

(defn cancel!
  "Send ACP `session/cancel` and optionally tear down ECVM lease & transport."
  ([client session-id] (cancel! client session-id {}))
  ([client session-id opts]
   (try
     (send-msg! client {"jsonrpc" "2.0"
                        "method" "session/cancel"
                        "params" {"sessionId" session-id}})
     (catch _ nil))
   (when (or (:kill? opts) (:kill-on-halt? client))
     (when (:ecvm-vm client)
       (try (ecvm-client/close! (:ecvm-vm client)) (catch _ nil)))
     (when (:close-transport? opts)
       (try ((:close! (:transport client))) (catch _ nil))))
   :cancelled))

(defn- update->telemetry [upd]
  (let [kind (get upd "sessionUpdate")
        status (get upd "status")
        t-kind (str/lower-case (str (or (get upd "kind") "")))
        err-txt (or (get upd "error")
                    (when (= status "failed") (str (or (get upd "title") "tool-failed"))))]
    (cond
      (or (= kind "tool_call") (= kind "tool_call_update"))
      {:action (if (contains? MUTATING-KINDS t-kind) :edit :tool)
       :target (first (extract-paths upd))
       :error err-txt
       :diff-bytes (or (get upd "diffBytes") 0)
       :tests-passed? (boolean (get upd "testsPassed"))}

      :else nil)))

(defn prompt!
  "Send `session/prompt` and pump ACP updates/permission requests until completion,
   mid-flight `:steer` interrupt, doom-loop trip, or `mesh/step-check!` halt.

   Returns:
     {:status :done    :text str :stop-reason ... :updates [...] :permissions [...]}
     {:status :steered :steers [...] :text str :updates [...]}
     {:status :halted  :halt kw :details map :text str :updates [...]}
     {:status :error   :error ...}"
  ([client session-id prompt-text] (prompt! client session-id prompt-text {}))
  ([client session-id prompt-text opts]
   (let [conn (:conn client)
         tid (:task-id client)
         lid (:loop-id client)
         timeout-ms (or (:timeout-ms opts) 30000)
         id (next-rpc-id! client)
         pre-chk (if (and conn tid)
                   (mesh/step-check! conn tid {:steps 1})
                   {:ok true})]
     (if-not (:ok pre-chk)
       (do
         (cancel! client session-id {:kill? true})
         {:status :halted :halt (:halt pre-chk) :details (:details pre-chk) :text "" :updates []})
       (do
         (send-msg! client {"jsonrpc" "2.0"
                            "id" id
                            "method" "session/prompt"
                            "params" {"sessionId" session-id
                                      "prompt" [{"type" "text" "text" (str prompt-text)}]}})
         (loop [chunks [] updates [] perms []]
           ;; Check for mid-flight operator steers before reading next frame
           (let [new-steers (if (and conn lid)
                              (bus/steers conn lid {:after-seq @(:steer-cursor client)})
                              [])]
             (if (seq new-steers)
               (do
                 (reset! (:steer-cursor client)
                         (reduce max @(:steer-cursor client) (map #(or (:msg/seq %) 0) new-steers)))
                 (cancel! client session-id {:kill? false})
                 {:status :steered
                  :steers new-steers
                  :text (str/join "" chunks)
                  :updates updates
                  :permissions perms})
               (let [msg (recv-msg! client timeout-ms)]
                 (cond
                   (nil? msg)
                   (do
                     (cancel! client session-id {:kill? true})
                     {:status :error :error :timeout :text (str/join "" chunks) :updates updates})

                   ;; Matching prompt completion response
                   (= (get msg "id") id)
                   (if (contains? msg "error")
                     {:status :error :error (get msg "error") :text (str/join "" chunks) :updates updates}
                     {:status :done
                      :stop-reason (get-in msg ["result" "stopReason"])
                      :text (str/join "" chunks)
                      :updates updates
                      :permissions perms})

                   ;; Agent asking client for permission -> gate mechanically!
                   (= (get msg "method") "session/request_permission")
                   (let [decision (evaluate-permission client (or (get msg "params") {}))]
                     (send-msg! client {"jsonrpc" "2.0"
                                        "id" (get msg "id")
                                        "result" (:response decision)})
                     (recur chunks updates (conj perms (dissoc decision :response))))

                   ;; Streaming agent update -> check budgets, kill-switch, doom-loop!
                   (= (get msg "method") "session/update")
                   (let [upd (or (get-in msg ["params" "update"]) (get msg "params") {})
                         u-kind (get upd "sessionUpdate")
                         chunk-txt (when (= u-kind "agent_message_chunk")
                                     (or (get-in upd ["content" "text"]) (get upd "text") ""))
                         toks (or (get upd "tokens") (get-in upd ["usage" "totalTokens"]) 0)
                         telem (update->telemetry upd)
                         _ (when telem (swap! (:telemetry client) conj telem))
                         _ (when (fn? (:on-update client))
                             (try ((:on-update client) upd) (catch _ nil)))
                         chk (if (and conn tid)
                               (mesh/step-check! conn tid {:tokens (max 0 toks)})
                               {:ok true})
                         doom (guard/detect-doom-loop @(:telemetry client) (:doom-opts client))
                         next-chunks (if (and (string? chunk-txt) (> (count chunk-txt) 0))
                                       (conj chunks chunk-txt)
                                       chunks)
                         next-updates (conj updates upd)]
                     (cond
                       (not (:ok chk))
                       (do
                         (cancel! client session-id {:kill? true})
                         {:status :halted
                          :halt (:halt chk)
                          :details (:details chk)
                          :text (str/join "" next-chunks)
                          :updates next-updates
                          :permissions perms})

                       (:tripped? doom)
                       (do
                         (cancel! client session-id {:kill? true})
                         (when (and conn tid)
                           (mesh/stop-task! conn tid (str "doom-loop:" (name (:reason doom)))))
                         {:status :halted
                          :halt :doom-loop
                          :details doom
                          :text (str/join "" next-chunks)
                          :updates next-updates
                          :permissions perms})

                       :else
                       (recur next-chunks next-updates perms)))

                   :else
                   (recur chunks updates perms)))))))))))

(defn make-acp-worker
  "Wrap an initialized ACP `client` + `session-id` as a `step-fn` compatible with
   `gen.harness/run-task!`. Automatically folds mid-flight `:steer` instructions
   into the next prompt turn."
  [client session-id initial-prompt]
  (fn [{:keys [step steers state]}]
    (let [prompt-text (cond
                        (seq steers)
                        (str "Operator steer:\n"
                             (str/join "\n" (map #(or (get-in % [:msg/body :instruction])
                                                      (pr-str (:msg/body %)))
                                                 steers)))
                        (= step 1) (str initial-prompt)
                        :else (str (or (:next-prompt state) "Continue and finish.")))
          res (prompt! client session-id prompt-text)]
      (case (:status res)
        :done {:done {:text (:text res)
                      :stop-reason (:stop-reason res)
                      :permissions (:permissions res)}}
        :steered {:continue {:steered-by (:steers res) :last-text (:text res)}}
        :halted {:error {:halt (:halt res) :details (:details res)}}
        {:error (:error res)}))))
