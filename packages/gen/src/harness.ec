;; gen.harness — Native Enchant Harness & Async LLM Runtime (zero BEAM, zero subprocesses)
;;
;; Unified upstream Enchant Native module combining:
;;   - Non-blocking TCP HTTP client for OpenAI-compatible providers (DeepSeek / OpenRouter / local gateway)
;;   - Fast structured JSON micro-calls (tab titles, 1-line summaries, 1-tap reply chips, thread briefs)
;;   - Full `.bl.org` agentic harness turns (`copilot-turn-async!`) that extract and evaluate
;;     `#+begin_src enchant` cells live in-process against the host VM.
;;
;; Event-loop integration (for loom-mux, workbench, etc.):
;;   1. Include `(gen.harness/pending-fds)` in your `ec.pty/poll` extra-fds list.
;;   2. For each ready fd in `(gen.harness/pending-fds)`, call `(gen.harness/drain-fd! fd)`.

(ns ^:native gen.harness
  (:require [datom]
            [datom.store.ec :as store-ec]
            [gen.harness.mesh :as mesh]
            [gen.harness.bus :as bus]
            [gen.harness.cap :as cap]
            [gen.harness.stream :as stream]))

(def *pending-fds* (atom {}))

(defn- env-or [k fallback]
  (let [v (try (ec.sys/env k) (catch _ nil))]
    (if (and (string? v) (> (count v) 0)) v fallback)))

(defn- now-ms []
  (ec.core.time/system-time :millisecond))

(defn- parse-int-safe [s default-val]
  (if (int? s)
    s
    (if (and (string? s) (> (count s) 0))
      (let [p (try (Integer/parse (trim s) 10) (catch _ nil))]
        (cond
          (int? p) p
          (and (tuple? p) (int? (elem p 0))) (elem p 0)
          :else default-val))
      default-val)))

(defn parse-http-url [u]
  (let [s (str (or u "http://127.0.0.1:18080/deepseek"))
        no-scheme (if (starts-with? s "http://") (subs s 7 (count s)) s)
        slash-idx (index-of no-scheme "/")
        hostport (if (and (some? slash-idx) (>= slash-idx 0)) (subs no-scheme 0 slash-idx) no-scheme)
        path (if (and (some? slash-idx) (>= slash-idx 0)) (subs no-scheme slash-idx (count no-scheme)) "")
        col-idx (index-of hostport ":")
        host (if (and (some? col-idx) (>= col-idx 0)) (subs hostport 0 col-idx) hostport)
        port (if (and (some? col-idx) (>= col-idx 0)) (parse-int-safe (subs hostport (+ col-idx 1) (count hostport)) 80) 80)]
    {:host host :port port :path path}))

(defn default-provider
  "Resolve the default LLM provider from environment (prefers local service-gateway DeepSeek)."
  ([] (default-provider {}))
  ([overrides]
   (merge {:base-url (env-or "DEEPSEEK_BASE_URL" "http://127.0.0.1:18080/deepseek")
           :api-key  (env-or "DEEPSEEK_API_KEY" "gateway")
           :model    (env-or "LOOMUX_HARNESS_MODEL" "deepseek-chat")
           :temperature 0.2
           :max-tokens 128}
          overrides)))

(defn content-of
  "Extract assistant text from a chat-completions JSON string.
   Returns {:ok text} | {:error {:truncated usage}} | {:error reason}."
  [json-str]
  (let [parsed (try (ec.data.json/decode json-str) (catch _ nil))]
    (if-not (map? parsed)
      {:error "invalid-json"}
      (let [choices (get parsed "choices")]
        (if (or (nil? choices) (not (sequential? choices)) (= (count choices) 0))
          {:error (or (get parsed "error") "no-choices")}
          (let [ch0 (first choices)
                msg (when (map? ch0) (get ch0 "message"))
                txt (when (map? msg) (get msg "content"))
                reason (when (map? ch0) (get ch0 "finish_reason"))]
            (cond
              (and (string? txt) (> (count (trim txt)) 0))
              {:ok txt}

              (= reason "length")
              {:error {:truncated (get parsed "usage")}}

              :else
              {:error "empty-content"})))))))

(defn extract-http-json
  "Extract the JSON object body from a raw HTTP/1.1 response (handles chunked bodies)."
  [http-resp]
  (let [sep (index-of http-resp "\r\n\r\n")]
    (if (or (nil? sep) (< sep 0))
      nil
      (let [body (subs http-resp (+ sep 4) (count http-resp))
            o-idx (index-of body "{")]
        (if (and (some? o-idx) (>= o-idx 0))
          (subs body o-idx (count body))
          nil)))))

(defn parse-json-from-text
  "Extract and decode the first JSON object from model text (handles ```json fences)."
  [text]
  (let [s (str (or text ""))
        o-idx (index-of s "{")]
    (if (or (nil? o-idx) (< o-idx 0))
      nil
      (let [sub (subs s o-idx (count s))
            ;; Find last '}'
            r-idx (loop [i (- (count sub) 1)]
                    (if (< i 0)
                      -1
                      (if (= (subs sub i (+ i 1)) "}") i (recur (- i 1)))))]
        (if (>= r-idx 0)
          (try (ec.data.json/decode (subs sub 0 (+ r-idx 1))) (catch _ nil))
          nil)))))

(defn clean-short-title [raw]
  (let [s1 (trim (or (first (String/split (str (or raw "")) "\n")) ""))
        n (count s1)
        s2 (loop [a 0 b n]
             (if (>= a b)
               ""
               (let [ch-a (subs s1 a (+ a 1))
                     ch-b (subs s1 (- b 1) b)
                     strip-l? (or (= ch-a "\"") (= ch-a "'") (= ch-a "`") (= ch-a " "))
                     strip-r? (or (= ch-b "\"") (= ch-b "'") (= ch-b "`") (= ch-b ".") (= ch-b ",") (= ch-b ";") (= ch-b ":") (= ch-b "!") (= ch-b " "))]
                 (cond
                   strip-l? (recur (+ a 1) b)
                   strip-r? (recur a (- b 1))
                   :else (subs s1 a b)))))]
    (if (> (count s2) 22) (subs s2 0 22) s2)))

(defn- build-http-post [prov messages]
  (let [u (parse-http-url (:base-url prov))
        body (ec.data.json/encode {:model (:model prov)
                              :max_tokens (or (:max-tokens prov) 128)
                              :temperature (or (:temperature prov) 0.2)
                              :messages messages})
        req (str "POST " (:path u) "/chat/completions HTTP/1.1\r\n"
                 "Host: " (:host u) ":" (:port u) "\r\n"
                 "Content-Type: application/json\r\n"
                 "Authorization: Bearer " (:api-key prov) "\r\n"
                 "Connection: close\r\n"
                 "Content-Length: " (ec.str/byte-size body) "\r\n\r\n"
                 body)]
    {:url u :req req}))

;; ── Async Non-Blocking Event-Loop Engine ─────────────────────────────────────

(defn pending-fds
  "Return vector of active in-flight LLM socket fds for inclusion in `ec.pty/poll`."
  []
  (vec (keys @*pending-fds*)))

(defn submit-async!
  "Open a non-blocking HTTP request to `prov` with `messages`, registering `on-done`
   (fn [res] ...) to be invoked when the response completes inside `drain-fd!`."
  [prov messages on-done]
  (let [{:keys [url req]} (build-http-post prov messages)]
    (try
      (let [fd (ec.tcp/connect (:host url) (:port url))]
        (ec.unix/write fd req)
        (swap! *pending-fds* assoc fd {:buf "" :on-done on-done :start (now-ms)})
        fd)
      (catch e
        (try (on-done {:error (str e)}) (catch _ nil))
        nil))))

(defn drain-fd!
  "Read available bytes from a ready harness socket fd. When complete, closes fd
   and invokes its `:on-done` callback with `{:ok text}` or `{:error ...}`."
  [fd]
  (let [entry (get @*pending-fds* fd)]
    (when entry
      (let [chunk (try (ec.unix/read fd 16384) (catch _ :closed))]
        (cond
          (or (= chunk :closed) (= chunk :eof) (nil? chunk))
          (let [jstr (extract-http-json (:buf entry))
                res (if jstr (content-of jstr) {:error "incomplete-http"})]
            (try (ec.unix/close fd) (catch _ nil))
            (swap! *pending-fds* dissoc fd)
            (try ((:on-done entry) res) (catch _ nil)))

          :else
          (let [nbuf (str (:buf entry) (str chunk))
                jstr (extract-http-json nbuf)
                res (when jstr (content-of jstr))]
            (if (and res (:ok res))
              (do
                (try (ec.unix/close fd) (catch _ nil))
                (swap! *pending-fds* dissoc fd)
                (try ((:on-done entry) res) (catch _ nil)))
              (swap! *pending-fds* assoc-in [fd :buf] nbuf))))))))

;; ── Synchronous Convenience API (CLI / REPL / Scripts) ───────────────────────

(defn chat!
  "Synchronous chat completion using native `ec.tcp/connect` + `ec.pty/poll`."
  ([messages] (chat! (default-provider) messages))
  ([prov messages]
   (let [{:keys [url req]} (build-http-post prov messages)]
     (try
       (let [fd (ec.tcp/connect (:host url) (:port url))]
         (ec.unix/write fd req)
         (let [raw (loop [acc "" iters 0]
                     (if (>= iters 60)
                       acc
                       (let [ev (ec.pty/poll [] [fd] 200)]
                         (if (= (count (:fds ev)) 0)
                           (recur acc (+ iters 1))
                           (let [c (try (ec.unix/read fd 16384) (catch _ :closed))]
                             (cond
                               (or (= c :closed) (= c :eof)) acc
                               (nil? c) (recur acc (+ iters 1))
                               :else
                               (let [nacc (str acc (str c))
                                     jstr (extract-http-json nacc)
                                     r (when jstr (content-of jstr))]
                                 (if (and r (:ok r)) nacc (recur nacc (+ iters 1))))))))))]
           (try (ec.unix/close fd) (catch _ nil))
           (let [jstr (extract-http-json raw)]
             (if jstr (content-of jstr) {:error "no-response"}))))
       (catch e {:error (str e)})))))

(defn ask-json!
  "Synchronous structured JSON query."
  ([prompt] (ask-json! (default-provider {:max-tokens 160}) prompt))
  ([prov prompt]
   (let [res (chat! prov [{:role "user" :content prompt}])]
     (if (:ok res)
       (let [m (parse-json-from-text (:ok res))]
         (if (map? m) {:ok m} {:error "json-parse-failed" :raw (:ok res)}))
       res))))

;; ── Unlock 1 & 2: Unified Pane Triage (Title + 1-Line Summary + Reply Chips) ─

(defn triage-pane-async!
  "One fast (~80 token) async call returning {:title :summary :chips} for a pane.
   Preserves `prev-title` unless the task genuinely changed (zero jitter)."
  [{:keys [prev-title project state tail]} on-done]
  (let [prompt (str "Analyze this terminal pane and reply with ONLY a compact JSON object "
                    "{\"title\":\"...\",\"summary\":\"...\",\"chips\":[\"...\",\"...\"]}.\n"
                    "Rules:\n"
                    "- title: 2-4 ultra-short words (max 22 chars), no quotes/harness name. Keep previous title unless the task clearly changed.\n"
                    "- summary: 1 concise human sentence (max 72 chars) describing current status or what it needs.\n"
                    "- chips: 2-3 ultra-short 1-tap reply suggestions (max 24 chars each) appropriate right now.\n"
                    "Previous title: " (or prev-title "") "\n"
                    "Project: " (or project "") "\n"
                    "State: " (or state "idle") "\n"
                    "Recent terminal tail:\n" (or tail ""))
        prov (default-provider {:max-tokens 120 :temperature 0.2})]
    (submit-async! prov [{:role "user" :content prompt}]
                   (fn [res]
                     (if (:ok res)
                       (let [m (parse-json-from-text (:ok res))]
                         (if (map? m)
                           (let [t (clean-short-title (get m "title"))
                                 sum (trim (str (or (get m "summary") "")))
                                 raw-chips (get m "chips")
                                 chips (if (sequential? raw-chips)
                                         (vec (take 3 (filter #(> (count %) 0) (map #(trim (str %)) raw-chips))))
                                         [])]
                             (on-done {:ok {:title t :summary sum :chips chips}}))
                           (on-done {:error "bad-json"})))
                       (on-done res))))))

;; ── Unlock 4: Station Thread Brief + Agent Dispatch Draft ────────────────────

(defn summarize-thread!
  "Condense a Station Inbox thread into {:brief :project :draft_prompt}."
  [title topic body projects-hint]
  (let [prompt (str "Summarize this Station message thread and draft an agent task. "
                    "Reply with ONLY JSON: {\"brief\":\"...\",\"project\":\"...\",\"draft_prompt\":\"...\"}.\n"
                    "- brief: 1-2 crisp sentences (max 140 chars).\n"
                    "- project: best matching project name from [" (or projects-hint "") "] or empty string.\n"
                    "- draft_prompt: concise 1-sentence instruction to give a coding agent.\n"
                    "Title: " (or title "") "\n"
                    "Topic: " (or topic "") "\n"
                    "Body:\n" (let [b (str (or body ""))] (if (> (count b) 1400) (subs b 0 1400) b)))
        prov (default-provider {:max-tokens 180 :temperature 0.2})]
    (ask-json! prov prompt)))

;; ── Unlock 5: Fast Inbox Action Classifier (Pre-Filled Approval Cards) ───────

(defn classify-inbox-action-async!
  "Fast (~90 token) async classifier that turns natural-language Station Inbox messages
   asking for session/REPL/folder access into a pre-filled approval notification card."
  [{:keys [from topic title body projects-hint]} on-done]
  (let [prompt (str "Classify this Station Inbox message from teammate @" (or from "teammate") ". "
                    "If they are asking to connect to, share, or access a Loomux session, terminal, REPL, or project folder, "
                    "reply with ONLY compact JSON:\n"
                    "{\"kind\":\"grant-request\",\"grantee\":\"" (or from "") "\",\"preset\":\"full\",\"scope\":\"<project or folder name or empty>\",\"title\":\"<max 44 chars>\",\"summary\":\"<1 concise sentence max 96 chars>\"}\n"
                    "Rules:\n"
                    "- preset: \"view\" if read-only/watch, \"pair\" if pair/write without REPL, \"full\" if REPL/extract/tasks/native/default.\n"
                    "- scope: best matching project/folder name mentioned (e.g. Ora-C) from [" (or projects-hint "") "] or the message itself, or empty string for all sessions.\n"
                    "- If the message is NOT asking for session/REPL/folder sharing, reply ONLY: {\"kind\":\"none\"}\n"
                    "Topic: " (or topic "") "\n"
                    "Title: " (or title "") "\n"
                    "Body: " (let [b (str (or body ""))] (if (> (count b) 800) (subs b 0 800) b)))
        prov (default-provider {:max-tokens 120 :temperature 0.1})]
    (submit-async! prov [{:role "user" :content prompt}]
                   (fn [res]
                     (if (:ok res)
                       (let [m (parse-json-from-text (:ok res))]
                         (if (map? m)
                           (on-done {:ok m})
                           (on-done {:error "bad-json"})))
                       (on-done res))))))

;; ── Unlock 6: Thread → Project Assignment (async) ────────────────────────────

(defn assign-thread-async!
  "Non-blocking `summarize-thread!`: which project a Station thread belongs to
   and what an agent should do. Calls (on-done {:ok {\"project\" \"brief\"
   \"draft_prompt\"}}) or (on-done {:error ...}) from the host's drain loop
   (`pending-fds` + `drain-fd!`). `:provider` overrides `default-provider`."
  [{:keys [title topic body projects-hint provider]} on-done]
  (let [prompt (str "Assign this Station message thread to a project and draft an agent task. "
                    "Reply with ONLY JSON: {\"project\":\"...\",\"brief\":\"...\",\"draft_prompt\":\"...\"}.\n"
                    "- project: the best matching name from [" (or projects-hint "") "], copied exactly, or empty string.\n"
                    "- brief: 1-2 crisp sentences (max 140 chars).\n"
                    "- draft_prompt: a concise 1-2 sentence instruction for a coding agent working in that project.\n"
                    "Title: " (or title "") "\n"
                    "Topic: " (or topic "") "\n"
                    "Thread:\n" (let [b (str (or body ""))] (if (> (count b) 2400) (subs b (- (count b) 2400)) b)))
        prov (or provider (default-provider {:max-tokens 220 :temperature 0.1}))]
    (submit-async! prov [{:role "user" :content prompt}]
                   (fn [res]
                     (if (:ok res)
                       (let [m (parse-json-from-text (:ok res))]
                         (if (map? m) (on-done {:ok m}) (on-done {:error "bad-json"})))
                       (on-done res))))))

;; ── Unlock 3 & 5: Full `.bl.org` In-Process Copilot Harness ──────────────────

(defn extract-enchant-cells
  "Extract all `#+begin_src enchant` / `#+begin_src enchant` / ```enchant code blocks."
  [text]
  (let [lines (String/split (str (or text "")) "\n")
        n (count lines)]
    (loop [i 0 in-cell? false cur [] cells []]
      (if (>= i n)
        cells
        (let [ln (nth lines i)
              lt (String/downcase (trim ln))]
          (cond
            (and (not in-cell?)
                 (or (starts-with? lt "#+begin_src enchant")
                     (starts-with? lt "#+begin_src enchant")
                     (starts-with? lt "```enchant")
                     (starts-with? lt "```beam-lisp")))
            (recur (+ i 1) true [] cells)

            (and in-cell?
                 (or (starts-with? lt "#+end_src")
                     (= lt "```")))
            (recur (+ i 1) false [] (conj cells (join "\n" cur)))

            in-cell?
            (recur (+ i 1) true (conj cur ln) cells)

            :else
            (recur (+ i 1) false cur cells)))))))

(defn append-org!
  "Append a section to an append-only `.bl.org` harness session document."
  [doc-path heading body]
  (when (and (string? doc-path) (> (count doc-path) 0))
    (try
      (let [prev (if (ec.io.files/exists? doc-path) (str (ec.io.files/read doc-path)) "")
            entry (str (if (> (count prev) 0) "\n\n" "") "* " heading "\n" body "\n")]
        (ec.io.files/write doc-path (str prev entry)))
      (catch _ nil))))

(defn eval-cell!
  "Evaluate a single Enchant source cell in-process and return {:ok bool :code :value|:error}."
  [code]
  (try
    {:ok true :code code :value (str (ec.sys/eval-string code))}
    (catch e
      {:ok false :code code :error (str e)})))

(defn format-results-org [results]
  (if (> (count results) 0)
    (str "\n#+RESULTS:\n"
         (join "\n" (map #(if (:ok %) (str "=> " (:value %)) (str "ERR: " (:error %))) results)))
    ""))

(defn eval-cells!
  "Evaluate a vector of Enchant cells in-process and append `#+RESULTS:` to `doc-path`."
  [doc-path cells]
  (let [results (mapv eval-cell! (or cells []))]
    (when (and doc-path (> (count results) 0))
      (append-org! doc-path "eval" (str (join "\n" (map #(str "#+begin_src enchant\n" % "\n#+end_src") cells))
                                        (format-results-org results))))
    results))

(defn- build-copilot-messages [doc-path system-prompt context task]
  (let [prev-doc (if (and doc-path (try (ec.io.files/exists? doc-path) (catch _ false)))
                   (let [d (str (ec.io.files/read doc-path))]
                     (if (> (count d) 2400) (subs d (- (count d) 2400) (count d)) d))
                   "")
        sys-msg (str (or system-prompt "You are a live Enchant Native harness.")
                     "\nTo act directly inside the running VM, include one or more:\n"
                     "#+begin_src enchant\n(expr)\n#+end_src\n"
                     "Keep prose super concise (1-3 sentences).")
        usr-msg (str (if (and context (> (count context) 0)) (str "Live state:\n" context "\n\n") "")
                     (if (> (count prev-doc) 0) (str "Recent session (.bl.org):\n" prev-doc "\n\n") "")
                     "User request: " task)]
    [{:role "system" :content sys-msg}
     {:role "user" :content usr-msg}]))

(defn copilot-turn-async!
  "Run a live in-process Enchant harness turn:
   - Appends `* task` to `doc-path` (.bl.org)
   - Calls DeepSeek with `system-prompt` + recent doc context + `task`
   - Extracts `#+begin_src enchant` cells; if `:auto-exec?` is not false (YOLO default), evaluates them live
   - Appends `* model` (+ `#+RESULTS:` when executed) to `doc-path`
   - Invokes `(on-done {:ok {:reply ... :cells [...] :results [...] :executed? bool}})`."
  [{:keys [doc-path system-prompt context task auto-exec?]} on-done]
  (let [exec? (if (nil? auto-exec?) true (boolean auto-exec?))
        msgs (build-copilot-messages doc-path system-prompt context task)
        prov (default-provider {:max-tokens 420 :temperature 0.2})]
    (append-org! doc-path "task" (str task))
    (submit-async! prov msgs
                   (fn [res]
                     (if (:ok res)
                       (let [reply (:ok res)
                             cells (extract-enchant-cells reply)
                             results (if exec? (mapv eval-cell! cells) [])
                             res-txt (format-results-org results)]
                         (append-org! doc-path "model" (str reply res-txt))
                         (on-done {:ok {:reply reply :cells cells :results results :executed? exec?}}))
                       (on-done res))))))

(defn copilot-turn-sync!
  "Synchronous counterpart to `copilot-turn-async!` (for RPC / HTTP / CLI turns)."
  [{:keys [doc-path system-prompt context task auto-exec?]}]
  (let [exec? (if (nil? auto-exec?) true (boolean auto-exec?))
        msgs (build-copilot-messages doc-path system-prompt context task)
        prov (default-provider {:max-tokens 420 :temperature 0.2})]
    (append-org! doc-path "task" (str task))
    (let [res (chat! prov msgs)]
      (if (:ok res)
        (let [reply (:ok res)
              cells (extract-enchant-cells reply)
              results (if exec? (mapv eval-cell! cells) [])
              res-txt (format-results-org results)]
          (append-org! doc-path "model" (str reply res-txt))
          {:ok {:reply reply :cells cells :results results :executed? exec?}})
        res))))

;; ── Harness v2: Datom-Backed Task Mesh Facade ────────────────────────────────

(defn mesh-schema
  "Combined Datom schema for `gen.harness.mesh`, `gen.harness.bus`, and `gen.harness.cap`."
  []
  (vec (concat mesh/schema bus/schema cap/schema)))

(defn open-mesh!
  "Open a native Datom-backed Task Mesh with `mesh`, `bus`, and `cap` schemas installed.

   `opts`:
     :dir         — optional directory path for durable `datom.store.ec` storage
                    (omitting `:dir` opens a fast in-memory Datom connection)
     :stream-opts — optional map passed to `gen.harness.stream/open!`

   Returns `{:conn conn :store store-or-nil :dir dir-or-nil :stream stream-or-nil}`."
  ([] (open-mesh! {}))
  ([opts]
   (let [dir (:dir opts)
         store (when (and (string? dir) (> (count dir) 0))
                 (store-ec/open dir))
         conn (if store
                (datom/connect-with store)
                (datom/connect))]
     (mesh/install! conn)
     (bus/install! conn)
     (cap/install! conn)
     (let [st (when (:stream-opts opts)
                (stream/open! conn (:stream-opts opts)))]
       {:conn conn :store store :dir dir :stream st}))))

(defn close-mesh!
  "Cleanly close a Task Mesh handle returned by `open-mesh!`."
  [m]
  (when (:stream m)
    (try ((:close! (:stream m))) (catch _ nil)))
  (when (:store m)
    (try (store-ec/checkpoint! (:store m)) (catch _ nil)))
  (when (:conn m)
    (try (datom/close! (:conn m)) (catch _ nil)))
  :ok)

(defn run-task!
  "Execute `task-id` inside a native capability-scoped control loop.

   Each iteration:
     1. Runs `mesh/step-check!` (kill-switches, epoch fencing, lease TTL, budget).
     2. Reads unread messages & mid-flight `:steer` instructions from `gen.harness.bus`.
     3. Invokes `(step-fn ctx)` where `ctx` carries `:task`, `:step`, `:epoch`,
        `:budget`, `:state`, `:runner` (`gen.harness.cap` scoped runner — zero
        ambient host eval), `:inbox`, `:steers`, and `:blackboard`.

   `opts`: `:profile`, `:policy`, `:gateway-fn`, `:ecvm-vm`, `:ecvm-fn`,
           `:publish-fn`, `:audit-gateway?`, `:holder`, `:epoch`, `:init`."
  ([conn task-id step-fn] (run-task! conn task-id step-fn {}))
  ([conn task-id step-fn opts]
   (let [t (mesh/task conn task-id)]
     (if-not t
       {:status :halted :halt :task-not-found :details {:task-id task-id}}
       (let [loop-id (:task/loop t)
             role (:task/role t)
             runner (cap/make-runner conn (merge opts {:task-id task-id :loop-id loop-id}))
             cursor (atom 0)]
         (mesh/run-step-loop!
          conn
          task-id
          (fn [ctx]
            (let [after @cursor
                  msgs (bus/inbox conn {:loop loop-id :to task-id :role role :after-seq after})
                  st-msgs (vec (filter #(= :steer (:msg/kind %)) msgs))
                  max-seq (reduce max after (map #(or (:msg/seq %) 0) msgs))]
              (reset! cursor max-seq)
              (step-fn (assoc ctx
                              :runner runner
                              :inbox msgs
                              :steers st-msgs
                              :blackboard (bus/blackboard conn loop-id)))))
          opts))))))
