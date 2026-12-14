; web.bl — a pure-beam-lisp HTTP + WebSocket server.
;
; ── What this is ──────────────────────────────────────────────────────
;
; Everything you need to run a real web app from a `.bl` file: start an HTTP
; server, route requests, and upgrade a connection to a WebSocket — all with
; plain beam-lisp functions.
;
; The WebSocket callbacks are carried as a map of bl fns in the socket state and
; dispatched by the `BeamLisp.WebSocket` adapter. NB this adapter is a
; convenience, not a necessity: a bl namespace compiles to a real BEAM module
; whose `defn`s are genuine exports, so a bl ns can itself BE an OTP behaviour
; module — point the callback at the ns's own module atom and OTP calls its
; exports directly (see `priv/executor/ssh.bl`, which is its own
; `:ssh_server_key_api` module with zero Elixir). The adapter is kept only
; because a WebSocket's handlers are per-connection VALUES (closures over socket
; state), which suits delegation better than fixed module exports.
;
;   (web/serve {:port 4000 :plug my-router})
;
;   (defn my-router [conn]
;     (web/route conn
;       [:get "/"]   (web/html conn (home-page))
;       [:get "/ws"] (web/upgrade conn ws-handlers)
;       :else        (web/text conn 404 "not found")))
;
; A WebSocket handler is a map of bl functions:
;   {:init      (fn [state] [:push [[:text "hi"]] state])
;    :handle-in (fn [frame state] …)      ; frame = [:text "…"] / [:binary …]
;    :handle-info (fn [msg state] …)}     ; an Erlang message to this socket
; each returning a defserver-style result: [:ok s] · [:push msgs s] · [:stop r s].

(ns web (:require [proc.callback :as callback]))

;; ── the Elixir modules we lean on (loaded once) ───────────────────────
(def ^:private Bandit (ec.data.codec/string-to-atom "Elixir.Bandit"))
(def ^:private Conn (ec.data.codec/string-to-atom "Elixir.Plug.Conn"))
(def ^:private WSA (ec.data.codec/string-to-atom "Elixir.WebSockAdapter"))
(def ^:private Adapter (ec.data.codec/string-to-atom "Elixir.BeamLisp.WebSocket"))
(def ^:private Code (ec.data.codec/string-to-atom "Elixir.Code"))

(defn- ensure! [m] (ec.core.functions/apply Code :ensure_loaded (list m)))
(ensure! Bandit) (ensure! Conn) (ensure! WSA) (ensure! Adapter)

;; ── Plug.Conn wrappers ────────────────────────────────────────────────

(defn method
  "The request method, lowercased: \"get\", \"post\", …"
  [conn]
  (String/downcase (ec.core.collections.map/lookup :method conn)))

(defn path
  "The request path, e.g. \"/ws\"."
  [conn]
  (ec.core.collections.map/lookup :request_path conn))

(defn query
  "The raw query string (\"a=1&b=2\")."
  [conn]
  (ec.core.collections.map/lookup :query_string conn))

(defn req-cookie
  "One request cookie by name, or nil. Fetches cookies first."
  [conn name]
  (let [c (ec.core.functions/apply Conn :fetch_cookies (list conn (list)))
        cookies (ec.core.collections.map/lookup :req_cookies c)]
    (get cookies name)))

(defn req-header
  "The first request header named `name` (lowercase), or nil.

   Plug lowercases header names, and `get_req_header` returns a LIST of
   values (a header may repeat); we take the first, which is what a
   single-valued header like `authorization` always is. This is the seam a
   bearer credential arrives on: `(req-header conn \"authorization\")` →
   \"Bearer <token>\". Absent header ⇒ nil, never a crash."
  [conn name]
  (let [vs (ec.core.functions/apply Conn :get_req_header (list conn name))]
    (if (empty? vs) nil (first vs))))

(defn bearer-token
  "The token from an `Authorization: Bearer <t>` request header, or nil.

   The standard way an API/MCP caller presents a capability over HTTP. Case
   of the scheme is normalized; a header that is present but not a Bearer
   yields nil so a caller can distinguish 'no bearer' from a malformed one."
  [conn]
  (let [h (req-header conn "authorization")]
    (if (nil? h) nil
      (let [parts (String/split h " ")]
        (if (and (>= (count parts) 2) (= "bearer" (String/downcase (first parts))))
          (second parts)
          nil)))))

(defn read-body*
  "Read the FULL request body and return [body conn].

   RESPOND WITH THAT CONN. Plug tracks how much of the request it has already
   consumed, and the conn carries that position; a response sent on the
   pre-read conn leaves the socket mid-body, so the next request on a
   keep-alive connection is parsed from the leftover bytes. The failure is a
   bare 400 with an empty body ('Request line HTTP error: …' in the journal)
   on the FOLLOWING request — measured at 15-35% of POSTs when the body
   arrives in its own TCP segment, which is what a browser, a proxy, or any
   streaming client does. A client that coalesces headers and body into one
   write (curl does) never trips it, which is why it hides in a smoke test.

   Loops until Plug says :ok, so a body larger than one read chunk is
   complete — unlike the single-chunk convenience of the same name."
  [conn]
  (loop [conn conn acc []]
    (let [res (ec.core.functions/apply Conn :read_body (list conn (list)))
          tag (elem res 0)]
      (cond
        (= tag :ok) [(apply str (conj acc (elem res 1))) (elem res 2)]
        (= tag :more) (recur (elem res 2) (conj acc (elem res 1)))
        :else [(apply str acc) conn]))))

(defn read-body
  "The body only — for a caller that will not respond on this connection.
   Prefer read-body* when you do respond: dropping the conn it returns costs
   the NEXT request on a keep-alive connection (read-body* documents how)."
  [conn]
  (first (read-body* conn)))

(defn read-body-limited*
 "Read a bounded management/API body, returning {:body bytes :conn conn} or
  {:error :body-too-large|:body-read-failed :conn conn}. Keep the returned conn
  for the response. Limits include every fragment; Plug stops reading at the
  remaining budget. Callers choose an operation-specific cap up to 128 MiB;
  management and webhook endpoints should keep their small caps. A rejected
  body should be answered with Connection: close."
 [conn limit timeout-ms]
 (when-not (and (ec.core.types/integer? limit) (<= 1 limit 134217728)
                (ec.core.types/integer? timeout-ms) (<= 1 timeout-ms 30000))
  (throw (ex-info "Invalid request body budget" {:kind :invalid-body-budget})))
 (let [deadline (+ (ec.core.time/monotonic-time :millisecond) timeout-ms)]
  (loop [c conn parts [] size 0]
   (let [left (- deadline (ec.core.time/monotonic-time :millisecond))]
    (if (<= left 0) {:error :body-read-failed :conn c}
     (let [r (try (ec.core.functions/apply Conn :read_body
                (list c (list (tuple :length (min 8192 (inc (- limit size))))
                              (tuple :read_length (min 8192 (inc (- limit size))))
                              (tuple :read_timeout left))))
                  (catch _ (tuple :error :body-read-failed)))
           tag (elem r 0)]
      (if (contains? #{:ok :more} tag)
       (let [chunk (elem r 1) next (elem r 2) total (+ size (ec.str/byte-size chunk))]
        (cond (> total limit) {:error :body-too-large :conn next}
              (= tag :ok) {:body (apply str (conj parts chunk)) :conn next}
              :else (recur next (conj parts chunk) total)))
       {:error :body-read-failed :conn c})))))))

(defn form-params*
  "Parse an application/x-www-form-urlencoded body and return [params conn].

   A string-keyed map, e.g. a=1&b=hi -> {a 1, b hi}, percent-decoded, '+' as
   space — the shape a POSTed HTML form arrives in. RESPOND WITH THAT CONN:
   see read-body* for what a response on the pre-read conn costs."
  [conn]
  (let [[body conn] (read-body* conn)]
    [(if (or (nil? body) (= "" body)) {}
       (reduce (fn [acc pair]
                 (let [kv (String/split pair "=")]
                   (if (>= (count kv) 2)
                     (assoc acc (url-decode (first kv)) (url-decode (second kv)))
                     acc)))
               {} (String/split body "&")))
     conn]))

(defn form-params
  "The parsed form only — for a caller that will not respond on this
   connection. Prefer form-params* when you do respond."
  [conn]
  (first (form-params* conn)))

(defn- content-type-of [conn]
  (let [h (req-header conn "content-type")] (or h "")))

(defn- part-body
  "Drain one multipart part's body (Plug.Conn.read_part_body loops until :ok)."
  [conn]
  (loop [conn conn acc []]
    (let [res (ec.core.functions/apply Conn :read_part_body (list conn (list)))
          tag (elem res 0)]
      (cond
        (= tag :ok) [(apply str (conj acc (elem res 1))) (elem res 2)]
        (= tag :more) (recur (elem res 2) (conj acc (elem res 1)))
        :else [(apply str acc) conn]))))

(defn- disposition-of
  "content-disposition header → {:name … :filename …} (a form part's identity).
   Plain string parsing: `form-data; name=\"pin\"; filename=\"bat.pdf\"`."
  [headers]
  (let [cd (or (some (fn [h] (when (= "content-disposition" (String/downcase (elem h 0))) (elem h 1))) headers) "")
        kv (fn [k]
             (let [needle (str k "=\"")
                   ix (index-of cd needle)]
               (when (and ix (>= ix 0))
                 (let [rest-s (subs cd (+ ix (count needle)) (count cd))
                       end (index-of rest-s "\"")]
                   (if (and end (>= end 0)) (subs rest-s 0 end) rest-s)))))]
    {:name (kv "name") :filename (kv "filename")}))

(defn multipart-params*
  "Parse a multipart/form-data body. Returns [params conn]: the string-keyed
   map (a plain field → its string; a file field → {:filename :content-type
   :bytes}) AND the conn AFTER the body was drained. Respond with THAT conn:
   Plug tracks how much of the request was consumed, and responding on the
   pre-read conn leaves the socket mid-body, so the next request on a
   keep-alive connection is parsed from the leftover bytes (a 400).
   A urlencoded body falls back to form-params (its conn is unchanged)."
  [conn]
  (if (not (String/starts_with? (content-type-of conn) "multipart/form-data"))
    [(form-params conn) conn]
    (loop [conn conn acc {}]
      (let [res (ec.core.functions/apply Conn :read_part_headers (list conn (list)))
            tag (elem res 0)]
        (if (not= tag :ok)
          [acc (elem res 1)]
          (let [headers (to-list (elem res 1))
                conn2 (elem res 2)
                d (disposition-of headers)
                ct (some (fn [h] (when (= "content-type" (String/downcase (elem h 0))) (elem h 1))) headers)
                [body conn3] (part-body conn2)]
            (recur conn3
                   (if (nil? (:name d)) acc
                     (assoc acc (:name d)
                            (if (:filename d)
                              {:filename (:filename d) :content-type ct :bytes body}
                              body))))))))))

(defn multipart-params
  "The parsed multipart body only — for a caller that will not respond on
   this connection. Prefer multipart-params* when you do respond."
  [conn]
  (first (multipart-params* conn)))

(defn put-cookie
  "Set a response cookie. Returns the updated conn. `opts` is an Erlang
   keyword list (a list of {key value} tuples), e.g.
   (list (tuple :http_only false) (tuple :same_site \"Lax\"))."
  ([conn name value] (put-cookie conn name value (list)))
  ([conn name value opts]
   (ec.core.functions/apply Conn :put_resp_cookie (list conn name value opts))))

(defn- content-type [conn ct]
  (ec.core.functions/apply Conn :put_resp_content_type (list conn ct)))

(defn text
  "Send a plain-text response with `status`. Returns the (sent) conn."
  ([conn body] (text conn 200 body))
  ([conn status body]
   (ec.core.functions/apply Conn :send_resp (list (content-type conn "text/plain") status body))))

(defn json
  "Send a JSON response. `body` may be a pre-encoded string/iodata or any
   JSON-encodable value (encoded with ec.data.json). The seam an API/MCP endpoint
   answers on. Returns the sent conn."
  ([conn body] (json conn 200 body))
  ([conn status body]
   (let [payload (if (string? body) body (ec.data.json/encode body))]
     (ec.core.functions/apply Conn :send_resp
       (list (content-type conn "application/json") status payload)))))

(defn resp-header
  "Set a response header. Returns the updated conn (chain before a send)."
  [conn name value]
  (ec.core.functions/apply Conn :put_resp_header (list conn name value)))

(defn without-resp-header
  "Remove a response header before sending the response."
  [conn name]
  (ec.core.functions/apply Conn :delete_resp_header (list conn name)))

(def ^:private BEFORE-SEND :bl_web_before_send)

(defn before-send
  "One response callback with its captured serving context and native code
   custody. It releases after invocation; a refused registration releases too.
   The request owner releases callbacks abandoned by a raised handler."
  [conn action]
  (let [cwd (BeamLisp/cwd) argv (BeamLisp/argv)
        ;; Native callback admission already captures/restores Env and query
        ;; authority. Capturing an additional private Host conveyance makes
        ;; this callable inadmissible when an actual Source handler sends.
        registration (callback/register!
                       (fn [response]
                        (BeamLisp/with_cwd cwd
                         (fn [] (BeamLisp/with_argv argv (fn [] (action response))))))
                        (BeamLisp.Env/callback_modules action))]
    (try
      (let [bound (fn [response]
                    (try (callback/invoke! registration [response])
                      (finally (callback/unregister! registration))))
            result (ec.core.functions/apply Conn :register_before_send (list conn bound))]
        (when-let [pending (Process/get BEFORE-SEND)]
          (Process/put BEFORE-SEND (conj pending registration)))
        result)
      (catch error
        (try (callback/unregister! registration) (catch _ nil))
        (ec.core.conditions/raise __EXCEPTION_KIND__ error __STACKTRACE__)))))

(defn before-send-headers
 "Apply fixed response header data at send time. Useful for trusted ingress
  metadata registered before a Source handler runs. No Root callback crosses
  that boundary. Only immutable data and fixed SDK code are captured; there is
  no application code custody or Env transition to retain or re-enter."
 [conn headers remove]
 (when-not (and (map? headers) (or (vector? remove) (list? remove))
                (<= (+ (count headers) (count remove)) 64)
                (every? (fn [[name value]] (and (string? name) (string? value))) headers)
                (every? string? remove))
  (throw (ex-info "Response header policy requires bounded string data"
           {:kind :invalid-response-header-policy})))
 (let [bound (fn [response]
              (reduce (fn [response [name value]] (resp-header response name value))
               (reduce without-resp-header response remove) headers))]
  (ec.core.functions/apply Conn :register_before_send (list conn bound))))

;; ── Server-Sent Events (chunked streaming) ──────────────────────────
;; The transport an MCP server uses to PUSH notifications to a client over
;; one long-lived HTTP response (Content-Type: text/event-stream). A caller
;; opens the stream, then writes `sse-event` frames until the peer goes away.

(defn sse-open
  "Begin a chunked SSE response (status 200, text/event-stream). Returns the
   sent conn to pass to `sse-event`."
  [conn]
  (let [c (-> conn
              (resp-header "content-type" "text/event-stream")
              (resp-header "cache-control" "no-cache")
              (resp-header "connection" "keep-alive"))]
    (ec.core.functions/apply Conn :send_chunked (list c 200))))

(defn sse-event
  "Write one SSE frame. `data` is a string (already-encoded JSON, typically);
   `event` is an optional event name. Returns {:ok conn} | {:error reason} so
   the caller can stop when the peer disconnects."
  ([conn data] (sse-event conn nil data))
  ([conn event data]
   (let [frame (str (if (nil? event) "" (str "event: " event "\n"))
                    "data: " data "\n\n")
         r (ec.core.functions/apply Conn :chunk (list conn frame))]
     (if (= (ec.core.collections.tuple/element-at-1 1 r) :ok)
       {:ok (ec.core.collections.tuple/element-at-1 2 r)}
       {:error (ec.core.collections.tuple/element-at-1 2 r)}))))

(defn sse-comment
  "Write an SSE heartbeat comment (keeps the connection alive through proxies)."
  [conn]
  (let [r (ec.core.functions/apply Conn :chunk (list conn ": ping\n\n"))]
    (if (= (ec.core.collections.tuple/element-at-1 1 r) :ok) {:ok (ec.core.collections.tuple/element-at-1 2 r)} {:error (ec.core.collections.tuple/element-at-1 2 r)})))

(defn html
  "Send an HTML response (200). Returns the sent conn."
  ([conn body] (html conn 200 body))
  ([conn status body]
   (ec.core.functions/apply Conn :send_resp (list (content-type conn "text/html") status body))))

(defn js
  "Send a JavaScript response (200)."
  [conn body]
  (ec.core.functions/apply Conn :send_resp (list (content-type conn "application/javascript") 200 body)))

(defn bytes
  "Send a response with an explicit content type and a binary/iodata body
   (200). For static assets (fonts, images, wasm) the text/html/js helpers
   can't express. Returns the sent conn."
  [conn ct body]
  (ec.core.functions/apply Conn :send_resp (list (content-type conn ct) 200 body)))

(defn- compressible-ct? [ct]
  (let [s (str (or ct ""))]
    (or (String/starts_with? s "text/")
        (String/contains? s "javascript")
        (String/contains? s "json")
        (String/contains? s "svg")
        (String/contains? s "xml"))))

(defn- accepts-gzip? [conn]
  (let [ae (req-header conn "accept-encoding")]
    (and (string? ae) (String/contains? (String/downcase ae) "gzip"))))

(defn bytes-cached
  "Like `bytes`, but sets a long immutable Cache-Control and negotiates gzip
   compression for compressible assets >= 1 KB."
  ([conn ct body] (bytes-cached conn ct body nil))
  ([conn ct body pre-gzipped]
   (let [c0 (ec.core.functions/apply Conn :put_resp_header
                          (list conn "cache-control" "public, max-age=31536000, immutable"))
         comp? (compressible-ct? ct)
         c1 (let [c (content-type c0 ct)]
              (if comp? (ec.core.functions/apply Conn :put_resp_header (list c "vary" "Accept-Encoding")) c))
         use-gz? (and comp?
                      (accepts-gzip? conn)
                      (or (some? pre-gzipped)
                          (and (ec.core.types/binary? body) (>= (ec.str/byte-size body) 1024))))]
     (if use-gz?
       (let [gz (or pre-gzipped (ec.core.functions/apply :zlib :gzip (list body)))
             c2 (ec.core.functions/apply Conn :put_resp_header (list c1 "content-encoding" "gzip"))]
         (ec.core.functions/apply Conn :send_resp (list c2 200 gz)))
       (ec.core.functions/apply Conn :send_resp (list c1 200 body))))))

(defn redirect
  "302 redirect to `location`."
  [conn location]
  (let [c (ec.core.functions/apply Conn :put_resp_header (list conn "location" location))]
    (ec.core.functions/apply Conn :send_resp (list c 302 ""))))

;; ── routing ───────────────────────────────────────────────────────────
;;
;; `(route conn [:get "/"] expr [:post "/x"] expr … :else expr)` matches the
;; method+path pairs in order and evaluates the first matching expression.

(defmacro route [conn & clauses]
  (let [c (gensym "conn")
        pairs (partition 2 clauses)
        cond-clauses
        (mapcat
          (fn [pair]
            (let [pat (first pair) expr (second pair)]
              (if (= pat :else)
                (list :else expr)
                (let [m (name (first pat)) p (second pat)]
                  (list `(and (= (method ~c) ~m) (= (path ~c) ~p)) expr)))))
          pairs)]
    `(let [~c ~conn]
       (cond ~@cond-clauses))))

;; ── WebSocket upgrade ─────────────────────────────────────────────────
;;
;; THE SERVING SCOPE CROSSES THE UPGRADE. `serve` conveys the serving scope
;; (bl env, the command's process-local OS-env overlay, caps, cwd, argv) into
;; each PLUG invocation and restores the worker after it. A WebSocket's
;; callbacks run later, in the same connection process, after the plug has
;; returned — outside that scope. They used to see the bare process: under
;; `bl run`/`bl test` a `System/put_env` (which writes the command's overlay,
;; see vm/osenv.bl) reached every HTTP page and no socket, and live.app's
;; session process, started from the socket's `init`, captured that bare scope
;; for its whole life. So `upgrade` captures the scope it is called in (the
;; request's) and every callback runs under it, as a plug does.

(defn- in-serving-scope
  "`handlers` with every callback bound to the scope `upgrade` was called in."
  [handlers]
  (let [cwd (BeamLisp/cwd)
        argv (BeamLisp/argv)
        run (BeamLisp.Env/convey
              (fn [thunk]
                (BeamLisp/with_cwd cwd (fn [] (BeamLisp/with_argv argv thunk)))))]
    (into {} (map (fn [[k f]]
                    [k (if (fn? f)
                         ;; Env conveyance restores public context, but only
                         ;; native invocation admission restores its original
                         ;; execution authority after the HTTP lease ends.
                         ;; WebSock callbacks run in this connection process;
                         ;; its native owner lifetime releases registrations.
                         (let [registration (callback/register!
                                              (fn [& args] (run (fn [] (apply f args))))
                                              (BeamLisp.Env/callback_modules f))]
                           (fn [& args] (callback/invoke! registration (vec args))))
                         f)])
                  handlers))))

(defn upgrade
  "Upgrade `conn` to a WebSocket handled by `handlers` (a map of bl fns).
   `init-state` (optional) is the bl callbacks' starting state. The callbacks
   run in the serving scope of the request that upgraded (env, OS-env
   overlay, cwd, argv), as the request itself did."
  ([conn handlers] (upgrade conn handlers nil))
  ([conn handlers init-state]
   (let [wrap (ec.core.functions/apply Adapter :wrap (list (in-serving-scope handlers) init-state))
         opts (list (ec.core.collections.tuple/from-list (list :timeout 120000)))]
     (ec.core.functions/apply WSA :upgrade (list conn Adapter wrap opts)))))

;; ── push to a socket process ──────────────────────────────────────────
;;
;; A WebSocket runs in its own process. To push a frame from elsewhere, send
;; the socket pid a message; its :handle-info returns [:push …]. `send-frame`
;; is sugar for that when the handler forwards raw frames.

(defn send!
  "Send an Erlang message to a socket process (delivered to its :handle-info)."
  [pid msg]
  (ec.system.process/send pid msg))

;; ── misc helpers ──────────────────────────────────────────────────────

(def ^:private URI (ec.data.codec/string-to-atom "Elixir.URI"))
(ensure! URI)

(defn url-encode
  "Percent-encode `s` for a query-string value (www-form: space → +)."
  [s]
  (ec.core.functions/apply URI :encode_www_form (list (str s))))

(defn url-decode
  "Percent-decode a query/form value ('a%20b' -> 'a b', '+' -> space)."
  [s]
  (ec.core.functions/apply URI :decode_www_form (list s)))

(def ^:private CodeMod (ec.data.codec/string-to-atom "Elixir.Code"))

(defn priv-dir
  "Absolute path to beam-lisp's priv/ directory (where lib/live/client.js
   lives). Goes through `BeamLisp.Tiers.priv_root`, which knows an escript
   reports a virtual archive path and falls back to the source checkout."
  []
  (BeamLisp.Tiers/priv_root))

(defn asset
  "A static asset by its priv-relative path — e.g. (asset
   \"lib/live/client.js\"). The W0 taxonomy moved live/ under lib/, so call
   sites carry the tier, not this fn."
  [rel]
  (File/read! (str (priv-dir) "/" rel)))

;; ── the access log ───────────────────────────────────────────────────────
;
; One EDN record per request, on STDERR by default. stdout is reserved for a
; program's own data (`bl run --json`), so a log line there would corrupt it.
; The release emits logger stderr configuration in packages/dev/bootstrap/release.ec.
;
; THE STATUS EXISTED NOWHERE ELSE. When a screen raises, no bl code sees the
; response: the exception unwinds through this plug into Bandit, which maps it
; with Plug.Exception.status/1, replies 500 with an EMPTY body, and logs it
; itself (Bandit.Pipeline.handle_error/7). A log placed in a router, or in an
; app's own hooks, is therefore blind exactly when it matters most. The wrapper
; in `serve` owns the try/catch for that reason: it records 500, then re-raises
; so Bandit still owns the reply.
;
; An EDN record, not prose, because `bl` can read its own log back — and
; because journald is what RETAINS it in production: a unit's stderr lands in
; the journal, and retention is `journalctl --vacuum-*`'s business, not this
; server's. `:log-pretty` is for a FOREGROUND terminal: journald gives every
; LINE its own record, so the multi-line shape is a dev-server shape.

(defn status
  "The response status of a (sent) conn, or nil before anything was sent."
  [conn]
  (ec.core.collections.map/lookup :status conn))

(defn put-private
  "Stash `v` under `k` on the conn — Plug's own place for data a later layer
   needs and the client must never see."
  [conn k v]
  (ec.core.functions/apply Conn :put_private (list conn k v)))

(defn private
  "The `k` a previous layer stashed with `put-private`, or nil.

   `get`, not `erlang/map_get`: a conn whose router stashed nothing is the
   ordinary case for a plain `web/serve` server, and a log field that is absent
   must be absent, not a KeyError."
  [conn k]
  (get (ec.core.collections.map/lookup :private conn) k))

(defn- elapsed-ms
  "Whole microseconds since `t0`, as milliseconds to one decimal."
  [t0]
  (/ (ec.core.numbers/round (/ (- (ec.core.time/monotonic-time :microsecond) t0) 100.0)) 10.0))

(defn- who
  "A principal as one short token for the log. The app's principal is whatever
   the app decided it is (a string, or a map with :id); the log names it,
   bounded, so one record stays one readable line."
  [me]
  (when (some? me)
    (let [s (cond
              (string? me) me
              (map? me) (str (or (:id me) (:name me) "?"))
              :else (str me))]
      (if (> (count s) 48) (String/slice s 0 48) s))))

(defn- access-line
  "The record as EDN: one line, or `pretty?` one field per line.

   `pr-str` is bl's READABLE printer, so a path with a space and an error
   message with a newline in it both stay one readable field. Quoting by hand
   here was a second printer, and the second printer was wrong (it printed
   strings bare — FUP-032, now fixed in `BeamLisp.Ns.Rt`)."
  [pretty? pairs]
  (let [field (fn [kv] (str ":" (name (first kv)) " " (pr-str (second kv))))]
    (if pretty?
      (str "{" (join "\n " (map field pairs)) "}")
      (str "{" (join " " (map field pairs)) "}"))))

(defn- log-sink
  "Where records go: :stderr (the default), nil/:off for silence, or a 1-arg
   fn the caller routes — the fn is handed the record as DATA, so pretty
   printing of a routed log is the caller's business, not this one's."
  [log]
  (cond
    (nil? log) nil
    (= log :off) nil
    (= log :stderr) :stderr
    (BeamLisp.Ns.Rt/invocable? log 1) log
    :else :stderr))

(defn- access!
  "One record for one request. `code` is nil when the request ENDED without a
   response — the raise path, which is logged as 500 because that is what
   Bandit will send.

   Never raises: the record is worth less than the response it describes, and
   this runs on the request's own path (measured: a `:me` getter that raised on
   a conn whose router stashed nothing turned every logged request into an
   error AFTER its body was already sent — the client saw 200, the log showed a
   stack trace, and the record never appeared)."
  [sink pretty? conn code t0 err]
  (when (some? sink)
    (try
      ;; a field with nothing to say is ABSENT, not nil: one record, one line,
      ;; and every field in it worth reading
      (let [pairs (into []
                        (keep (fn [kv] (if (some? (second kv)) kv nil))
                              [[:at (ec.core.time/system-time :millisecond)]
                               [:method (method conn)]
                               [:path (path conn)]
                               [:status (if (nil? code) 500 code)]
                               [:ms (elapsed-ms t0)]
                               [:me (who (private conn :me))]
                               [:err (when (some? err) (ex-message err))]]))]
        (if (= sink :stderr)
          (IO/puts :stderr (access-line pretty? pairs))
          (sink (into {} pairs))))
      (catch _e nil))))

;; ── the server ────────────────────────────────────────────────────────

(defn- start-listener [opts modules]
  ;; A failing start_link can deliver an EXIT as well as {:error reason}.
  ;; Trap that signal in a short-lived bootstrap owner, never in user code.
  ;; Retain the OTP parent until listener termination; it monitors the caller.
  ;; Merely unlinking a supervisor does not transfer its proc_lib parent.
  (let [owner (ec.system.process/self) ref (ec.system.process/make-ref)
        action (BeamLisp.Env/convey
          (fn [_]
            (ec.system.process/set-flag :trap_exit true)
            (let [owner-ref (ec.system.process/watch :process owner)
                  result (try
                           ;; Loading modules is not starting their OTP app.
                           ;; Bandit owns a supervised clock/cache needed by
                           ;; every response, including from executable drops.
                           (let [started (Application/ensure_all_started :bandit)]
                             (if (= :ok (elem started 0))
                               (ec.core.functions/apply Bandit :start_link (list opts))
                               started))
                           (catch e (tuple :error (ex-message e))))]
              (if (= :ok (elem result 0))
                (let [listener (elem result 1)]
                  (ec.system.process/send owner [:listener-started ref listener])
                  (receive
                    [:listener-adopted r] :when (= r ref)
                      (receive
                        [:DOWN r :process _ _] :when (= r owner-ref)
                          (when (Process/alive? listener) (Supervisor/stop listener :normal 30000))
                        [:EXIT pid _] :when (= pid listener) nil)
                    [:DOWN r :process _ _] :when (= r owner-ref)
                      (Supervisor/stop listener :normal 30000)
                    (after 30000 (Supervisor/stop listener :normal 30000))))
                (ec.system.process/send owner [:listener-failed ref result])))))
        started (BeamLisp.Refs/spawn_owned
                  (fn [] (ec.core.functions/apply action (list nil))) :monitor modules)
        worker (elem started 0) monitor (elem started 1)]
    (receive
      [:listener-started r listener] :when (= r ref)
        (do (ec.system.process/link listener)
            (ec.system.process/send worker [:listener-adopted ref])
            (ec.system.process/unwatch monitor (list :flush))
            (tuple :ok listener))
      [:listener-failed r result] :when (= r ref)
        (do (ec.system.process/unwatch monitor (list :flush)) result)
      [:DOWN r :process _ reason] :when (= r monitor)
        (tuple :error reason)
      (after 30000
        (ec.system.process/exit worker :kill)
        (ec.system.process/unwatch monitor (list :flush))
        (tuple :error :listener-start-timeout)))))

(defn- shared-request-plug [request-ref cwd argv]
  ;; Listener/acceptor options cross many process heaps. Keep one conveyed
  ;; callback in a shared reference, and copy only that reference into the pool.
  ;; A separate factory also keeps the serving let’s other bindings out of it.
  (fn [conn _opts]
    (BeamLisp/with_cwd cwd
      (fn [] (BeamLisp/with_argv argv
        (fn [] (ec.core.functions/apply @request-ref (list conn))))))))

(defn serve
  "Start a Bandit HTTP server. `opts` = {:port int :plug fn :ip tuple
   :log :stderr|:off|fn :log-pretty bool}.
   The plug is a 1-arg bl function (conn → conn). :ip (an Erlang ip tuple,
   e.g. {127,0,0,1}) binds a specific interface — a management console
   belongs on loopback; absent, Bandit's default (all interfaces) applies.
   Every request is logged (see the access-log note above) unless :log says
   otherwise. Returns {:ok pid}."
  [opts]
  (let [port (get opts :port 4000)
        raw-plug (get opts :plug)
        plug-fn (if (and (not= false (get opts :dev-pin))
                         (not= "release" (System/get_env "BEAM_LISP_IMAGE"))
                         (not= "0" (System/get_env "BL_DEV_PIN")))
                  (try
                    (BeamLisp.Loader/ensure_loaded "live.dev-pin")
                    ((BeamLisp.Env/fetch! "live.dev-pin" "wrap-plug") raw-plug)
                    (catch _ raw-plug))
                  raw-plug)
        sink (log-sink (get opts :log :stderr))
        modules (to-list (concat (BeamLisp.Env/callback_modules plug-fn)
                        (list (elem (ec.core.functions/function-info (fn [] nil) :module) 1))
                        (if (or (ec.core.types/fn? sink)
                                (and (ec.core.types/tuple? sink) (= 3 (ec.core.collections.tuple/size sink))
                                     (= :"$blfn" (elem sink 0))))
                          (BeamLisp.Env/callback_modules sink) (list))))
        pretty? (get opts :log-pretty false)
        ;; Bandit accepts a function plug of arity 2: (conn, opts) -> conn.
        ;; Wrap the user's 1-arg router so it ignores the opts argument, and
        ;; log what it produced: this wrapper is the only place a response is
        ;; observable at all (see the access-log note above).
        ;; Bandit's OTP request workers do not inherit our process dictionary.
        ;; Convey the serving environment (including scoped OS env/cwd/caps) on
        ;; EVERY invocation, and restore the worker even if the router raises.
        cwd (BeamLisp/cwd)
        argv (BeamLisp/argv)
        request (BeamLisp.Env/convey
                 (fn [conn]
                (BeamLisp.Env/with_code_lease modules
                  (fn []
                    (let [t0 (ec.core.time/monotonic-time :microsecond)
                          previous-before-send (Process/get BEFORE-SEND)]
                      (Process/put BEFORE-SEND [])
                      (try
                        (let [c (plug-fn conn)]
                          (access! sink pretty? conn (status c) t0 nil)
                          c)
                        (catch e
                          ;; A raised handler publishes no returned response.
                          ;; Release only this request's before-send owners;
                          ;; WebSocket registrations retain their own lifetime.
                          (doseq [registration (Process/get BEFORE-SEND [])]
                            (try (callback/unregister! registration) (catch _ nil)))
                          (access! sink pretty? conn nil t0 e)
                          (ec.core.conditions/raise __EXCEPTION_KIND__ e __STACKTRACE__))
                        (finally
                          (if previous-before-send
                            (Process/put BEFORE-SEND previous-before-send)
                            (Process/delete BEFORE-SEND)))))))))
        request-ref (atom request)
        plug2 (shared-request-plug request-ref cwd argv)
        bopts (list (ec.core.collections.tuple/from-list (list :plug plug2))
                    (ec.core.collections.tuple/from-list (list :port port))
                    (ec.core.collections.tuple/from-list (list :scheme :http)))
        bopts (if-let [ip (get opts :ip)]
                (concat bopts (list (ec.core.collections.tuple/from-list (list :ip ip))))
                bopts)]
    (start-listener bopts modules)))
