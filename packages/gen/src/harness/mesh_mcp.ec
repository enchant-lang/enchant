;; gen.harness.mesh-mcp — Per-Task Capability-Scoped Native MCP Server
;;
;; Exposes the Datom Task Mesh (`mesh`, `bus`, `blackboard`, `cap`) to an
;; ACP-controlled or external agent over MCP JSON-RPC 2.0 (stdio/vsock or
;; loopback HTTP), strictly scoped to ONE task's capability profile and
;; Ed25519 Biscuit token:
;;   - `tools/list` ONLY advertises tools allowed by the task's profile and
;;     attenuated Biscuit claims (zero ambient host eval).
;;   - Every `tools/call` verifies the Biscuit chain + live fencing epoch +
;;     kill-switch + task budget before invoking `gen.harness.cap/invoke!`.
;;   - `mcp-server-descriptor` emits the exact `mcpServers` object expected by
;;     ACP `session/new`.

(ns ^:native gen.harness.mesh-mcp
  "Per-task capability-scoped native MCP JSON-RPC 2.0 server over gen.harness."
  (:require [clojure.edn :as edn]
            [clojure.string :as str]
            [gen.harness.mesh :as mesh]
            [gen.harness.bus :as bus]
            [gen.harness.cap :as cap]
            [gen.harness.guard :as guard]))

(def PROTOCOL-VERSION "2025-06-18")

(def ^:private TOOL-CATALOG
  [{:name "task_status"
    :action nil
    :description "Inspect this task's current state, fencing epoch, remaining budget, and unread steer count."
    :inputSchema {"type" "object" "properties" {}}}

   {:name "mesh_query"
    :action :datom/query
    :description "Run a read-only Datalog query (EDN string) against the immutable Datom snapshot."
    :inputSchema {"type" "object"
                  "properties" {"query" {"type" "string" "description" "EDN Datalog query vector"}
                                "inputs" {"type" "array" "description" "Optional query inputs"}}
                  "required" ["query"]}}

   {:name "mesh_entity"
    :action :datom/entity
    :description "Fetch a single Datom entity by numeric eid or lookup-ref [attr val] (EDN string)."
    :inputSchema {"type" "object"
                  "properties" {"eid" {"type" "string" "description" "Entity id or lookup ref as EDN"}}
                  "required" ["eid"]}}

   {:name "mesh_speculate"
    :action :datom/speculate
    :description "Speculatively evaluate Datom tx-data (EDN string) via datom/with without committing to the live DB."
    :inputSchema {"type" "object"
                  "properties" {"tx_data" {"type" "string" "description" "EDN vector of transaction forms"}}
                  "required" ["tx_data"]}}

   {:name "bus_inbox"
    :action :bus/read
    :description "Read typed messages on this loop's Datom bus, filtered by role, topic, kind, or after_seq cursor."
    :inputSchema {"type" "object"
                  "properties" {"role" {"type" "string"}
                                "kind" {"type" "string"}
                                "topic" {"type" "string"}
                                "after_seq" {"type" "integer"}
                                "limit" {"type" "integer"}}}}

   {:name "bus_post"
    :action :bus/post
    :description "Append a typed message (:evidence | :plan | :artifact | :objection | :verdict) to the loop bus."
    :inputSchema {"type" "object"
                  "properties" {"to" {"type" "string" "description" "Target task id, role (e.g. ':verifier'), or ':broadcast'"}
                                "kind" {"type" "string" "description" "Message kind permitted by this profile"}
                                "topic" {"type" "string"}
                                "body" {"description" "Structured message body"}
                                "artifact_ref" {"type" "string"}
                                "reply_to" {"type" "string"}}
                  "required" ["kind" "body"]}}

   {:name "blackboard_get"
    :action :bus/get-artifact
    :description "Fetch a blackboard artifact by ref or inspect the full per-loop blackboard snapshot."
    :inputSchema {"type" "object"
                  "properties" {"ref" {"type" "string" "description" "Artifact ref bb://...; omit for full blackboard"}
                                "key" {"type" "string" "description" "Optional slot key to fetch latest version"}}}}

   {:name "blackboard_put"
    :action :bus/put-artifact
    :description "Store a content-addressed SHA-256 artifact on this loop's shared Blackboard."
    :inputSchema {"type" "object"
                  "properties" {"key" {"type" "string" "description" "Logical blackboard slot name (e.g. 'plan', 'patch')"}
                                "content" {"description" "Artifact content (string or structured JSON)"}
                                "media_type" {"type" "string"}
                                "announce" {"type" "boolean"}}
                  "required" ["key" "content"]}}

   {:name "ecvm_exec"
    :action :ecvm/exec
    :description "Run a command inside this task's isolated ECVM microVM lease (zero host execution)."
    :inputSchema {"type" "object"
                  "properties" {"cmd" {"type" "string" "description" "Shell command to execute inside ECVM"}
                                "timeout_ms" {"type" "integer"}}
                  "required" ["cmd"]}}

   {:name "publish_emit"
    :action :publish/emit
    :description "Emit an approved release/publish action bound to a verified blackboard SHA-256 digest."
    :inputSchema {"type" "object"
                  "properties" {"target" {"type" "string" "description" "Publish target"}
                                "digest" {"type" "string" "description" "SHA-256 digest of verified artifact"}
                                "payload" {"description" "Publish payload"}}
                  "required" ["target" "digest"]}}])

(defn- to-json-safe
  "Normalize Enchant values (keywords, sets, symbols) into JSON-encodable structures."
  [v]
  (cond
    (nil? v) nil
    (or (string? v) (number? v) (boolean? v)) v
    (keyword? v) (name v)
    (symbol? v) (str v)
    (map? v) (reduce (fn [acc k]
                       (assoc acc (if (keyword? k) (name k) (str k))
                              (to-json-safe (get v k))))
                     {}
                     (keys v))
    (or (vector? v) (list? v) (set? v) (sequential? v)) (mapv to-json-safe v)
    :else (str v)))

(def ^:private ALLOWED-KINDS
  {"evidence" :evidence
   "plan" :plan
   "artifact" :artifact
   "objection" :objection
   "verdict" :verdict
   "steer" :steer})

(def ^:private ALLOWED-ROLES
  {"broadcast" :broadcast
   "planner" :planner
   "builder" :builder
   "verifier" :verifier
   "publisher" :publisher
   "scout" :scout
   "worker" :worker
   "operator" :operator})

(def ^:private ALLOWED-TOPICS
  (merge ALLOWED-KINDS
         {"gate-evidence" :gate-evidence
          "status" :status
          "review" :review}))

(defn- strip-colon [s]
  (let [t (str/trim (str (or s "")))]
    (if (str/starts-with? t ":") (subs t 1) t)))

(defn- lookup-kw [table s]
  (when (and (string? s) (> (count (str/trim s)) 0))
    (get table (strip-colon s))))

(defn- parse-recipient [s]
  (cond
    (or (nil? s) (= s "")) :broadcast
    (keyword? s) s
    (and (string? s) (str/starts-with? s ":"))
    (or (get ALLOWED-ROLES (subs s 1)) (str s))
    :else (str s)))

(defn- effective-actions [srv]
  (let [p-actions (or (:actions (cap/profile (:profile srv))) #{})]
    (if (and (:root-pub srv) (:token srv))
      (let [v (guard/verify-token (:root-pub srv) (:token srv)
                                  {:conn (:conn srv)
                                   :loop (:loop-id srv)
                                   :task (:task-id srv)})]
        (if (:ok v)
          (set (filter #(contains? p-actions %) (get-in v [:claims :actions])))
          #{}))
      p-actions)))

(defn tools-for-server
  "Return the MCP `tools/list` descriptor vector filtered to actions allowed by
   this server's capability profile and Biscuit token."
  [srv]
  (let [allowed (effective-actions srv)]
    (vec
     (keep (fn [spec]
             (when (or (nil? (:action spec))
                       (contains? allowed (:action spec)))
               {"name" (:name spec)
                "description" (:description spec)
                "inputSchema" (:inputSchema spec)}))
           TOOL-CATALOG))))

(defn- instructions-for [srv]
  (let [p (cap/profile (:profile srv))
        c (:contract srv)]
    (str "Enchant Harness v2 scoped MCP server.\n"
         "Loop: " (or (:loop-id srv) "unbound")
         " | Task: " (or (:task-id srv) "unbound")
         " | Profile: " (name (:profile srv)) "\n"
         (when (:doc p) (str "Capability: " (:doc p) "\n"))
         (when (seq (:allow-paths c)) (str "Allowed write paths: " (str/join ", " (:allow-paths c)) "\n"))
         (when (seq (:deny-paths c)) (str "Forbidden paths: " (str/join ", " (:deny-paths c)) "\n"))
         "Check bus_inbox for steers/objections and publish outputs as blackboard artifacts.")))

(defn make-server
  "Construct a per-task capability-scoped MCP server over Datom connection `conn`.

   `opts`:
     :task-id    — bound task id
     :loop-id    — bound loop id (inferred from `:task-id` when omitted)
     :profile    — capability profile (inferred from `:task-id` or `:read-facts`)
     :root-pub   — optional Ed25519 root public key for Biscuit verification
     :token      — optional Biscuit token bound to this task
     :contract   — optional write-scope contract `{:allow-paths :deny-paths ...}`
     :secrets    — optional secret strings for egress DLP scrubbing
     :dlp-mode   — `:redact` (default) or `:block`
     :policy / :gateway-fn / :ecvm-vm / :ecvm-fn / :publish-fn / :audit-gateway?
                 — forwarded to `gen.harness.cap/make-runner`"
  [conn opts]
  (let [runner (cap/make-runner conn opts)]
    {:conn conn
     :runner runner
     :task-id (:task-id runner)
     :loop-id (:loop-id runner)
     :profile (:profile runner)
     :root-pub (:root-pub opts)
     :token (:token opts)
     :contract (or (:contract opts) {})
     :secrets (or (:secrets opts) [])
     :dlp-mode (or (:dlp-mode opts) :redact)}))

(defn- rpc-ok [id result]
  {"jsonrpc" "2.0" "id" id "result" result})

(defn- rpc-err [id code message]
  {"jsonrpc" "2.0" "id" id "error" {"code" code "message" (str message)}})

(defn- tool-ok [data]
  (let [safe (to-json-safe data)]
    {"content" [{"type" "text" "text" (ec.data.json/encode safe)}]
     "structuredContent" safe
     "isError" false}))

(defn- tool-err [reason message details]
  (let [payload (to-json-safe (merge {:error reason :message message} (or details {})))]
    {"content" [{"type" "text" "text" (ec.data.json/encode payload)}]
     "structuredContent" payload
     "isError" true}))

(defn- parse-edn-arg [s]
  (if (string? s)
    (try {:ok (edn/read-string s)} (catch e {:error (str "invalid EDN: " e)}))
    {:ok s}))

(defn- check-gates [srv action]
  (let [conn (:conn srv)]
    (cond
      ;; 1. Biscuit cryptographic verification + live epoch/kill-switch
      (and (:root-pub srv) (:token srv))
      (let [v (guard/verify-token (:root-pub srv) (:token srv)
                                  (cond-> {:conn conn
                                           :loop (:loop-id srv)
                                           :task (:task-id srv)}
                                    action (assoc :action action)))]
        (if-not (:ok v)
          {:denied true :reason (:reason v) :message (str "biscuit verification failed: " (:reason v))}
          nil))

      ;; 2. Direct kill-switch check when no Biscuit is attached
      (mesh/killed? conn (:loop-id srv))
      {:denied true :reason :killed :message "mesh or loop kill-switch is active"}

      :else nil)))

(defn- dispatch-tool [srv tool-name args]
  (let [spec (first (filter #(= tool-name (:name %)) TOOL-CATALOG))]
    (if-not spec
      (tool-err :unknown-tool (str "unknown or unpermitted tool: " tool-name) nil)
      (let [action (:action spec)
            gate (check-gates srv action)]
        (if gate
          (tool-err (:reason gate) (:message gate) nil)
          ;; Enforce task step-check (lease TTL, epoch, budget) on mutating/tool calls
          (let [step-chk (if (and (:task-id srv) (some? action))
                           (mesh/step-check! (:conn srv) (:task-id srv) {:steps 1})
                           {:ok true})]
            (if-not (:ok step-chk)
              (tool-err (:halt step-chk) (str "task halted: " (:halt step-chk)) (:details step-chk))
              (let [runner (:runner srv)]
                (case tool-name
                  "task_status"
                  (let [t (when (:task-id srv) (mesh/task (:conn srv) (:task-id srv)))
                        lp (when (:loop-id srv) (mesh/loop-info (:conn srv) (:loop-id srv)))
                        st-cnt (if (:loop-id srv) (count (bus/steers (:conn srv) (:loop-id srv))) 0)]
                    (tool-ok {:task (when t (select-keys t [:task/id :task/loop :task/role :task/state :task/profile :task/budget]))
                              :loop (when lp (select-keys lp [:loop/id :loop/state :loop/epoch :loop/killed?]))
                              :steers-count st-cnt}))

                  "mesh_query"
                  (let [pq (parse-edn-arg (get args "query"))]
                    (if (:error pq)
                      (tool-err :invalid-query (:error pq) nil)
                      (let [r (cap/invoke! runner :datom/query {:query (:ok pq)
                                                                :inputs (vec (or (get args "inputs") []))})]
                        (if (:ok r) (tool-ok {:rows (vec (:ok r))}) (tool-err (or (:reason r) (:error r)) (:message r) nil)))))

                  "mesh_entity"
                  (let [pe (parse-edn-arg (get args "eid"))]
                    (if (:error pe)
                      (tool-err :invalid-eid (:error pe) nil)
                      (let [r (cap/invoke! runner :datom/entity {:eid (:ok pe)})]
                        (if (contains? r :ok) (tool-ok {:entity (:ok r)}) (tool-err (or (:reason r) (:error r)) (:message r) nil)))))

                  "mesh_speculate"
                  (let [pt (parse-edn-arg (get args "tx_data"))]
                    (if (:error pt)
                      (tool-err :invalid-tx (:error pt) nil)
                      (let [r (cap/invoke! runner :datom/speculate {:tx-data (:ok pt)})]
                        (if (:ok r)
                          (tool-ok {:tx-datoms-count (count (:tx-datoms (:ok r)))
                                    :tempids (:tempids (:ok r))})
                          (tool-err (or (:reason r) (:error r)) (:message r) nil)))))

                  "bus_inbox"
                  (let [q (cond-> {}
                            (get args "role") (assoc :role (lookup-kw ALLOWED-ROLES (get args "role")))
                            (get args "kind") (assoc :kind (lookup-kw ALLOWED-KINDS (get args "kind")))
                            (get args "topic") (assoc :topic (lookup-kw ALLOWED-TOPICS (get args "topic")))
                            (get args "after_seq") (assoc :after-seq (get args "after_seq"))
                            (get args "limit") (assoc :limit (get args "limit")))
                        r (cap/invoke! runner :bus/read q)]
                    (if (:ok r) (tool-ok {:messages (:ok r)}) (tool-err (or (:reason r) (:error r)) (:message r) nil)))

                  "bus_post"
                  (let [raw-body (get args "body")
                        dlp-res (guard/scrub-egress raw-body (:secrets srv) (:dlp-mode srv))]
                    (if (:blocked? dlp-res)
                      (tool-err :dlp-blocked "egress DLP blocked secret in message body" {:kinds (:kinds dlp-res)})
                      (let [body-val (if (> (:hits dlp-res) 0) (:text dlp-res) raw-body)
                            msg (cond-> {:to (parse-recipient (get args "to"))
                                         :kind (lookup-kw ALLOWED-KINDS (get args "kind"))
                                         :body body-val}
                                  (get args "topic") (assoc :topic (or (lookup-kw ALLOWED-TOPICS (get args "topic"))
                                                                       (lookup-kw ALLOWED-KINDS (get args "kind"))))
                                  (get args "artifact_ref") (assoc :artifact-ref (get args "artifact_ref"))
                                  (get args "reply_to") (assoc :reply-to (get args "reply_to")))
                            r (cap/invoke! runner :bus/post msg)]
                        (if (:ok r) (tool-ok {:message (:ok r)}) (tool-err (or (:reason r) (:error r)) (:message r) nil)))))

                  "blackboard_get"
                  (let [ref (get args "ref")
                        k (get args "key")]
                    (cond
                      (and (string? ref) (> (count ref) 0))
                      (let [r (cap/invoke! runner :bus/get-artifact {:ref ref})]
                        (if (contains? r :ok) (tool-ok {:artifact (:ok r)}) (tool-err (or (:reason r) (:error r)) (:message r) nil)))

                      (and (string? k) (> (count k) 0))
                      (let [r (cap/invoke! runner :bus/blackboard {})]
                        (if (:ok r) (tool-ok {:artifact (get (:ok r) k)}) (tool-err (or (:reason r) (:error r)) (:message r) nil)))

                      :else
                      (let [r (cap/invoke! runner :bus/blackboard {})]
                        (if (:ok r) (tool-ok {:blackboard (:ok r)}) (tool-err (or (:reason r) (:error r)) (:message r) nil)))))

                  "blackboard_put"
                  (let [raw-content (get args "content")
                        dlp-res (guard/scrub-egress raw-content (:secrets srv) (:dlp-mode srv))]
                    (if (:blocked? dlp-res)
                      (tool-err :dlp-blocked "egress DLP blocked secret in blackboard artifact" {:kinds (:kinds dlp-res)})
                      (let [content-val (if (> (:hits dlp-res) 0) (:text dlp-res) raw-content)
                            spec (cond-> {:key (get args "key")
                                          :content content-val}
                                   (get args "media_type") (assoc :media-type (get args "media_type"))
                                   (contains? args "announce") (assoc :announce? (boolean (get args "announce"))))
                            r (cap/invoke! runner :bus/put-artifact spec)]
                        (if (:ok r) (tool-ok {:artifact (:ok r)}) (tool-err (or (:reason r) (:error r)) (:message r) nil)))))

                  "ecvm_exec"
                  (let [r (cap/invoke! runner :ecvm/exec {:cmd (get args "cmd")
                                                          :timeout-ms (get args "timeout_ms")})]
                    (if (:ok r) (tool-ok (:ok r)) (tool-err (or (:reason r) (:error r)) (:message r) nil)))

                  "publish_emit"
                  (let [r (cap/invoke! runner :publish/emit {:target (get args "target")
                                                             :digest (get args "digest")
                                                             :payload (get args "payload")})]
                    (if (:ok r) (tool-ok (:ok r)) (tool-err (or (:reason r) (:error r)) (:message r) nil)))

                  (tool-err :unknown-tool (str "unhandled tool: " tool-name) nil))))))))))

(defn handle-request
  "Process a decoded MCP JSON-RPC 2.0 request map and return the response map,
   or `nil` for notifications (messages without an `id`)."
  [srv req]
  (if-not (map? req)
    (rpc-err nil -32600 "invalid JSON-RPC request")
    (let [id (get req "id")
          has-id? (contains? req "id")
          method (get req "method")
          params (or (get req "params") {})]
      (cond
        (not (string? method))
        (when has-id? (rpc-err id -32600 "missing method"))

        (not has-id?)
        nil

        (= method "initialize")
        (rpc-ok id {"protocolVersion" (or (get params "protocolVersion") PROTOCOL-VERSION)
                    "capabilities" {"tools" {}}
                    "serverInfo" {"name" "enchant-harness-mesh" "version" "2.0.0"}
                    "instructions" (instructions-for srv)})

        (= method "ping")
        (rpc-ok id {})

        (= method "tools/list")
        (rpc-ok id {"tools" (tools-for-server srv)})

        (= method "tools/call")
        (let [tname (get params "name")
              targs (or (get params "arguments") {})]
          (if-not (string? tname)
            (rpc-err id -32602 "tools/call requires string params.name")
            (rpc-ok id (dispatch-tool srv tname targs))))

        :else
        (rpc-err id -32601 (str "method not found: " method))))))

(defn handle-json-line
  "Decode one JSON-RPC line, dispatch against `srv`, and return encoded JSON string or `nil`."
  [srv line]
  (let [trimmed (str/trim (str (or line "")))]
    (when (> (count trimmed) 0)
      (let [parsed (try (ec.data.json/decode trimmed) (catch _ :parse-error))
            resp (if (= parsed :parse-error)
                   (rpc-err nil -32700 "JSON parse error")
                   (handle-request srv parsed))]
        (when resp
          (ec.data.json/encode resp))))))

(defn serve-stdio!
  "Run a newline-delimited JSON-RPC 2.0 MCP loop over `(read-line-fn)` and `(write-line-fn s)`."
  [srv read-line-fn write-line-fn]
  (loop [handled 0]
    (let [line (read-line-fn)]
      (if (nil? line)
        {:handled handled}
        (do
          (when-let [out (handle-json-line srv line)]
            (write-line-fn out))
          (recur (inc handled)))))))

(defn mcp-server-descriptor
  "Build an ACP `session/new` `mcpServers` entry map for either HTTP or stdio transport."
  [{:keys [name url bearer-token command args env]}]
  (if url
    {"name" (or name "enchant-harness-mesh")
     "type" "http"
     "url" url
     "headers" (if bearer-token
                 [{"name" "Authorization" "value" (str "Bearer " bearer-token)}]
                 [])}
    {"name" (or name "enchant-harness-mesh")
     "command" (str command)
     "args" (vec (or args []))
     "env" (vec (map (fn [[k v]] {"name" (str k) "value" (str v)}) (seq (or env {}))))}))

(defn- parse-http-req [raw]
  (let [sep (str/index-of raw "\r\n\r\n")]
    (when (and sep (>= sep 0))
      (let [head (subs raw 0 sep)
            body (subs raw (+ sep 4))
            lines (str/split head #"\r\n")
            req-line (first lines)
            parts (str/split (or req-line "") #" ")
            headers (reduce (fn [acc ln]
                              (let [ci (str/index-of ln ":")]
                                (if (and ci (> ci 0))
                                  (assoc acc (str/lower-case (str/trim (subs ln 0 ci)))
                                         (str/trim (subs ln (inc ci))))
                                  acc)))
                            {}
                            (rest lines))]
        {:method (first parts)
         :path (second parts)
         :headers headers
         :body body}))))

(defn- http-resp [status body-str]
  (let [status-text (case status 200 "OK" 204 "No Content" 401 "Unauthorized" 404 "Not Found" "Bad Request")]
    (str "HTTP/1.1 " status " " status-text "\r\n"
         "Content-Type: application/json\r\n"
         "Content-Length: " (ec.str/byte-size body-str) "\r\n"
         "Connection: close\r\n\r\n"
         body-str)))

(defn serve-http!
  "Serve `srv` on a loopback HTTP `/mcp` endpoint with bearer-token authentication.
   `opts`: `{:port 18717 :token \"...\"}` (a random bearer token is minted when omitted).
   Returns `{:url :port :token :descriptor :stop!}`."
  ([srv] (serve-http! srv {}))
  ([srv opts]
   (let [port (or (:port opts) (+ 28000 (mod (ec.sys/unique-id) 20000)))
         token (or (:token opts) (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 16)))
         lfd (ec.tcp/listen "127.0.0.1" port)
         stopped? (atom false)
         url (str "http://127.0.0.1:" port "/mcp")
         pid (spawn
              (fn []
                (loop []
                  (when-not @stopped?
                    (let [ev (try (ec.pty/poll [] [lfd] 50) (catch _ {:fds []}))]
                      (when (> (count (or (:fds ev) [])) 0)
                        (let [cfd (try (ec.tcp/accept lfd) (catch _ nil))]
                          (when (and (int? cfd) (>= cfd 0))
                            (try
                              (ec.pty/poll [] [cfd] 200)
                              (let [chunk (try (str (ec.unix/read cfd 65536)) (catch _ ""))
                                    req (parse-http-req chunk)
                                    auth (get-in req [:headers "authorization"])
                                    want (str "Bearer " token)]
                                (cond
                                  (nil? req)
                                  (ec.unix/write cfd (http-resp 400 "{\"error\":\"bad-request\"}"))

                                  (not= auth want)
                                  (ec.unix/write cfd (http-resp 401 "{\"error\":\"unauthorized\"}"))

                                  (not= (:path req) "/mcp")
                                  (ec.unix/write cfd (http-resp 404 "{\"error\":\"not-found\"}"))

                                  :else
                                  (let [out (handle-json-line srv (:body req))]
                                    (if out
                                      (ec.unix/write cfd (http-resp 200 out))
                                      (ec.unix/write cfd (http-resp 204 ""))))))
                              (catch _ nil)
                              (finally
                                (try (ec.unix/close cfd) (catch _ nil))))))))
                    (recur)))
                (try (ec.unix/close lfd) (catch _ nil))))]
     {:url url
      :port port
      :token token
      :pid pid
      :descriptor (mcp-server-descriptor {:name "enchant-harness-mesh"
                                          :url url
                                          :bearer-token token})
      :stop! (fn []
               (reset! stopped? true)
               (try (ec.unix/close lfd) (catch _ nil))
               :ok)})))
