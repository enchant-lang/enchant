;; ui.internal.split.web — the JSON and event-stream face of split apps.
;;
;; `ui.split/run!` seats people at an app through a `ui` surface. This is the
;; other door: plain HTTP for a client that is not one (a script, a test, a
;; page with its own compiled half). One server mounts any number of apps.
;; Each app gets an AUTHORITY process (ui.internal.split.authority) and a HUB process
;; that owns its open event streams; the router only translates HTTP into
;; messages to them and back. Nothing here decides anything about app data:
;; shape (the codec), identity (the session) and delivery (the streams) are
;; transport; every decision is the authority's.
;;
;; THE ROUTES, under each app's mount point (`/` for a single app, `/<name>/`
;; when several share a port):
;;
;;   GET  /api/app          {app, digest, contract}
;;   POST /api/intent       one proposal → the authority's answer
;;   GET  /api/events       SSE: `hello` (the current board), then every
;;                          commit as `snapshot`, and `presence` for people apps
;;   POST /api/login        {user} → a signed session cookie   (people apps)
;;   POST /api/logout                                         (people apps)
;;   GET  /api/me           {person, people}                   (people apps)
;;   GET  /api/peek?revision=k   a past board                  (history apps)
;;   GET  /<file>           whatever `:statics` names (a page, its scripts)
;;
;; WHAT THE TRANSPORT GUARANTEES:
;;
;;   * Host and Origin: a write must come from this server's own origin, and
;;     every request must name this server as its Host (DNS rebinding). Behind
;;     a proxy, name the public host in `:hosts`.
;;   * Bodies: JSON only, at most 4 KiB, decoded BY THE CONTRACT: exact record
;;     keys, bounded text (codepoints), safe integer ranges, bounded lists,
;;     depth 24, a declared op. Garbage is refused before the authority sees it.
;;   * The actor is STAMPED from a verified session. A proposal that carries an
;;     `actor` has the wrong keys and is refused as malformed.
;;   * Sessions: an HMAC-SHA256-signed random id in an HttpOnly,
;;     SameSite=Strict cookie; verified in constant time; 12 hours.
;;   * Streams: at most 16 per client address and 256 in all, so one client
;;     cannot lock everyone else out.
;;   * A proposal the authority does not answer in 4 s is 503.
(ns ui.internal.split.web
  (:require [ui.internal.split.authority :as authority]
            [ui.internal.split.protocol :as wire]))

(def max-body 4096)
(def streams-per-client 16)
(def streams-total 256)
(def session-ttl-s 43200)
(def heartbeat-ms
  "How often an idle stream writes a comment line: also how fast a closed
   client leaves presence (and gives its stream slot back)."
  1000)

;; ── small validators (closed character classes) ──────────────────────────────

(defn- chars-in? [s ok?] (every? ok? (ec.str/codepoints s)))
(defn- lower? [c] (and (<= 97 c) (<= c 122)))
(defn- digit? [c] (and (<= 48 c) (<= c 57)))
(defn- alnum-lower? [c] (or (lower? c) (digit? c)))

(defn tab-id? [s] (and (string? s) (<= 8 (count s)) (<= (count s) 32) (chars-in? s alnum-lower?)))

(defn nonce?
  "A browser nonce: `<tab id>:<request number>`."
  [s]
  (and (string? s)
       (let [parts (ec.str/split s ":")]
         (and (= 2 (count parts)) (tab-id? (first parts))
              (let [n (nth parts 1)] (and (<= 1 (count n)) (<= (count n) 9) (chars-in? n digit?)))))))

(defn- exact-digits?
  "An integer too large for a JSON number travels as its decimal digits."
  [s]
  (and (string? s)
       (let [b (if (ec.str/starts-with? s "-") (ec.str/subs s 1 (count s)) s)]
         (and (<= 16 (count b)) (<= (count b) 100) (chars-in? b digit?) (not (ec.str/starts-with? b "0"))))))

(def safe-max 9007199254740991)

(defn wire-json
  "Closed data → a JSON value a browser decodes exactly: an integer outside
   the safe range (±(2^53-1)) becomes its decimal DIGITS, because a JSON
   number that large is rounded by every browser."
  [v]
  (cond
    (and (int? v) (or (< safe-max v) (< v (- safe-max)))) (str v)
    (map? v) (reduce (fn [m k] (assoc m k (wire-json (get v k)))) {} (keys v))
    (vector? v) (mapv wire-json v)
    (or (list? v) (seq? v)) (mapv wire-json v)
    :else v))

;; ── the codec: JSON value → value of the declared shape ──────────────────────

(defn- bad [why] (throw (ex-info why {:split/codec why})))

(defn decode
  "The value `v` (decoded JSON: string keys) denotes under wire `spec`, or a
   raise naming why. Shape only: the authority checks again and decides."
  [types spec v depth]
  (let [t (wire/spec-type types spec)]
    (cond
      (nil? t) (bad "unknown wire type")
      (= t :bool) (if (boolean? v) v (bad "expected a boolean"))
      (= t :exact) (cond (and (int? v) (<= (- safe-max) v) (<= v safe-max)) v
                         (exact-digits? v) (first (ec.str/parse-int v 10))
                         :else (bad "expected an exact integer"))
      (not (vector? t)) (bad "malformed contract type")
      (and (contains? #{:list :record} (first t)) (<= wire/max-depth depth)) (bad "nested too deep")
      (= (first t) :text) (if (and (string? v) (<= (nth t 1) (wire/text-length v))
                                   (<= (wire/text-length v) (nth t 2)))
                            v (bad "text out of bounds"))
      (= (first t) :int) (if (and (int? v) (<= (nth t 1) v) (<= v (nth t 2))) v (bad "integer out of bounds"))
      (= (first t) :one-of) (or (some (fn [k] (when (= (name k) v) k)) (rest t)) (bad "not one of the choices"))
      (= (first t) :list) (if (and (vector? v) (<= (count v) (nth t 1)))
                            (mapv (fn [x] (decode types (nth t 2) x (inc depth))) v)
                            (bad "expected a bounded list"))
      (= (first t) :record)
      (let [fields (nth t 1)]
        (if (and (map? v) (= (sort (map name (keys fields))) (sort (keys v))))
          (reduce (fn [m k] (assoc m k (decode types (get fields k) (get v (name k)) (inc depth)))) {} (keys fields))
          (bad "record keys differ")))
      :else (bad "unknown wire tag"))))

(def ^:private proposal-keys ["args" "digest" "nonce" "op" "request" "revision"])

(defn decode-proposal
  "A browser proposal → `[:ok proposal]` or `[:bad status reason]`."
  [a j]
  (let [c (:contract a)]
    (cond
      (not (and (map? j) (= proposal-keys (vec (sort (keys j)))))) [:bad 400 :malformed-proposal]
      (not (and (int? (get j "request")) (<= 1 (get j "request")) (<= (get j "request") safe-max)
                (int? (get j "revision")) (<= 0 (get j "revision")) (<= (get j "revision") safe-max)
                (string? (get j "digest")) (string? (get j "op")) (nonce? (get j "nonce"))))
      [:bad 400 :malformed-proposal]
      (not (= (:digest a) (get j "digest"))) [:bad 409 :client-outdated]
      :else
      (let [op (some (fn [k] (when (= (name k) (get j "op")) k)) (keys (:intents c)))]
        (if (nil? op)
          [:bad 400 :unknown-intent]
          (try [:ok {:request (get j "request") :revision (get j "revision") :digest (get j "digest")
                     :nonce (get j "nonce") :op op :actor nil
                     :args (decode (:wire c) (wire/args-spec c op) (get j "args") 0)}]
               (catch _ [:bad 400 :malformed-args])))))))

;; ── sessions: an HMAC-signed random id in a cookie ───────────────────────────

(defn cookie-mac
  "The session MAC: HMAC-SHA256 of the id, base64url without padding (43 chars)."
  [secret sid]
  (ec.str/replace (ec.io.crypto/b64url-encode (ec.io.crypto/hmac-sha256 secret sid)) "=" ""))

(defn- b64url-char? [c] (or (alnum-lower? c) (and (<= 65 c) (<= c 90)) (= c 45) (= c 95)))

(defn cookie-sid
  "The session id a `split_sid` cookie value carries, if its signature holds."
  [secret raw]
  (when (string? raw)
    (let [parts (ec.str/split raw ".")]
      (when (= 2 (count parts))
        (let [sid (first parts) m (second parts)]
          (when (and (<= 20 (count sid)) (<= (count sid) 64) (chars-in? sid b64url-char?)
                     (= 43 (count m)) (chars-in? m b64url-char?)
                     (ec.io.crypto/ct-eq (cookie-mac secret sid) m))
            sid))))))

(defn- cookie-value [secret sid] (str sid "." (cookie-mac secret sid)))

(defn- session-cookie
  "The session cookie, scoped to the app's mount (`/` alone, `/<stem>/` when
   several apps share the server): each app keeps its own session."
  [path value max-age]
  (str "split_sid=" value "; HttpOnly; SameSite=Strict; Path=" path "; Max-Age=" max-age))

;; ── responses ────────────────────────────────────────────────────────────────

(def ^:private no-store {"cache-control" "no-store" "x-content-type-options" "nosniff"})

(defn- send-json
  ([status v] (send-json status v {}))
  ([status v headers]
   {:status status
    :headers (merge no-store {"content-type" "application/json; charset=utf-8"} headers)
    :resp-body (ec.data.json/encode (wire-json v))}))

(defn- refuse [status reason] (send-json status {:ok false :reason reason}))

(def csp-page
  (str "default-src 'none'; script-src 'self'; worker-src 'self'; child-src 'self'; "
       "connect-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; "
       "object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"))

;; ── the hub: one per app — the open streams and presence ─────────────────────

(defn- sse-line [event v]
  (str "event: " event "\ndata: " (ec.data.json/encode (wire-json v)) "\n\n"))

(defn- hub-loop [auth st]
  (receive
    [:open pid who ip]
      (let [mine (count (filter (fn [s] (= ip (:ip s))) (vals (:streams st))))]
        (if (or (<= streams-total (count (:streams st))) (<= streams-per-client mine))
          (do (ec.system.process/send pid [:split/refused :too-many-streams]) (hub-loop auth st))
          (do (ec.system.process/send pid [:split/opened])
              (ec.system.process/send (ec.system.process/self) [:presence-changed])
              (hub-loop auth (assoc-in st [:streams pid] {:who who :ip ip})))))
    [:closed pid]
      (if (contains? (:streams st) pid)
        (do (ec.system.process/send (ec.system.process/self) [:presence-changed])
            (hub-loop auth (update st :streams dissoc pid)))
        (hub-loop auth st))
    [:presence-changed]
      (if (:people? st)
        (let [users (vec (sort (distinct (filter some? (map :who (vals (:streams st)))))))
              people (authority/ask auth :people {:users users})
              line (sse-line "presence" {:people (if (vector? people) people [])})]
          (doseq [pid (keys (:streams st))] (ec.system.process/send pid [:split/line line]))
          (hub-loop auth st))
        (hub-loop auth st))
    [:split/snapshot v]
      (let [line (sse-line "snapshot" (assoc (dissoc v :request :tab) :by (:tab v)))]
        (doseq [pid (keys (:streams st))] (ec.system.process/send pid [:split/line line]))
        (hub-loop auth st))
    [:streams from]
      (do (ec.system.process/send from [:split/streams (count (:streams st))]) (hub-loop auth st))
    [:stop] :stopped))

;; ── one mounted app ──────────────────────────────────────────────────────────

(defn mount
  "Start app `a`'s authority and hub. `opts`: `:stem` (the name it is served
   under), `:data` (a directory: an app that keeps :history records its
   commits in <data>/<stem>.fjall; nil keeps nothing), `:secret` (the session
   key), `:statics` (path under the mount → [file content-type csp?])."
  [a opts]
  (let [stem (:stem opts)
        log (when (and (some? (:data opts)) (< 0 (authority/history-size a)))
              (require 'ui.internal.split.persistence)
              ((ec.ns/fetch "ui.internal.split.persistence" "open") (str (:data opts) "/" stem ".fjall") stem))
        replay (if (nil? log) [] ((ec.ns/fetch "ui.internal.split.persistence" "proposals") log (:digest a)))
        auth (authority/start a {:replay replay
                                 :commit! (when (some? log)
                                            (let [append! (ec.ns/fetch "ui.internal.split.persistence" "append!")]
                                              (fn [commit] (append! log commit))))})
        hub (spawn (fn [] (hub-loop auth {:streams {} :people? (some? (authority/roster a))})))]
    (ec.system.process/send auth [:subscribe hub])
    {:app a :stem stem :auth auth :hub hub :log log :secret (:secret opts) :replayed (count replay)
     :statics (or (:statics opts) {})
     :sessions (atom {}) :next-request (atom 0)}))

;; ── requests ─────────────────────────────────────────────────────────────────

(defn- hosts-of
  "Every Host this server answers to: loopback on its port, plus `:hosts`."
  [port extra]
  (into #{(str "127.0.0.1:" port) (str "localhost:" port)} (or extra [])))

(defn- host-ok? [conn hosts] (contains? hosts (get (:headers conn) "host")))

(defn- origin-ok? [conn hosts]
  (let [o (get (:headers conn) "origin")]
    (or (nil? o)
        (some? (some (fn [h] (when (or (= o (str "http://" h)) (= o (str "https://" h))) h)) hosts)))))

(defn- json-body
  "The request body parsed as JSON: `[:ok value]` or `[:bad status reason]`."
  [conn]
  (let [ct (ec.str/trim (first (ec.str/split (ec.str/downcase (or (get (:headers conn) "content-type") "")) ";")))
        body (or (:body conn) "")]
    (cond
      (not (= "application/json" ct)) [:bad 415 :content-type-refused]
      (< max-body (ec.str/byte-size body)) [:bad 413 :oversized-body]
      ;; the decoder reads an object whose key is serde's private number
      ;; token as a NUMBER; a client never sends that key, so a body
      ;; containing it is refused rather than reshaped
      (ec.str/contains? body "$serde_json::private::Number") [:bad 400 :malformed-json]
      :else (let [j (try (ec.data.json/decode body) (catch _ ::bad))]
              (if (= j ::bad) [:bad 400 :malformed-json] [:ok j])))))

(defn- session-of [m conn]
  (when (some? (authority/roster (:app m)))
    (let [sid (cookie-sid (:secret m) (get (:cookies conn) "split_sid"))
          s (when sid (get @(:sessions m) sid))]
      (cond
        (nil? s) nil
        (< session-ttl-s (- (ec.core.time/system-time :second) (:created s))) (do (swap! (:sessions m) dissoc sid) nil)
        :else (assoc s :sid sid)))))

(defn- current [m] (authority/ask (:auth m) :current))

(defn- unavailable [] (refuse 503 :authority-unavailable))

(defn- write-refusal
  "Why a write request is refused before its body is looked at, or nil."
  [conn hosts]
  (cond
    (not (= "POST" (:method conn))) [405 :method-not-allowed]
    (not (origin-ok? conn hosts)) [403 :origin-refused]
    :else nil))

(defn- handle-intent [m conn hosts]
  (let [a (:app m)
        refusal (write-refusal conn hosts)
        body (when (nil? refusal) (json-body conn))]
    (cond
      (some? refusal) (refuse (first refusal) (second refusal))
      (= :bad (first body)) (refuse (nth body 1) (nth body 2))
      :else
      (let [j (nth body 1)
            d (decode-proposal a j)
            cur (fn [] (let [c (current m)] (if (map? c) c {})))]
        (if (= :bad (first d))
          (let [c (cur)]
            (send-json (nth d 1) {:ok false :reason (nth d 2) :request (when (map? j) (get j "request"))
                                  :revision (:revision c) :board (:board c)}))
          (let [session (session-of m conn)]
            (if (and (some? (authority/roster a)) (nil? session))
              (let [c (cur)]
                (send-json 401 {:ok false :reason :not-signed-in :revision (:revision c) :board (:board c)}))
              (let [n (swap! (:next-request m) inc)
                    tab (get (:headers conn) "x-split-tab")
                    p (assoc (nth d 1) :request n :actor (when (some? session) (:user session))
                             :tab (when (tab-id? tab) tab))
                    r (authority/ask (:auth m) :intent p)]
                (if (map? r)
                  (send-json (cond (:ok r) 200 (= :stale-revision (:reason r)) 409 :else 422)
                             (assoc r :request (get j "request")))
                  (unavailable))))))))))

(defn- stream-loop
  "Write lines the hub sends until the client goes away, then tell the hub."
  [conn hub]
  (receive
    [:split/line line]
      (if (ec.http/sse-write! conn line)
        (stream-loop conn hub)
        (do (ec.system.process/send hub [:closed (ec.system.process/self)]) conn))
    (after heartbeat-ms
      (if (ec.http/sse-write! conn ": \n\n")
        (stream-loop conn hub)
        (do (ec.system.process/send hub [:closed (ec.system.process/self)]) conn)))))

(defn- handle-events [m conn]
  (let [a (:app m)
        session (session-of m conn)
        who (when (some? session) (:user session))]
    (ec.system.process/send (:hub m) [:open (ec.system.process/self) who (:remote-ip conn)])
    (receive
      [:split/refused why] (refuse 503 why)
      [:split/opened]
        (let [c (current m)]
          (if (not (map? c))
            (do (ec.system.process/send (:hub m) [:closed (ec.system.process/self)]) (unavailable))
            (let [hello (merge {:digest (:digest a) :revision (:revision c) :board (:board c)
                                :recent (:recent c) :history (:history c)}
                               (when (some? (:people c))
                                 {:people (:people c) :me (when (some? who) (authority/person a who))}))
                  s (ec.http/sse-open! (assoc conn :resp-headers no-store))]
              (ec.http/sse-write! s (sse-line "hello" hello))
              (stream-loop s (:hub m)))))
      (after authority/timeout-ms (unavailable)))))

(defn- handle-login [m conn hosts]
  (let [people? (some? (authority/roster (:app m)))
        refusal (if people? (write-refusal conn hosts) [404 :not-found])
        body (when (nil? refusal) (json-body conn))]
    (cond
      (some? refusal) (refuse (first refusal) (second refusal))
      (= :bad (first body)) (refuse (nth body 1) (nth body 2))
      :else
      (let [j (nth body 1)
            user (when (map? j) (get j "user"))]
        (if (not (and (string? user) (<= 1 (count user)) (<= (count user) 64)))
          (refuse 400 :malformed-login)
          (let [p (authority/ask (:auth m) :login {:user user})]
            (cond
              ;; no answer (slow, or the authority is gone) is not a verdict
              (contains? #{:timeout :down} p) (unavailable)
              (not (map? p)) (refuse 403 :unknown-person)
              :else
              (let [sid (ec.str/replace (ec.io.crypto/b64url-encode (ec.io.crypto/rand-bytes 18)) "=" "")]
                (swap! (:sessions m) assoc sid {:user (:id p) :created (ec.core.time/system-time :second)})
                (send-json 200 {:ok true :person p}
                           {"set-cookie" (session-cookie (:cookie-path m) (cookie-value (:secret m) sid) session-ttl-s)})))))))))

(defn- handle-logout [m conn hosts]
  (cond
    (nil? (authority/roster (:app m))) (refuse 404 :not-found)
    (not (= "POST" (:method conn))) (refuse 405 :method-not-allowed)
    (not (origin-ok? conn hosts)) (refuse 403 :origin-refused)
    :else (let [sid (cookie-sid (:secret m) (get (:cookies conn) "split_sid"))]
            (when sid (swap! (:sessions m) dissoc sid))
            (send-json 200 {:ok true} {"set-cookie" (session-cookie (:cookie-path m) "" 0)}))))

(defn- handle-me [m conn]
  (if (nil? (authority/roster (:app m)))
    (refuse 404 :not-found)
    (let [s (session-of m conn)]
      (send-json 200 {:person (when (some? s) (authority/person (:app m) (:user s)))
                      :people (authority/public-people (:app m))}))))

(defn- handle-peek [m conn]
  (if (= 0 (authority/history-size (:app m)))
    (refuse 404 :not-found)
    (let [raw (get (:query conn) "revision")]
      (if (not (and (string? raw) (<= 1 (count raw)) (<= (count raw) 9) (chars-in? raw digit?)))
        (refuse 400 :malformed-revision)
        (let [p (authority/ask (:auth m) :peek {:revision (first (ec.str/parse-int raw 10))})]
          (if (map? p) (send-json 200 p) (unavailable)))))))

(defn- handle-static [m conn sub]
  (let [entry (get (:statics m) sub)]
    (cond
      (not (contains? #{"GET" "HEAD"} (:method conn))) (refuse 405 :method-not-allowed)
      (nil? entry) (refuse 404 :not-found)
      :else
      (let [file (nth entry 0)
            data (try (ec.io.files/read file) (catch _ nil))]
        (if (nil? data)
          (refuse 500 :static-unavailable)
          {:status 200
           :headers (cond-> (merge no-store {"content-type" (nth entry 1)})
                      (nth entry 2 nil) (assoc "content-security-policy" csp-page))
           :resp-body data})))))

;; ── the router ───────────────────────────────────────────────────────────────

(defn- unsafe-path? [raw]
  (let [l (ec.str/downcase raw)]
    (or (ec.str/contains? l "..") (ec.str/contains? l "%2e") (ec.str/contains? l "%2f")
        (ec.str/contains? l "%5c") (ec.str/contains? l "\\"))))

(def ^:private read-routes #{"/api/app" "/api/events" "/api/me" "/api/peek"})

(defn- route-app [m conn sub hosts]
  (cond
    ;; the read APIs answer GET only: a POST to /api/events must not open a stream
    (and (contains? read-routes sub) (not (= "GET" (:method conn)))) (refuse 405 :method-not-allowed)
    (= sub "/api/app") (send-json 200 {:app (:stem m) :digest (:digest (:app m)) :contract (:contract (:app m))})
    (= sub "/api/intent") (handle-intent m conn hosts)
    (= sub "/api/events") (handle-events m conn)
    (= sub "/api/login") (handle-login m conn hosts)
    (= sub "/api/logout") (handle-logout m conn hosts)
    (= sub "/api/me") (handle-me m conn)
    (= sub "/api/peek") (handle-peek m conn)
    :else (handle-static m conn sub)))

(defn router
  "The handler for `mounts` (a map of prefix → mount; prefix \"\" is the root
   app) plus an optional index page (html) served at `/` when no app sits at
   the root. `hosts` is the set of Host values this server answers to."
  [mounts index hosts]
  (fn [conn]
    (let [raw (or (:path conn) "/")]
      (cond
        (unsafe-path? raw) (refuse 404 :not-found)
        (not (host-ok? conn (hosts))) (refuse 403 :host-refused)
        (contains? mounts "") (route-app (get mounts "") conn raw (hosts))
        (and (= raw "/") (some? index))
        {:status 200 :headers (merge no-store {"content-type" "text/html; charset=utf-8"}) :resp-body index}
        :else
        (let [seg (second (ec.str/split raw "/"))
              m (get mounts (or seg ""))]
          (cond
            (nil? m) (refuse 404 :not-found)
            (= raw (str "/" seg)) {:status 302 :headers {"location" (str "/" seg "/")} :resp-body ""}
            :else (route-app m conn (ec.str/subs raw (inc (count seg)) (count raw)) (hosts))))))))

;; ── serving ──────────────────────────────────────────────────────────────────

(defn serve
  "Serve split apps over HTTP. `apps` is a vector of `[stem app-value]`, or
   one app value. One app is served at `/`; several are each served at
   `/<stem>/`, with `:index` (html) at `/`. `opts`:

     :port     default 4040; 0 picks a free one (read it from the answer)
     :host     the address to listen on; default 127.0.0.1
     :hosts    extra Host values to answer to, e.g. [\"app.example.org\"]
               when a proxy sits in front
     :data     a directory for durable logs; nil keeps no history on disk
     :statics  (fn [stem]) → {path [file content-type csp?]}: files to serve
               under each mount, for a client that brings its own page
     :index    html for `/` when several apps share the server

   Answers `{:port :url :mounts :server}`; `stop` ends it."
  ([apps] (serve apps {}))
  ([apps opts]
   (let [apps (if (map? apps) [[(:name apps) apps]] apps)
         secret (ec.io.crypto/rand-bytes 32)
         statics (or (:statics opts) (fn [_] {}))
         mounts (reduce (fn [acc [stem a]]
                          (assoc acc stem (mount a {:stem stem :data (:data opts) :secret secret
                                                    :statics (statics stem)})))
                        {} apps)
         routed (if (= 1 (count apps))
                  {"" (assoc (get mounts (first (first apps))) :cookie-path "/")}
                  (reduce (fn [acc [stem m]] (assoc acc stem (assoc m :cookie-path (str "/" stem "/")))) {} mounts))
         hosts (atom (hosts-of (get opts :port 4040) (:hosts opts)))
         srv (ec.http/serve! (get opts :host "127.0.0.1") (get opts :port 4040)
                             (router routed (:index opts) (fn [] @hosts)))]
     (reset! hosts (hosts-of (:port srv) (:hosts opts)))
     {:port (:port srv) :url (str "http://127.0.0.1:" (:port srv)) :mounts mounts :server srv})))

(defn stop
  "Stop a server `serve` answered: its listener, hubs and authorities."
  [served]
  (ec.http/stop! (:id (:server served)))
  (doseq [[_ m] (:mounts served)]
    (ec.system.process/send (:hub m) [:stop])
    (authority/ask (:auth m) :stop)
    (when (some? (:log m)) ((ec.ns/fetch "ui.internal.split.persistence" "close") (:log m))))
  :stopped)
