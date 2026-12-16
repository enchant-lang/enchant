(ns ec.api.broker-test
  (:require [clojure.string :as str]
            [bl.json :as json]
            [integrations.sync.relationships :as rel] [integrations.sync.connected :as connected]
            [integrations.providers.google.fake-drive :as fake]
            [integrations.sync.keep :as keep]
            [integrations.sync.observation :as obs] [datom :as d] [compiler.datalog.relation :as relation]
            [datom.replica.apply :as log] [datom.change.dbsp.replica :as replica]
            [datom.store.durable :as durable] [datom.store.ec :as ec-store]
            [integrations.sync.effect :as effect] [integrations.providers.google.workspace :as workspace] [integrations.domains.availability :as availability] [integrations.sync.planner :as relationship]
            [gateway.client :as api] [gen.chat :as chat] [integrations.preview :as access] [veritas :as v]
            [gateway.policy :as routes]
            [gateway.station :as station]
            [gateway :as broker]))

;; The broker end to end: a fake upstream on loopback, a system-mode policy
;; in the service-gateway's format, HTTP over TCP and the Unix socket, and
;; the EDN protocol through the native gateway.client/rpc.

(def DIR (str "/tmp/ec-api-test-" (ec.sys/pid)))
(def SECRET "sk-test-SECRET-abcdefghijkl")
(def UP (+ 20000 (mod (ec.os/getpid) 20000)))
(def TCP (+ 40000 (mod (ec.os/getpid) 20000)))
(def SOCK (str DIR "/gw.sock"))
(def POLICY (str DIR "/policy.edn"))

(ec.io.files/mkdir-p DIR)
(ec.sys/set-env! "ENCHANT_API_HOME" (str DIR "/home"))
(ec.sys/set-env! "ENCHANT_API_SOCK" SOCK)

(def results (atom []))
(defn check [label ok]
  (swap! results conj [label (boolean ok)])
  (println (if ok "  PASS:" "  FAIL:") label))

;; ── fake upstream ────────────────────────────────────────────────────

(defn- up-read [fd]
  (loop [acc ""]
    (let [i (ec.data.bytes/index-of acc "\r\n\r\n")]
      (if i
        (let [head (ec.data.bytes/utf8 (ec.data.bytes/part acc 0 i))
              cl (some (fn [l] (let [[k v] (str/split l #":\s*" 2)]
                                 (when (= "content-length" (str/lower-case k)) (parse-long v))))
                       (rest (str/split head #"\r\n")))
              need (+ i 4 (or cl 0))]
          (loop [a acc]
            (if (>= (ec.data.bytes/size a) need)
              {:head head :body (ec.data.bytes/part a (+ i 4) (or cl 0))}
              (let [ch (ec.unix/read fd 65536)]
                (cond (= ch :eof) {:head head :body ""}
                      (nil? ch) (do (ec.os/poll [fd] 50) (recur a))
                      :else (recur (ec.data.bytes/concat a ch)))))))
        (let [ch (ec.unix/read fd 65536)]
          (cond (= ch :eof) nil
                (nil? ch) (do (ec.os/poll [fd] 50) (recur acc))
                :else (recur (ec.data.bytes/concat acc ch))))))))

(defn- header [head k]
  (some (fn [l] (let [[hk v] (str/split l #":\s*" 2)] (when (= k (str/lower-case hk)) v)))
        (rest (str/split head #"\r\n"))))

(defn- hex [n]
  (if (< n 16) (subs "0123456789abcdef" n (inc n)) (str (hex (quot n 16)) (hex (mod n 16)))))

(defn- chunk [fd bytes]
  (ec.unix/write fd (str (hex (ec.data.bytes/size bytes)) "\r\n"))
  (ec.unix/write fd bytes)
  (ec.unix/write fd "\r\n")
  (ec.system.process/sleep 20))

(def E-ACUTE "é")
(def BIN (ec.data.bytes/from-iolist (vec (range 256))))

(def remote (fake/make))
(def reconnect-on-page (atom nil))
(def calendar-state (atom :busy))
(def preferred (atom "am"))
(def submitted (atom []))
(def mail-calls (atom 0))
(def mail-labels (atom ["Label_A"]))
(def calendar-calls (atom 0))
(def calls (atom []))
(def linked (atom "c1"))

(defn- upstream-conn [fd]
  (let [{:keys [head body]} (up-read fd)
        path (second (str/split (first (str/split head #"\r\n")) #" "))]
    (cond
      (= path "/v1/submit")
      (let [key (header head "idempotency-key")
            accepted (swap! submitted conj key)]
        (when (> (count accepted) 1)
          (let [raw (json/encode {"accepted" key})]
            (ec.unix/write fd (str "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: "
                                   (ec.data.bytes/size raw) "\r\n\r\n" raw)))))
      (str/starts-with? path "/gmail/v1/users/me/messages/m1?")
      (let [raw (json/encode {"id" "m1" "labelIds" @mail-labels "headers" ["private-header"]})]
        (swap! mail-calls inc)
        (ec.unix/write fd (str "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: "
                               (ec.data.bytes/size raw) "\r\n\r\n" raw)))
      (= path "/v1/chat/completions")
      (let [request (json/decode body)
            raw (json/encode {"choices" [{"message" {"content" (get-in request ["messages" 0 "content"])}}]})]
        (ec.unix/write fd (str "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: "
                               (ec.data.bytes/size raw) "\r\n\r\n" raw)))
      (or (str/starts-with? path "/drive/v3/") (= path "/calendar/v3/freeBusy"))
      (let [resp (if (= path "/calendar/v3/freeBusy")
                   (do (swap! calendar-calls inc)
                       (let [req (json/decode body)]
                         {:ok {"timeMin" (get req "timeMin") "timeMax" (get req "timeMax")
                               "calendars" {"primary" (case @calendar-state
                                                        :free {"busy" []}
                                                        :error {"busy" [] "errors" [{"reason" "internalError"}]}
                                                        {"busy" [{"start" "2026-01-01T09:00:00Z"
                                                                  "end" "2026-01-01T10:00:00Z"}]})}}}))
                   ((fake/get-fn remote) (str "https://www.googleapis.com" path)))
            raw (json/encode (or (:ok resp) {}))]
        ;; Rotate after the provider builds a page and before it returns.
        (when (and @reconnect-on-page (str/starts-with? path "/drive/v3/changes?")
                   (zero? (swap! reconnect-on-page dec)))
          (reset! reconnect-on-page nil)
          (broker/connect! (broker/keys!) "fake-key" SECRET))
        (ec.unix/write fd (str "HTTP/1.1 " (or (get-in resp [:error :status]) 200)
                               " Reply\r\ncontent-type: application/json\r\ncontent-length: "
                               (ec.data.bytes/size raw) "\r\n\r\n" raw)))
      (contains? #{"/opportunities/o1" "/contacts/c1" "/contacts/c2"} path)
      (let [v (case path
                "/opportunities/o1" {"opportunity" {"id" "o1" "locationId" "l1" "contactId" @linked}}
                "/contacts/c1" {"contact" {"id" "c1" "locationId" "l1" "name" "Amal" "slot" @preferred}}
                "/contacts/c2" {"contact" {"id" "c2" "locationId" "l1" "name" "Noor" "slot" "am"}})
            body (json/encode v)]
        (swap! calls conj path)
        (ec.unix/write fd (str "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: "
                               (ec.data.bytes/size body) "\r\n\r\n" body)))
      (or (= path "/fake-key/v1/echo") (str/starts-with? path "/v1/echo"))
      (let [j (json/encode {"selector" (header head "x-station-key-ref")
                            "key_ok" (= SECRET (header head "x-api-key"))
                            "auth" (header head "authorization")
                            "beta" (header head "anthropic-beta")
                            "accept_encoding" (header head "accept-encoding")
                            "body" (ec.data.bytes/utf8 body)
                            "query" (second (str/split path #"\?" 2))})]
        (ec.unix/write fd (str "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: "
                               (ec.data.bytes/size j) "\r\nset-cookie: s=1\r\n\r\n"))
        (ec.unix/write fd j))
      (= path "/v1/stream")
      (do (ec.unix/write fd "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n")
          (chunk fd (ec.data.bytes/concat "data: h" (ec.data.bytes/part E-ACUTE 0 1)))
          (chunk fd (ec.data.bytes/concat (ec.data.bytes/part E-ACUTE 1 1) "llo\n\n"))
          (chunk fd (str "data: leak " (subs SECRET 0 10)))
          (chunk fd (str (subs SECRET 10) " end\n\n"))
          (ec.unix/write fd "0\r\n\r\n"))
      (str/starts-with? path "/v1/frame/")
      (ec.unix/write fd
        (str "HTTP/1.1 " (cond (str/ends-with? path "error") "429 Busy"
                                      (= path "/v1/frame/partial") "206 Partial Content"
                                      :else "200 OK")
             "\r\ncontent-type: application/json\r\n"
             (case path
               "/v1/frame/short" "content-length: 5\r\n\r\ntrue"
               "/v1/frame/shorterror" "content-length: 5\r\n\r\ntrue"
               "/v1/frame/ambiguous" "content-length: 4\r\ntransfer-encoding: chunked\r\n\r\n4\r\ntrue\r\n0\r\n\r\n"
               "/v1/frame/missing" "transfer-encoding: chunked\r\n\r\n4\r\ntrue\r\n"
               "/v1/frame/trailer" "transfer-encoding: chunked\r\n\r\n4\r\ntrue\r\n0\r\n"
               "/v1/frame/close" "connection: close\r\n\r\ntrue"
               "/v1/frame/fixed" "content-length: 4\r\n\r\ntrue"
               "transfer-encoding: chunked\r\n\r\n2\r\ntr\r\n2\r\nue\r\n0\r\nx-test: done\r\n\r\n")))
      (= path "/v1/fail")
      (let [j "{\"error\":{\"type\":\"rate_limit_error\"}}"]
        (ec.unix/write fd (str "HTTP/1.1 429 Too Many Requests\r\ncontent-type: application/json\r\nretry-after: 7\r\ncontent-length: "
                               (count j) "\r\n\r\n" j)))
      (= path "/v1/bin")
      (do (ec.unix/write fd (str "HTTP/1.1 200 OK\r\ncontent-type: application/octet-stream\r\ncontent-length: 256\r\n\r\n"))
          (ec.unix/write fd BIN))
      :else
      (ec.unix/write fd "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\n\r\n"))
    (ec.unix/close fd)))

(def up-fd (ec.tcp/listen "127.0.0.1" UP))
(def up-running (atom true))
(ec.system.process/spawn (fn [] (loop []
                        (when @up-running
                          (ec.os/poll [up-fd] 250)
                          (when-let [c (ec.tcp/accept up-fd)] (ec.system.process/spawn (fn [] (upstream-conn c))))
                          (recur)))
                 (ec.unix/close up-fd)))

;; ── policy (service-gateway format) and a connection ─────────────────

(def own-uid (parse-long (second (str/split (str/trim (some #(when (str/starts-with? % "Uid:") %)
                                                             (str/split-lines (str (ec.io.files/read "/proc/self/status")))))
                                            #"\s+"))))

(defn policy [extra-routes]
  {:listen {:unix SOCK :tcp TCP :audit (str DIR "/audit.jsonl")}
   :users {own-uid {:name "tester" :routes #{"fake" "strict" "fake2" "gmail" "google-drive"}}}
   :routes (merge {"fake" {:upstream (str "http://127.0.0.1:" UP) :paths ["/v1/" "/opportunities/" "/contacts/" "/drive/v3/" "/calendar/v3/freeBusy"] :pool ["fake-key"]
                           :dlp :redact :auth {:header "x-api-key"}
                           :headers {"anthropic-beta" "oauth-2025-04-20"}}
                   "gmail" {:upstream (str "http://127.0.0.1:" UP) :paths ["/gmail/v1/"] :pool ["mail-key"]}
                   "google-drive" {:upstream (str "http://127.0.0.1:" UP) :paths ["/drive/v3/"] :pool ["drive-key"]}
                   "strict" {:upstream (str "http://127.0.0.1:" UP) :operations {"POST" ["/v1/echo"]}
                             :pool ["fake-key"] :dlp :block :auth {:header "x-api-key"}}
                   "nogrant" {:upstream (str "http://127.0.0.1:" UP) :pool ["fake-key"]}}
                  extra-routes)})

(let [load-policy (routes/loader POLICY nil)]
  (check "missing policy denies all routes" (and (:policy-error (load-policy)) (empty? (:routes (load-policy)))))
  (ec.io.files/write POLICY "[]")
  (check "invalid policy never selects personal routes" (:policy-error (load-policy))))
(check "omitted restrictions allow requests" (routes/allowed? {} :get "/user"))
(doseq [spec [{:paths []} {:apis {}} {:operations nil}]]
  (check (str "empty restriction denies requests " spec) (not (routes/allowed? spec :get "/user"))))

(ec.io.files/write POLICY (pr-str (policy {})))
(broker/use-policy! POLICY)
;; A namespace migration must leave previously sealed keys and grant signatures usable.
(let [keys (broker/keys!)
      master (ec.io.crypto/b64-decode (str/trim (str (ec.io.files/read (str DIR "/home/master.key")))))]
  (check "pre-cutover credential key preserved"
         (= (:store keys) (ec.io.crypto/hmac-sha256 master "ec.api/credential-store/v1")))
  (check "pre-cutover grant signer preserved"
         (= (:seed keys) (ec.io.crypto/hmac-sha256 master "ec.api/grant-root/v1"))))
(broker/connect! (broker/keys!) "fake-key" SECRET)
(broker/connect! (broker/keys!) "mail-key" "test-mail-credential")
(broker/connect! (broker/keys!) "drive-key" "test-drive-credential")
(ec.system.process/spawn (fn [] (broker/serve! POLICY)))
(loop [i 0] (when (and (< i 100) (not (ec.io.files/exists? SOCK))) (ec.system.process/sleep 50) (recur (inc i))))
(ec.system.process/sleep 200)

(let [dir (str DIR "/relationships")
      db (durable/open dir)
      conn (d/connect-with db obs/schema)
      c (rel/open conn :fake "l1" 1 60000)
      cold (rel/opportunity-contact! c "o1")
      calendar-args {:calendar "primary" :start "2026-01-01T00:00:00Z" :end "2026-01-02T00:00:00Z"}
      cal (connected/read! c connected/calendar-busy calendar-args)]
  (check "cold relationship reads both endpoints" (= ["Amal" [false false]] [(:name cold) (:hits cold)]))
  (durable/checkpoint! db)
  (d/close! conn)
  (let [db2 (durable/open dir) conn2 (d/connect-with db2)
        c2 (rel/open conn2 :fake "l1" 1 60000)]
    (try
      (check "versioned Calendar projection survives checkpoint and reopen"
             (let [warm (connected/read! c2 connected/calendar-busy calendar-args :cache-only)]
               (and (= :provider (:source cal)) (= :cache (:source warm))
                    (= (:observation cal) (:observation warm)) (= (:value cal) (:value warm)))))
      (check "a host receipt resolves purely at its recorded basis after restart"
             (= (:value cal)
                (:value (connected/query-at (d/as-of (d/db conn2) (:basis cal)) (:receipt cal) (:at cal)))))
      (check "reopen joins cached facts without HTTP"
             (and (= [true true] (:hits (rel/opportunity-contact! c2 "o1"))) (= 2 (count @calls))))
      (let [args [(:context cold) "o1" (:at cold)]]
        (check "pure computed relation from persisted observations"
               (= [["o1" "c1"]] (relation/eval-relation (d/db conn2) :~connector/opportunity-contact args {})))
        (check "expired edge absent" (nil? (rel/resolve-at (d/db conn2) (:context cold) "o1" (+ (:at cold) 60001))))
        (check "new generation cannot read old edge"
               (nil? (rel/resolve-at (d/db conn2) (assoc (:context cold) :grant-generation 2) "o1" (:at cold)))))
      (rel/invalidate! c2 :contact "c1")
      (check "incomplete observation invalidates edge"
             (nil? (rel/resolve-at (d/db conn2) (:context cold) "o1" (connected/now))))
      (check "contact edit refreshes only contact"
             (= [true false] (:hits (rel/opportunity-contact! c2 "o1"))))
      (reset! linked "c2")
      (rel/invalidate! c2 :opportunity "o1")
      (check "reassignment follows the new link"
             (= "Noor" (:name (rel/opportunity-contact! c2 "o1"))))
      (check "minimal requests" (= ["/opportunities/o1" "/contacts/c1" "/contacts/c1"
                                     "/opportunities/o1" "/contacts/c2"] @calls))
      (let [busy #(connected/calendar-busy! c2 "primary" "2026-01-01T00:00:00Z" "2026-01-02T00:00:00Z")]
        (check "calendar projects and reuses complete intervals"
               (and (= [["2026-01-01T09:00:00Z" "2026-01-01T10:00:00Z"]] (:busy (busy)))
                    (:hit? (busy)) (= 1 @calendar-calls))))
      (let [args calendar-args
            op connected/calendar-busy
            run (fn [mode] (connected/read! c2 op args mode))
            prior (run :cache-only)
            old-db (d/db conn2)]
        (check "cache-only shares Calendar adapter state" (= :cache (:source prior)))
        (check "projection revision partitions observations"
               (= :miss (:source (connected/read! c2 (assoc op :revision 2) args :cache-only))))
        (check "resource partitions observations"
               (= :miss (:source (connected/read! c2 op (assoc args :calendar "other") :cache-only))))
        (check "cache-only has no upstream effects" (= 1 @calendar-calls))
        (check "expired receipts cannot establish availability"
               (nil? (connected/query-at old-db (:receipt prior) (:expires-at prior))))
        (connected/invalidate! c2 op args)
        (check "invalidation preserves the historical answer"
               (and (= :miss (:source (run :cache-only)))
                    (= (:value prior) (:value (connected/query-at old-db (:receipt prior) (:at prior))))))
        (check "miss and explicit refresh each fetch once"
               (and (= :provider (:source (run :prefer-cache)))
                    (= :provider (:source (run :refresh))) (= 3 @calendar-calls)))
        (check "an incomplete provider response cannot become a hit"
               (let [missing (assoc args :calendar "other")]
                 (and (try (connected/read! c2 op missing) false (catch e true))
                      (= :miss (:source (connected/read! c2 op missing :cache-only))))))
        (check "cache admits no arbitrary POST"
               (try (connected/read! c2 (assoc op :request (fn [_] {:method :post :path "/v1/echo"})) args)
                    false (catch e true)))
        (let [other (connected/session conn2 :fake "l1" 1 60000)
              op2 (assoc op :revision 13)
              results (atom [])
              n @calendar-calls]
          (doseq [session [c2 other c2 other]]
            (ec.system.process/spawn
              (fn [] (swap! results conj
                       (try (:source (connected/read! session op2 args)) (catch e :failed))))))
          (loop [attempt 0]
            (when (and (< (count @results) 4) (< attempt 500))
              (ec.system.process/sleep 20) (recur (inc attempt))))
          (check "four readers across two handles share one cache miss"
                 (and (= {:provider 1 :cache 3} (frequencies @results))
                      (= (inc n) @calendar-calls)))
          (let [race (assoc op2 :project
                       (fn [a body]
                         (connected/invalidate! other op2 a)
                         ((:project op2) a body)))]
            (check "invalidation during a refresh vetoes the late answer"
                   (and (try (connected/read! c2 race args :refresh) false
                             (catch e (= :superseded (:reason (ex-data e)))))
                        (= :miss (:source (connected/read! other op2 args :cache-only)))))))
        (check "connection change during projection prevents admission"
               (let [changed (assoc op :revision 9
                                 :project (fn [_ _] (broker/connect! (broker/keys!) "fake-key" SECRET) []))]
                 (and (try (connected/read! c2 changed args) false (catch e true))
                      (= :miss (:source (connected/read! c2 changed args :cache-only)))))))
      (broker/disconnect! (broker/keys!) "fake-key")
      (check "disconnect denies warm reads"
             (try (rel/opportunity-contact! c2 "o1") false (catch e true)))
      (broker/connect! (broker/keys!) "fake-key" SECRET)
      (check "reconnecting the same token starts a new observation scope"
             (= [false false] (:hits (rel/opportunity-contact! c2 "o1"))))
      (check "ungranted route cannot acquire a cache partition"
             (= :not-granted (:error (api/read-scope :nogrant "/contacts/c1"))))
      (finally (d/close! conn2)))))

(let [dir (str DIR "/drive")
      mirror (fn [conn] (connected/drive-keep
                           (connected/session conn :fake "account" 1 60000) ["folder"]))
      sync! (fn [conn] (keep/step! (mirror conn)))
      store (durable/open dir)
      conn (d/connect-with store (keep/full-schema))]
  (fake/add! remote "folder" {:name "Folder" :parent "root" :folder? true})
  (fake/add! remote "file" {:name "demo" :parent "folder" :content "body"})
  (fake/add! remote "elsewhere" {:name "other" :parent "root" :content "other"})
  (check "seed Drive via broker" (= :seeded (:ok (sync! conn))))
  (durable/checkpoint! store)
  (d/close! conn)
  (let [c (d/connect-with (durable/open dir))]
    (try
      (fake/rename! remote "file" "updated")
      (check "resume Drive cursor after reopen" (= :paged (:ok (sync! c))))
      (check "projected tree excludes unrelated roots"
             (= #{["updated"] ["Folder"]} (d/q '[:find ?n :where [?e :file/name ?n]] (d/db c))))
      (let [before (mirror c)]
        (let [cursor #(keep/cursor (d/db c) (:feed before))
              prior (cursor)]
          (doseq [id ["first" "second" "withheld"]]
            (fake/add! remote id {:name id :parent "folder" :content "body"}))
          (reset! reconnect-on-page 2)
          (let [report (keep/step! before)]
            (check "reconnect during the final Drive page withholds its response"
                   (and (nil? @reconnect-on-page) (= 1 (:pages report))
                        (= :connection-changed (get-in report [:error :reason]))))
            (check "the old cursor stays put and the entire staged walk is discarded"
                   (and (= prior (cursor))
                        (= #{["updated"] ["Folder"]}
                           (d/q '[:find ?n :where [?e :file/name ?n]] (d/db c)))))))
        (check "new connection cannot resume another account cursor"
               (not= (:namespace (:feed before)) (:namespace (:feed (mirror c)))))
        (check "old feed refuses page after reconnect"
               (some? (:error ((:get before) "https://www.googleapis.com/drive/v3/changes/startPageToken")))))
      (finally (d/close! c)))))

(defn http [method path & [opts]]
  (ec.http/request (merge {:method method :url (str "http://127.0.0.1:" TCP path) :timeout-ms 10000} opts)))

;; ── HTTP over loopback TCP (uid from /proc/net/tcp) ──────────────────

(let [r (http "GET" "/health")] (check "health answers ok" (and (= 200 (:status r)) (= "ok" (:body r)))))

(let [r (http "POST" "/fake/v1/echo?x=1"
              {:headers {"x-api-key" "ph:service-gateway" "authorization" "Bearer caller-own"
                         "anthropic-beta" "tools-2024" "accept-encoding" "gzip" "content-type" "application/json"}
               :body "{\"q\":\"hi\"}"})
      j (json/decode (:body r))]
  (check "stored key reaches upstream, caller's placeholder does not" (true? (get j "key_ok")))
  (check "caller's Authorization is dropped" (nil? (get j "auth")))
  (check "anthropic-beta is unioned, not replaced"
         (= #{"tools-2024" "oauth-2025-04-20"} (set (str/split (str (get j "beta")) #","))))
  (check "accept-encoding is dropped so replies can be scrubbed" (nil? (get j "accept_encoding")))
  (check "body and query pass through" (and (= "{\"q\":\"hi\"}" (get j "body")) (= "x=1" (get j "query"))))
  (check "set-cookie never comes back" (nil? (get (:headers r) "set-cookie"))))

(let [r (http "GET" "/fake/v1/stream")
      want (str "data: héllo\n\ndata: leak [REDACTED] end\n\n")]
  (check "SSE relays byte-exact across a split UTF-8 character" (str/starts-with? (str (:body r)) "data: héllo\n\n"))
  (check "own secret split across two chunks is scrubbed" (= want (:body r))))

(let [r (http "GET" "/fake/v1/fail")]
  (check "upstream 429 passes through with its body and retry-after"
         (and (= 429 (:status r)) (str/includes? (str (:body r)) "rate_limit_error")
              (= "7" (get (:headers r) "retry-after")))))

(let [r (http "GET" "/fake/v1/bin")]
  (check "binary body is intact" (and (= 200 (:status r)) (= 256 (ec.data.bytes/size (:body r)))
                                      (= (ec.data.bytes/to-list BIN) (ec.data.bytes/to-list (:body r))))))

(check "path outside the allowlist is refused" (= 403 (:status (http "GET" "/fake/v2/other"))))
(check "route the uid does not hold is refused" (= 403 (:status (http "GET" "/nogrant/x"))))
(check "unknown route is 404" (= 404 (:status (http "GET" "/nope/x"))))
(check "strict route refuses a method it does not list" (= 403 (:status (http "GET" "/strict/v1/echo"))))
(check "strict route with :dlp :block refuses secret material"
       (= 422 (:status (http "POST" "/strict/v1/echo" {:body "key sk-ant-abcdefghijklmnopqrstuvwxyz0123"}))))
(let [r (http "POST" "/fake/v1/echo" {:body (str "my key is " SECRET)})]
  (check ":dlp :redact replaces our own secret in the outgoing body"
         (= "my key is [REDACTED]" (get (json/decode (:body r)) "body"))))

;; ── HTTP over the Unix socket (uid + pid from SO_PEERCRED) ───────────
(assert (contains? #{:little :big} (ec.system/info :endian)))

(let [fd (ec.unix/connect SOCK)]
  (ec.unix/write fd "GET /fake/v1/echo HTTP/1.1\r\nhost: x\r\n\r\n")
  (let [raw (loop [acc ""]
              (let [ch (ec.unix/read fd 65536)]
                (cond (= ch :eof) acc
                      (nil? ch) (do (ec.os/poll [fd] 100) (recur acc))
                      :else (recur (ec.data.bytes/concat acc ch)))))]
    (ec.unix/close fd)
    (check "the same socket speaks HTTP" (str/starts-with? (str (ec.data.bytes/utf8 raw)) "HTTP/1.1 200"))))

;; A personal gateway reference is attached after the Biscuit check.
(let [caller {:uid own-uid :ids ["fixture"] :program "fixture"}
      row {:id "fake-key" :port UP :status "active" :url (str "http://127.0.0.1:" UP)}
      ks (assoc (broker/keys!) :vault-resolver #(station/route-material [row] %))
      req {:service "nogrant" :path "/v1/echo" :method :get :headers {"x-station-key-ref" "forged"}}
      call (fn [] (broker/call ks caller req))]
  (check "a station slot alone is not a grant" (= :not-granted (:error (call))))
  (let [g (broker/grant! ks "fixture" "nogrant" ["get"])
        response (call)]
    (check "only the personal reference reaches the gateway"
           (and (= "ph:fake-key:personal:enchant" (get-in response [:body "selector"]))
                (false? (get-in response [:body "key_ok"]))))
    (broker/revoke! (:id g))
    (check "revocation closes station route" (= :not-granted (:error (call))))))

;; ── the EDN protocol through native gateway.client/rpc ───────────────────────

(let [w (api/whoami)]
  (check "whoami names this program by its realm statement"
         (and (:ok w) (some #(and (str/starts-with? % "realm:") (str/ends-with? % "broker_test.ec")) (:ids w)))))
(let [messages [{:role "user" :content "test"}]]
  (check "gen.chat can use a granted service without a direct API key"
         (= {:ok "test"} (chat/chat {:gateway :fake :model "fixture"} messages)))
  (check "a denied chat stays denied"
         (= :not-granted (get-in (chat/chat {:gateway :nogrant :model "fixture"} messages)
                                  [:error :transport]))))
(let [r (api/post :fake "/v1/echo" {"n" 1})]
  (check "gateway.client call works with the policy's uid grant"
         (and (= 200 (:status r)) (true? (get-in r [:body "key_ok"])) (= "{\"n\":1}" (get-in r [:body "body"])))))
(let [read (fn [frame n] (api/get :fake (str "/v1/frame/" frame) {:max-bytes n}))]
  (doseq [frame ["short" "shorterror" "ambiguous" "missing" "trailer"]]
    (let [r (read frame 16)]
      (check (str "reject incomplete or conflicting frame " frame)
             (and (= :upstream (:error r)) (= :uncertain (:outcome r)) (nil? (:body r))))))
  (doseq [frame ["chunked" "fixed" "close" "error"]]
    (let [r (read frame 3) ok (read frame 4)]
      (check (str "refuse oversized body " frame)
             (and (= :upstream (:error r)) (= :too-large (:detail r)) (nil? (:body r))))
      (check (str "allow exact body " frame)
             (and (= (if (= frame "error") 429 200) (:status ok)) (true? (:body ok))))))
  (doseq [bad [-1 2.5]]
    (check "invalid byte budgets cannot bypass limits" (= :bad-limit (:error (read "fixed" bad))))))

(let [ledger (access/open-ledger)
      session (connected/session ledger :fake "framing" 1 60000)
      operation {:id :fake/frame :revision 1
                 :request (fn [frame] {:method :get :path (str "/v1/frame/" frame)})
                 :project (fn [_ body] body)}]
  (try
    (doseq [frame ["partial" "short" "missing"]]
      (check (str "incomplete data never enters the cache " frame)
             (and (try (connected/read! session operation frame) false
                       (catch e (= (if (= frame "partial") 206 :upstream)
                                   (if (= frame "partial") (:status (ex-data e)) (:reason (ex-data e))))))
                  (= :miss (:source (connected/read! session operation frame :cache-only))))))
    (check "complete JSON can still enter the cache"
           (true? (:value (connected/read! session operation "fixed"))))
    (finally (d/close! ledger))))
(check "gateway.client refuses a route the uid does not hold" (= :not-granted (:error (api/get :nogrant "/x"))))

(let [me (first (filter #(str/starts-with? % "realm:") (:ids (api/whoami))))
      g (broker/grant! (broker/keys!) me "nogrant" ["get"])]
  (check "a signed grant to this realm program opens a route the uid lacks"
         (not= :not-granted (:error (api/get :nogrant "/v1/echo"))))
  (check "that grant covers only the methods it names"
         (= :not-granted (:error (api/post :nogrant "/v1/echo" {}))))
  (broker/revoke! (:id g))
  (check "revoking it closes the route again" (= :not-granted (:error (api/get :nogrant "/v1/echo")))))

(defn check-reopen! [label open checkpoint! host request]
  (let [dir (str DIR "/ledger-" label)
        before (count @calls)
        run-at (fn [location f]
                 (let [store (open dir) ledger (access/open-ledger store)]
                   (try
                     (let [s (connected/session ledger :nogrant location 1 60000)
                           spec (get-in host [:catalog (:operation request)])
                           binding (access/bind-account! s spec (:resource request))
                           bound (assoc-in host [:accounts (:account request)] binding)
                           plan (access/prepare bound request)
                           ticket (fn [] (:expected (access/view (d/db ledger) plan)))]
                       (f (fn [] (access/run-connected! ledger bound request (ticket)))
                          (fn [action] (access/apply! ledger plan (ticket) :owner action)))
                       (checkpoint! store))
                     (finally (d/close! ledger)))))]
    (run-at "l1" (fn [run act]
                   (act :allow)
                   (check (str label " approved cold read") (= "Amal" (:ok (run))))))
    (run-at "l2" (fn [run _]
                   (check (str label " other location requires its own consent")
                          (= :forbidden (:error (run))))))
    (run-at "l1" (fn [run act]
                   (check (str label " reopens approval and observation without HTTP")
                          (and (= "Amal" (:ok (run))) (= (inc before) (count @calls))))
                   (act :revoke)))
    (run-at "l1" (fn [run act]
                   (check (str label " revocation survives reopen") (= :forbidden (:error (run))))
                   (act :review)
                   (act :once)
                   (check (str label " fresh approval reads again") (= "Amal" (:ok (run))))))
    (run-at "l1" (fn [run _]
                   (check (str label " one-use approval stays spent on reopen")
                          (and (= :forbidden (:error (run))) (= (+ before 2) (count @calls))))))))

(def left {:operation "contact.slot" :account "team"})
(def right {:operation "calendar.availability" :account "work"})
(def morning {:calendar "primary" :start "2026-01-01T09:00:00Z" :end "2026-01-01T10:00:00Z"})
(def afternoon (assoc morning :start "2026-01-01T13:00:00Z" :end "2026-01-01T14:00:00Z"))
(def windows {"am" morning "pm" afternoon})

(defn join-host [ledger]
  (let [slot {:provider "contacts" :effect :read :revision "1"
              :resource (v/one-of "c1" "c2") :result (v/one-of "am" "pm")
              :read {:id :contact/slot :revision 1
                     :request (fn [id] {:method :get :path (str "/contacts/" id)})
                     :project (fn [id body]
                                (let [row (get body "contact")]
                                  (when (and (= id (get row "id")) (= "l1" (get row "locationId")))
                                    (get row "slot"))))}}
        cal (availability/operation windows)]
    {:space "studio" :mode :personal :user "Sam" :app "schedule"
     :accounts {"team" (access/bind-account! (connected/session ledger :nogrant "l1" 1 120000) slot "c1")
                "work" (access/bind-account! (connected/session ledger :fake "desk" 1 120000) cal "am")}
     :catalog {"contact.slot" slot "calendar.availability" cal}}))

(defn decision! [ledger host template id action]
  (let [p (access/prepare host (assoc template :resource id))]
    (access/apply! ledger p (:expected (access/view (d/db ledger) p)) :owner action)))

(defn command-test! []
  (let [dir (str DIR "/commands")
        req {:operation "fixture.submit" :account "team" :resource "sample"}
        spec {:provider "fixture" :effect :write :revision "1" :resource (v/one-of "sample")
              :write {:revision 1 :intent "ticket-1" :idempotent? true
                      :request (fn [id] {:method :post :path "/v1/submit" :body {"ref" id}})
                      :confirm (fn [body key] (= key (get body "accepted")))}}
        make-host (fn [c]
                    {:space "studio" :user "Sam" :mode :personal :app "desk"
                     :catalog {"fixture.submit" spec}
                     :accounts {"team" (access/bind-account! (connected/session c :fake "desk" 1 60000)
                                                          spec "sample")}})
        open (fn [] (access/open-ledger (durable/open dir {:layout :ranges})))
        ticket (fn [c h] (:expected (access/view (d/db c) (access/prepare h req))))
        c (open) h (make-host c) p (access/prepare h req) key (access/intent-key p)]
    (try
      (check "commands cannot receive reusable approval"
             (= :forbidden (:error (decision! c h req "sample" :allow))))
      (decision! c h req "sample" :once)
      (let [t (ticket c h)
            other (assoc-in h [:catalog "fixture.submit" :write :request]
                    (fn [_] {:method :post :path "/v1/submit" :body {"ref" "changed"}}))]
        (check "changed command payload needs a new review"
               (= :stale-view (:error (effect/dispatch! c other req t))))
        (check "read entry point refuses writes before spending consent"
               (= :unsupported-contract (:error (access/run-connected! c h req t))))
        (check "lost acknowledgement leaves a durable unresolved intent"
               (and (= {:status :uncertain} (effect/dispatch! c h req t))
                    (= [key] @submitted)
                    (= :uncertain (effect/status (d/db c) key)))))
      (durable/checkpoint! (:store c))
      (finally (d/close! c)))
    (let [c2 (open) h2 (make-host c2)]
      (try
        (decision! c2 h2 req "sample" :review)
        (decision! c2 h2 req "sample" :once)
        (check "fresh consent cannot resend an uncertain intent after restart"
               (and (= :already-attempted (:error (effect/dispatch! c2 h2 req (ticket c2 h2))))
                    (= [key] @submitted)))
        (check "reconcile with provider evidence and reject contradictory outcomes"
               (and (= key (first @submitted))
                    (= {:status :confirmed} (effect/reconcile! c2 key :confirmed))
                    (= :decision-conflict (:error (effect/reconcile! c2 key :rejected)))))
        (let [h3 (assoc-in h2 [:catalog "fixture.submit" :write :intent] "ticket-2")]
          (decision! c2 h3 req "sample" :once)
          (check "a different reviewed command commits with its own idempotency key"
                 (and (= {:status :confirmed} (effect/dispatch! c2 h3 req (ticket c2 h3)))
                      (= 2 (count (set @submitted)))
                      (empty? (d/q '[:find ?e :where [?e :observation/key ?k]] (d/db c2))))))
        (finally (d/close! c2))))))

(command-test!)

(defn workspace-test! []
  (let [ledger (access/open-ledger)
        msg {:operation "message.preference" :account "inbox" :resource "m1"}
        file {:operation "file.kind" :account "drive" :resource "file"}
        mail-spec (workspace/message-label ["m1"] {"Label_A" "am" "Label_B" "pm"})
        file-spec (workspace/file-kind ["file"])
        cal (availability/operation windows)
        bind (fn [service spec resource]
               (access/bind-account! (connected/session ledger service "desk" 1 60000) spec resource))
        h {:space "studio" :user "Sam" :mode :personal :app "desk"
           :catalog {"message.preference" mail-spec "file.kind" file-spec "calendar.availability" cal}
           :accounts {"inbox" (bind :gmail mail-spec "m1")
                      "drive" (bind :google-drive file-spec "file")
                      "work" (bind :fake cal "am")}}
        q (relationship/plan h (dissoc msg :resource) ["m1"] right)]
    (try
      (doseq [request [msg file (assoc right :resource "am")]]
        (decision! ledger h request (:resource request) :allow))
      (let [p (access/prepare h file)
            ticket (:expected (access/view (d/db ledger) p))]
        (check "Drive file kind uses a separate metadata route"
               (= :file (:ok (access/run-connected! ledger h file ticket))))
        (check "Drive grant cannot call mail"
               (= :path-not-allowed (:error (api/read-scope :google-drive "/gmail/v1/users/me/messages/m1")))))
      (let [a (relationship/tick! ledger h q nil #{})
            b (relationship/tick! ledger h q a #{})]
        (check "mail labels choose a reviewed Calendar window without fetching a body"
               (and (= {"m1" ["am" :busy]} (:rows a) (:rows b)) (= 1 @mail-calls)))
        (check "changing a mail label mapping requires review"
               (= :review (:status (access/view (d/db ledger)
                             (access/prepare (assoc-in h [:catalog "message.preference"]
                                               (workspace/message-label ["m1"] {"Label_A" "pm" "Label_B" "am"})) msg)))))
        (let [n @calendar-calls]
          (broker/disconnect! (broker/keys!) "mail-key")
          (check "a disconnected input cannot select a downstream refresh"
                 (and (:error (relationship/tick! ledger h q b #{(assoc right :resource "am")}))
                      (= n @calendar-calls))))
        (broker/connect! (broker/keys!) "mail-key" "test-mail-credential")
        (let [h (assoc-in h [:accounts "inbox"] (bind :gmail mail-spec "m1"))]
          (decision! ledger h msg "m1" :allow)
          (reset! mail-labels ["Label_A" "Label_B"])
          (let [n @calendar-calls]
            (check "an ambiguous message cannot trigger downstream traffic"
                   (and (:error (relationship/tick! ledger h q b #{msg})) (= n @calendar-calls)
                        (= 2 @mail-calls)))))
        (check "unapproved metadata does not enter the observation ledger"
               (not (str/includes? (pr-str (d/q '[:find ?v :where [?e :observation/payload ?v]]
                                                (d/db ledger))) "private-header"))))
      (finally (d/close! ledger)))))

(workspace-test!)

(defn relationship-test! []
  (let [dir (str DIR "/relationships")
        s (durable/open dir) ledger (access/open-ledger s)
        host (join-host ledger)
        q (relationship/plan host left ["c1" "c2" "c1"] right)
        start @calendar-calls contacts (count @calls)
        expected {"c1" ["am" :busy] "c2" ["am" :busy]}
        am (assoc right :resource "am")
        run (fn [prev refresh] (relationship/tick! ledger host q prev refresh))]
    (try
      (check "pure plan bounds distinct reads"
             (and (= 2 (get-in q [:explain :left-reads])) (= start @calendar-calls)
                  (= contacts (count @calls))))
      (doseq [id ["c1" "c2"]] (decision! ledger host left id :allow))
      (decision! ledger host right "am" :once)
      (check "a reusable join cannot spend a one-shot calendar approval"
             (and (:error (run nil #{})) (= start @calendar-calls)
                  (= :once (:status (access/view (d/db ledger) (access/prepare host am))))))
      (decision! ledger host right "am" :revoke)
      (decision! ledger host right "am" :review)
      (decision! ledger host right "am" :allow)
      (let [changed (assoc-in host [:catalog "calendar.availability"]
                              (availability/operation (assoc windows "am" afternoon)))]
        (check "reusing a label with another window requires review"
               (= :review (:status (access/view (d/db ledger) (access/prepare changed am))))))
      (let [first-tick (run nil #{}) warm (run first-tick #{})]
        (check "warm tick validates three receipts without a new ledger transaction"
               (and (= 3 (:continued warm)) (= (:basis first-tick) (:basis warm))
                    (< (:at warm) (:valid-until warm))))
        (check "two distinct contacts share a single authorized calendar lookup"
               (and (= expected (:rows first-tick)) (= 2 (count (:delta first-tick)))
                    (= expected (:rows warm)) (= 0 (:visited warm))
                    (= (inc start) @calendar-calls) (= (+ contacts 2) (count @calls))))
        (reset! calendar-state :free)
        (let [changed (run warm #{am})]
          (check "one targeted refresh changes both edges without contact HTTP"
                 (and (= {"c1" ["am" :free] "c2" ["am" :free]} (:rows changed))
                      (= 2 (:continued changed)) (= 4 (count (:delta changed))) (= (+ 2 start) @calendar-calls)
                      (= (+ contacts 2) (count @calls))))
          (reset! calendar-state :error)
          (check "calendar partial error releases no rows"
                 (= {:error :relationship-unavailable} (run changed #{am})))
          (check "failed refresh cannot fall back to a prior free answer"
                 (and (= {:error :relationship-unavailable} (run changed #{}))
                      (= (+ start 4) @calendar-calls)))
          (reset! calendar-state :free)
          (reset! preferred "pm")
          (decision! ledger host right "pm" :allow)
          (let [moved (run changed #{(assoc left :resource "c1")})]
            (check "reassignment reads the new target and changes one edge"
                   (and (= {"c1" ["pm" :free] "c2" ["am" :free]} (:rows moved))
                        (= 1 (:visited moved)) (= 2 (count (:delta moved)))))
            (let [follower (d/connect-with (durable/open (str DIR "/follower")) log/schema)
                  source (d/connect-with (durable/open (str DIR "/publisher") {:layout :paged-ranges}) log/schema)
                  stream "calendar.1"
                  token (log/handoff! source stream 0 nil "host")]
              (try
                (doseq [[n prev tick] [[1 nil first-tick] [2 first-tick warm]
                                       [3 warm changed] [4 changed moved]]]
                  (let [patch (relationship/patch stream n prev tick)]
                    (check "committed publisher derives the exact patch from its stored predecessor"
                           (and (= n (replica/publish! source stream n token tick))
                                (= [patch] (:patches (replica/committed-page! source stream (dec n) 1)))))
                    (replica/commit! follower stream patch)
                    (check "ordered replica matches host projection"
                           (= (:state tick) (:state (replica/recover follower stream n))))))
                (check "authority changes require a fresh replica stream"
                       (try (relationship/patch stream 5 moved (assoc moved :partition [:other]))
                            false (catch e true)))
                (durable/checkpoint! (:store source))
                (d/close! source)
                (let [reopened (d/connect-with (durable/open (str DIR "/publisher")) log/schema)
                      next (log/handoff! reopened stream 4 token "next")]
                  (try
                    (check "lost reply can be retried after source handoff"
                           (= 4 (replica/publish! reopened stream 4 next moved)))
                    (doseq [bad [(assoc moved :partition [:other]) first-tick {:error :unavailable}]]
                      (check "reject partition change, older ledger or failed tick"
                             (try (replica/publish! reopened stream 5 next bad) false (catch e true))))
                    (check "plain patch cannot bypass the publisher binding"
                           (try (replica/commit! reopened stream (relationship/patch stream 5 moved moved) next)
                                false (catch e true)))
                    (check "handoff preserves the actual predecessor"
                           (and (= 5 (replica/publish! reopened stream 5 next moved))
                                (= [(relationship/patch stream 5 moved moved)]
                                   (:patches (replica/committed-page! reopened stream 4 1)))))
                    (finally (d/close! reopened))))
                (finally (d/close! source) (d/close! follower))))
            (durable/checkpoint! s)
            (d/close! ledger)
            (let [db2 (access/open-ledger (durable/open dir)) h (join-host db2)
                  counts [@calendar-calls (count @calls)]]
              (try
                (let [rebuilt (relationship/tick! db2 h q nil #{})
                      old (d/as-of (d/db db2) (:basis first-tick))]
                  (check "rebuild after checkpoint agrees with pure replay, no HTTP"
                         (and (= (:rows moved) (:rows rebuilt))
                              (= (:rows moved) (relationship/replay (d/db db2) (:proof rebuilt) (:at rebuilt)))
                              (= counts [@calendar-calls (count @calls)])))
                  (check "Datom computed relation explains earlier result"
                         (= #{["c1" "am" :busy] ["c2" "am" :busy]}
                            (set (relation/eval-relation old :~connector/dependent-read
                                   [(:proof first-tick) (:at first-tick)] {}))))
                  (check "Datalog pushes a bound contact through the relation"
                         (= #{["am" :busy]}
                            (set (d/q '[:find ?slot ?answer :in $ ?proof ?at ?contact
                                       :where [(:~connector/dependent-read ?proof ?at)
                                               [?contact ?slot ?answer]]]
                                      old (:proof first-tick) (:at first-tick) "c1"))))
                  (check "expired evidence yields no edges"
                         (= {} (relationship/replay old (:proof first-tick) (+ 120001 (:at first-tick)))))
                  (decision! db2 h right "pm" :revoke)
                  (check "revoking one input blocks release of the whole cached join"
                         (and (= {:error :relationship-unavailable} (relationship/tick! db2 h q rebuilt #{}))
                              (= counts [@calendar-calls (count @calls)])))
                  (let [smaller (relationship/plan h left ["c2"] right)
                        one (relationship/tick! db2 h smaller rebuilt #{})
                        project (get-in h [:catalog "calendar.availability" :read :project])
                        during (assoc-in h [:catalog "calendar.availability" :read :project]
                                 (fn [id body]
                                   (decision! db2 h left "c2" :revoke)
                                   (project id body)))]
                    (check "dropping a root retracts only its row and skips its denied target"
                           (and (= {"c2" ["am" :free]} (:rows one))
                                (= [-1] (mapv first (:delta one)))))
                    (check "left revocation during right refresh blocks the combined release"
                           (and (= {:error :relationship-unavailable}
                                   (relationship/tick! db2 during smaller one #{am}))
                                (= :revoked (:status (access/current (d/db db2)
                                                (access/prepare h (assoc left :resource "c2")))))))))
                (finally (d/close! db2)))))))
      (finally (reset! calendar-state :busy) (reset! preferred "am")))))

;; An app submits a named operation. The trusted host chooses the connection,
;; endpoint and permitted fields. The fixture exercises both authorization layers.
(let [me (first (filter #(str/starts-with? % "realm:") (:ids (api/whoami))))
      keys (broker/keys!)
      grant (broker/grant! keys me "nogrant" ["get"])
      scope (fn [] (:scope (api/read-scope :nogrant "/contacts/c1")))
      original (scope)
      ledger (access/open-ledger (durable/open (str DIR "/approved")))
      session (connected/session ledger :nogrant "l1" 1 60000)
      request {:operation "contact.name" :account "team" :resource "c1"}
      spec {:provider "contacts" :effect :read :revision "1"
            :resource (v/one-of "c1" "c2") :result (v/one-of "Amal" "Noor")
            :read {:id :contact/name :revision 1
                   :request (fn [id] {:method :get :path (str "/contacts/" id)})
                   :project (fn [id body]
                              (let [row (get body "contact")]
                                (when (and (= id (get row "id")) (= "l1" (get row "locationId")))
                                  (get row "name"))))}}
      host {:space "studio" :mode :personal :user "Sam" :app "example"
            :accounts {"team" (access/bind-account! session spec (:resource request))}
            :catalog {"contact.name" spec}}
      plan (access/prepare host request)
      ticket (fn [] (:expected (access/view (d/db ledger) plan)))
      act (fn [action] (access/apply! ledger plan (ticket) :owner action))
      run (fn [] (access/run-connected! ledger host request (ticket)))
      before (count @calls)]
  (try
    (check "broker permission alone cannot spend app consent"
           (and (= :forbidden (:error (run))) (= before (count @calls))))
    (check "a caller cannot smuggle a URL into an approved operation"
           (= :invalid-request (:error (access/run-connected! ledger host
                                          (assoc request :path "/v1/echo") (ticket)))))
    (act :once)
    (let [once (ticket)]
      (check "one use releases only the projected name"
             (= {:ok "Amal" :revision 2} (run)))
      (check "spent ticket rejects replay"
             (and (= :stale-view (:error (access/run-connected! ledger host request once)))
                  (= :forbidden (:error (run))) (= (inc before) (count @calls)))))
    (act :review)
    (act :allow)
    (check "new approval starts cold and repeated authorized reads reuse the result"
           (and (= "Amal" (:ok (run))) (= "Amal" (:ok (run))) (= (+ before 2) (count @calls))))
    (act :revoke)
    (act :review)
    (act :allow)
    (let [during (assoc-in host [:catalog "contact.name" :read :project]
                           (fn [_ _] (act :revoke) "Amal"))
          saved (fn [] (count (d/q '[:find ?e :where [?e :observation/key ?k]] (d/db ledger))))
          n (saved)]
      (check "revoking while projecting prevents publication and release"
             (and (= :read-unavailable (:error (access/run-connected! ledger during request (ticket))))
                  (= n (saved)) (= :forbidden (:error (run))))))
    (act :review)
    (act :allow)
    (check "a new approval cannot consume the revoked projection"
           (and (= "Amal" (:ok (run))) (= (+ before 4) (count @calls))))
    (check-reopen! "store-ec" ec-store/open ec-store/checkpoint! host request)
    (check-reopen! "store-durable" durable/open durable/checkpoint! host request)
    (broker/revoke! (:id grant))
    (check "revoking a broker grant blocks an already cached result"
           (= :read-unavailable (:error (run))))
    (broker/grant! keys me "nogrant" ["get"])
    (check "reissuing the same grant cannot reuse the old binding"
           (and (string? original) (string? (scope)) (not= original (scope))
                (= :read-unavailable (:error (run))) (= (+ before 8) (count @calls))))
    (act :revoke)
    (relationship-test!)
    (check "application revocation also blocks execution" (= :forbidden (:error (run))))
    (finally (broker/revoke! (:id grant)) (d/close! ledger))))

;; ── realm capabilities: no :net, no raw sockets ──────────────────────

(let [denied (fn [thunk] (let [r (try (ec.realm/run-isolated {:caps {:net false :cmd false}} thunk)
                                      (catch e (ex-message e)))]
                           (str/includes? (str r) "capability-denied")))]
  (check "a tenant without :net cannot open a Unix socket" (denied (fn [] (ec.unix/connect SOCK))))
  (check "a tenant without :net cannot open TCP" (denied (fn [] (ec.tcp/connect "127.0.0.1" TCP))))
  (check "a tenant without :cmd cannot spawn a pty" (denied (fn [] (ec.pty/spawn "/bin/sh" []))))
  (check "that tenant still reaches APIs through gateway.client"
         (= 200 (:status (ec.realm/run-isolated {:caps {:net false :cmd false} :env {"ENCHANT_API_SOCK" SOCK}}
                                                (fn [] (api/get :fake "/v1/echo")))))))

;; ── live policy reload ───────────────────────────────────────────────

(ec.system.process/sleep 1100)
(ec.io.files/write POLICY (pr-str (policy {"fake2" {:upstream (str "http://127.0.0.1:" UP) :paths ["/v1/"]
                                              :pool ["fake-key"] :auth {:header "x-api-key"}}})))
(check "a route added to the policy file serves without a restart"
       (= 200 (:status (http "GET" "/fake2/v1/echo"))))

;; ── audit ────────────────────────────────────────────────────────────

(ec.system.process/sleep 300)
(let [audit (str (ec.io.files/read (str DIR "/audit.jsonl")))]
  (check "audit records decisions" (str/includes? audit "\"verdict\":\"allow\""))
  (check "audit never holds the secret or a query string"
         (and (not (str/includes? audit SECRET)) (not (str/includes? audit "x=1")))))

(broker/stop!)
(reset! up-running false)
(ec.system.process/sleep 400)
(ec.io.files/rm-rf DIR)
(let [failed (remove second @results)]
  (println (str "=== ec api broker: " (- (count @results) (count failed)) " passed, " (count failed) " failed ==="))
  (when (seq failed) (throw (ex-info (str "ec-api-broker-test failed with " (count failed) " failures") {}))))
:ok
