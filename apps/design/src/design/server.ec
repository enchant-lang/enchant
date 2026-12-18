(ns design.server
  "Native Enchant server for Enchant Design.

   Serves the browser WASM bundle (`apps/design/dist/`) and provides zero-setup
   Sign in with ChatGPT (`dynamic_agent_client` PKCE) + live `/v1/models`
   discovery backed by `credential.flow`, `credential.pending`,
   `credential.store` (AES-256-GCM), `gateway.enrollment.chatgpt`, and
   `gen.chatgpt`."
  (:require [clojure.string :as str]
            [credential.pending :as pending]
            [credential.store :as store]
            [gateway :as broker]
            [gateway.enrollment.chatgpt :as enroll]
            [gen.chatgpt :as chatgpt]
            [design :as engine]
            [design.ledger :as ledger]
            [design.ux :as ux]
            [scenario]
            [scenario.certificate]
            [design.agents :as agents]
            [design.loops :as loops]
            [design.verify :as ds]))

(def ^:private DIST-DIR "apps/design/dist")
(def ^:private PENDING (pending/mem-pending :design.chatgpt.oauth))
(def ^:private RETURN-ORIGINS (ec.system/ephemeral-atom {}))
(def ^:private LIVE-LOOP-EVENTS (ec.system/ephemeral-atom []))
(def ^:private APP-NAME "Enchant Design")

(defn- telemetry-base-url []
  (let [u (ec.sys/env "DESIGN_TELEMETRY_URL")]
    (if (and (string? u) (not (str/blank? u)))
      (str/replace u #"/+$" "")
      "http://127.0.0.1:4143")))

(defn- push-telemetry!
  "Record telemetry locally for live progress and forward asynchronously to the
   Enchant Design Telemetry Service (non-blocking, zero latency penalty)."
  [ev]
  (let [ev2 (assoc ev :ts_ms (or (:ts_ms ev) (ec.core.time/system-time :millisecond)))]
    (swap! LIVE-LOOP-EVENTS (fn [v]
                              (let [v2 (conj (vec (or v [])) ev2)]
                                (if (> (count v2) 80) (subvec v2 (- (count v2) 80)) v2))))
    (when-not (= "1" (ec.sys/env "DESIGN_TELEMETRY_OFF"))
      (let [url (str (telemetry-base-url) "/api/telemetry/event")
            payload (ec.data.json/encode ev2)]
        (ec.system.process/spawn
          (fn []
            (try
              (ec.http/request {:method "POST"
                                :url url
                                :headers {"content-type" "application/json"}
                                :body payload
                                :timeout-ms 1200})
              (catch _ nil))))))))

(defn- mime-for [path]
  (cond
    (str/ends-with? path ".html") "text/html; charset=utf-8"
    (str/ends-with? path ".css")  "text/css; charset=utf-8"
    (str/ends-with? path ".js")   "text/javascript; charset=utf-8"
    (str/ends-with? path ".wasm") "application/wasm"
    (str/ends-with? path ".mp4")  "video/mp4"
    (str/ends-with? path ".ec")   "text/plain; charset=utf-8"
    :else "application/octet-stream"))

(defn- json-resp [status m]
  {:status status
   :headers {"content-type" "application/json; charset=utf-8"}
   :resp-body (ec.data.json/encode m)})

(defn- redirect-resp [url]
  {:status 302
   :headers {"location" url}
   :resp-body ""})

(defn- connection-handle [ks]
  (let [st (broker/credential-store ks)
        grant (try (store/-get st :connection "chatgpt") (catch _ nil))
        client (try (or (store/-get st :connection-client "chatgpt")
                        (enroll/registered ks))
                    (catch _ nil))]
    (when (and grant client)
      {:store st :service :connection :account-id "chatgpt"
       :client client :expected-id (:connection-id grant)})))

(defn- extract-query-string [raw]
  (let [s (str/trim (str (or raw "")))
        idx (str/index-of s "?")]
    (if idx
      (let [q (subs s (+ idx 1))
            hash-idx (str/index-of q "#")]
        (if hash-idx (subs q 0 hash-idx) q))
      s)))

(defn- extract-origin-host [origin]
  (let [sep (str/index-of origin "://")]
    (when sep
      (let [after (subs origin (+ sep 3))
            slash (str/index-of after "/")
            auth (if slash (subs after 0 slash) after)]
        (when-not (or (str/includes? auth "@") (str/blank? auth))
          (if (str/starts-with? auth "[")
            (when-let [rb (str/index-of auth "]")]
              (str/lower-case (subs auth 0 (+ rb 1))))
            (let [colon (str/last-index-of auth ":")]
              (str/lower-case (if colon (subs auth 0 colon) auth)))))))))

(defn allowed-return-origin?
  "Strict allowlist for OAuth return origins: loopback (`127.0.0.1`, `localhost`,
   `[::1]`), configured `TAILNET_HOST`, or Tailscale `*.ts.net` hosts only.
   Rejects arbitrary external hosts to prevent open redirects."
  [origin & [tailnet-host]]
  (let [s (str/trim (str (or origin "")))
        extra-host (let [h (or tailnet-host (ec.sys/env "TAILNET_HOST"))]
                     (when (and (string? h) (not (str/blank? h))) (str/lower-case (str/trim h))))]
    (when (and (or (str/starts-with? s "http://") (str/starts-with? s "https://"))
               (not (str/includes? s " "))
               (not (str/includes? s "\r"))
               (not (str/includes? s "\n"))
               (not (str/includes? s "?"))
               (not (str/includes? s "#"))
               (not (str/includes? s "\\")))
      (let [clean (str/replace s #"/+$" "")
            host (extract-origin-host clean)]
        (when (and host
                   (or (= host "127.0.0.1")
                       (= host "localhost")
                       (= host "[::1]")
                       (and extra-host (= host extra-host))
                       (str/ends-with? host ".ts.net")))
          clean)))))

(defn- valid-return-origin [origin]
  (allowed-return-origin? origin))

(defn- remember-return-origin! [state origin]
  (when-let [o (valid-return-origin origin)]
    (swap! RETURN-ORIGINS
           (fn [m0]
             (let [m (or m0 {})
                   m (if (> (count m) 64) {} m)]
               (assoc m state o))))))

(defn- take-return-origin! [state]
  (let [hit (get (or @RETURN-ORIGINS {}) state)]
    (when hit (swap! RETURN-ORIGINS (fn [m] (dissoc (or m {}) state))))
    hit))

(defn safe-dist-path
  "Resolve a request path strictly inside `dist-dir`, rejecting `..`,
   percent-encoded traversal, backslashes, and null bytes."
  [dist-dir raw-path]
  (let [decoded (try (ec.http/url-decode (str (or raw-path "/"))) (catch _ nil))]
    (when (and (string? decoded)
               (not (str/includes? decoded "\u0000"))
               (not (str/includes? decoded "\\")))
      (let [rel (if (or (= decoded "/") (= decoded ""))
                  "index.html"
                  (if (str/starts-with? decoded "/") (subs decoded 1) decoded))
            segs (str/split rel #"/")]
        (when (and (not (str/starts-with? rel "/"))
                   (every? (fn [seg] (and (not= seg "..") (not= seg ".") (not (str/includes? seg "..")))) segs))
          (str dist-dir "/" rel))))))

(defn- request-origin [conn]
  (let [hs (or (:headers conn) {})
        host (or (get hs "x-forwarded-host") (get hs "host"))
        proto (or (get hs "x-forwarded-proto")
                  (when (and host (str/includes? (str host) ".ts.net")) "https")
                  "http")]
    (when (and (string? host) (not (str/blank? host)))
      (valid-return-origin (str proto "://" host)))))

(defn- loopback-redirect [port]
  (str "http://127.0.0.1:" port "/oauth/chatgpt/callback"))

(defn- return-url [origin flag]
  (if (and (string? origin) (not= "" origin))
    (str origin "/?auth=" flag)
    (str "/?auth=" flag)))

(defn handler [port]
  (let [ks (broker/keys!)
        swarm (agents/start-coordinator!)
        redirect-uri (loopback-redirect port)]
    (fn [conn]
      (let [path (or (:path conn) "/")
            method (str/upper-case (or (:method conn) "GET"))]
        (cond
          (= path "/api/auth/status")
          (let [st (broker/credential-store ks)
                g (try (store/-get st :connection "chatgpt") (catch _ nil))
                c (enroll/registered ks)]
            (json-resp 200 {:connected (boolean (and g (seq (:access g))))
                            :label (or (:label g) (when g "ChatGPT"))
                            :client_id (:client-id c)
                            :dynamic (nil? c)
                            :redirect redirect-uri}))

          (and (= method "POST") (= path "/api/auth/begin"))
          (let [body (try (ec.data.json/decode (str (:body conn))) (catch _ {}))
                ret-origin (or (valid-return-origin (get body "return_origin"))
                               (request-origin conn))
                client (enroll/ensure-client! ks APP-NAME)
                cfg (enroll/configuration client {:redirect redirect-uri :firm "local" :principal "design"})
                begun (chatgpt/begin-web cfg PENDING)]
            (if (:ok begun)
              (do
                (remember-return-origin! (get-in begun [:ok :state]) ret-origin)
                (json-resp 200 {:ok true
                                :url (get-in begun [:ok :url])
                                :redirect redirect-uri
                                :return_origin ret-origin
                                :dynamic (boolean (:dynamic? client))}))
              (json-resp 400 {:error (pr-str (:error begun))})))

          (and (= method "POST") (= path "/api/auth/complete"))
          (let [body (try (ec.data.json/decode (str (:body conn))) (catch _ {}))
                raw (or (get body "callback_url") (get body "query") "")
                qs (extract-query-string raw)
                client (enroll/ensure-client! ks APP-NAME)
                cfg (enroll/configuration client {:redirect redirect-uri :firm "local" :principal "design"})
                res (chatgpt/finish-web! cfg qs PENDING)]
            (cond
              (and (:ok res) (enroll/complete! ks client res))
              (let [saved (try (store/-get (broker/credential-store ks) :connection "chatgpt") (catch _ nil))]
                (json-resp 200 {:ok true :label (or (:label saved) "ChatGPT")}))

              (= :declined (:error res))
              (json-resp 400 {:error "Sign-in was cancelled on ChatGPT."})

              :else
              (json-resp 400 {:error (str "Could not complete sign-in (" (name (or (:error res) :failed)) "). Make sure you pasted the full redirect URL.")})))

          (and (= method "POST") (= path "/api/auth/disconnect"))
          (do (broker/disconnect! ks "chatgpt")
              (json-resp 200 {:ok true}))

          (= path "/oauth/chatgpt/start")
          (let [q (or (:query conn) {})
                ret-origin (or (valid-return-origin (get q "return_to"))
                               (request-origin conn))
                client (enroll/ensure-client! ks APP-NAME)
                cfg (enroll/configuration client {:redirect redirect-uri :firm "local" :principal "design"})
                begun (chatgpt/begin-web cfg PENDING)]
            (if (:ok begun)
              (do
                (remember-return-origin! (get-in begun [:ok :state]) ret-origin)
                (redirect-resp (get-in begun [:ok :url])))
              (redirect-resp (return-url ret-origin "error"))))

          (= path "/oauth/chatgpt/callback")
          (let [q (or (:query conn) {})
                st-key (get q "state")
                ret-origin (when st-key (take-return-origin! st-key))
                client (enroll/ensure-client! ks APP-NAME)
                cfg (enroll/configuration client {:redirect redirect-uri :firm "local" :principal "design"})
                qs (or (:query-string conn) "")
                res (chatgpt/finish-web! cfg qs PENDING)]
            (cond
              (and (:ok res) (enroll/complete! ks client res))
              (redirect-resp (return-url ret-origin "connected"))

              (= :declined (:error res))
              (redirect-resp (return-url ret-origin "declined"))

              :else
              (redirect-resp (return-url ret-origin "error"))))

          (= path "/api/models")
          (if-let [handle (connection-handle ks)]
            (let [r (chatgpt/list-models (chatgpt/from-connection handle))]
              (if (:ok r)
                (json-resp 200 {:ok true
                                :source "live"
                                :models (mapv (fn [m] {:id (:id m) :label (or (:label m) (:id m))}) (:ok r))})
                (json-resp 502 {:error (pr-str (:error r))})))
            (json-resp 401 {:error "Sign in with ChatGPT first"}))

          (and (= method "POST") (= path "/api/generate"))
          (if-let [handle (connection-handle ks)]
            (let [body (try (ec.data.json/decode (str (:body conn))) (catch _ {}))
                  model (or (get body "model") chatgpt/DEFAULT-MODEL)
                  instructions (or (get body "instructions") "")
                  prompt (or (get body "prompt") "")
                  prov (chatgpt/from-connection handle {:model model})
                  reply (chatgpt/chat prov [{:role "system" :content instructions}
                                            {:role "user" :content prompt}])]
              (if (:ok reply)
                (json-resp 200 {:text (:ok reply) :response_id (:response-id reply) :usage (:usage reply)})
                (json-resp 502 {:error (pr-str (:error reply))})))
            (json-resp 401 {:error "Sign in with ChatGPT first"}))

          ;; ── Supervised Parallel Agent Swarm (ec.system.concurrent + gen.harness) ──
          (and (= method "GET") (= path "/api/agents"))
          (json-resp 200 (agents/list-runs swarm))

          (and (= method "POST") (= path "/api/agents/spawn"))
          (let [body (try (ec.data.json/decode (str (:body conn))) (catch _ {}))
                handle (connection-handle ks)
                raw-target (get body "target")
                target (when (map? raw-target)
                         {:path (get raw-target "path")
                          :node-id (get raw-target "node_id")
                          :span [(or (get raw-target "span_start") 0) (or (get raw-target "span_end") 0)]
                          :line (or (get raw-target "line") 1)
                          :col (or (get raw-target "col") 1)
                          :tag (or (get raw-target "tag") "element")
                          :snippet (or (get raw-target "snippet") "")})
                res (agents/spawn-swarm! swarm handle
                      {:preset (or (get body "preset") "variants")
                       :prompt (or (get body "prompt") "Build an interactive interface")
                       :current-code (get body "current_code")
                       :model (or (get body "model") chatgpt/DEFAULT-MODEL)
                       :base-rev (or (get body "base_rev") 1)
                       :target target})]
            (json-resp 202 res))

          (and (= method "POST") (= path "/api/agents/steer"))
          (let [body (try (ec.data.json/decode (str (:body conn))) (catch _ {}))
                id (get body "id")
                note (str/trim (str (or (get body "note") "")))
                handle (connection-handle ks)]
            (if (or (str/blank? (str id)) (str/blank? note))
              (json-resp 400 {:error "Provide both agent id and steering note"})
              (let [r (agents/steer-run! swarm handle id note)]
                (json-resp (if (:ok r) 200 404) r))))

          (and (= method "POST") (= path "/api/agents/cancel"))
          (let [body (try (ec.data.json/decode (str (:body conn))) (catch _ {}))
                id (get body "id")
                r (agents/cancel-run! swarm id)]
            (if (= r :cancelled)
              (json-resp 200 {:ok true :id id :status "cancelled"})
              (json-resp 404 {:error "Agent run not found"})))

          (and (= method "POST") (= path "/api/agents/merge"))
          (let [body (try (ec.data.json/decode (str (:body conn))) (catch _ {}))
                id (get body "id")
                rev (get body "current_rev")
                r (agents/merge-run! swarm id rev)]
            (json-resp (if (:ok r) 200 400) r))

          (and (= method "POST") (= path "/api/agents/clear"))
          (do (agents/clear-runs! swarm)
              (json-resp 200 {:ok true}))

          ;; ── Native Server Scenario Verification & Certificate ──
          (and (= method "POST") (= path "/api/scenario/run"))
          (let [body (try (ec.data.json/decode (str (:body conn))) (catch _ {}))
                code (or (get body "code") "")
                comp-r (engine/compile-ui-source code nil)]
            (if (:error comp-r)
              (json-resp 400 {:error (:error comp-r)})
              (let [comp (:ok comp-r)
                    ver (ds/run-verification comp)
                    cert-html (ds/render-certificate ver)]
                (json-resp 200 {:ok (:ok ver)
                                :name (:name ver)
                                :verdict (name (:verdict ver))
                                :proven (:proven-count ver)
                                :refuted (:refuted-count ver)
                                :step_count (:step-count ver)
                                :steps (:steps ver)
                                :certificate_html cert-html}))))

          ;; ── Datom `deftx` Provenance Ledger & M25 `datom.inspect` ──
          (and (= method "GET") (= path "/api/ledger"))
          (json-resp 200 (or (agents/ledger-summary swarm) {:basis_t 0 :runs [] :ux_audits [] :loops [] :tx_fns []}))

          ;; ── Declarative `.ec.org` Loop Templates (apps/design/templates/*.ec.org) ──
          (and (= method "GET") (= path "/api/loops/playbook"))
          (let [pb (loops/load-playbook)]
            (json-resp 200 {:ok true
                            :lifecycle (:lifecycle pb)
                            :globals (:globals pb)
                            :loops (mapv loops/public-template-view (:templates pb))}))

          (and (= method "GET") (= path "/api/loops/live"))
          (json-resp 200 {:ok true
                          :telemetry_url (telemetry-base-url)
                          :events (vec (take-last 20 (or @LIVE-LOOP-EVENTS [])))})

          (and (= method "POST") (= path "/api/craft/event"))
          (let [body (try (ec.data.json/decode (str (:body conn))) (catch _ {}))
                kind (str (or (get body "kind") "taste.saved"))
                lconn (agents/ledger-conn swarm)]
            (try
              (cond
                (= kind "taste.saved")
                (ledger/record-taste! lconn {:id (get body "id")
                                             :kind (or (get body "taste_kind") "prefer")
                                             :rule (or (get body "rule") "")
                                             :tag  (or (get body "tag") "element")})
                (= kind "span.locked")
                (ledger/record-lock! lconn {:id (get body "id")
                                            :tag (or (get body "tag") "element")
                                            :line (or (get body "line") 1)
                                            :snippet (or (get body "snippet") "")}))
              (catch _ nil))
            (push-telemetry! (assoc body :kind kind))
            (json-resp 200 {:ok true :kind kind}))

          (and (= method "POST") (= path "/api/loops/run"))
          (let [body (try (ec.data.json/decode (str (:body conn))) (catch _ {}))
                loop-id (or (get body "loop_id") "inner-repair")
                code (or (get body "code") "")
                prompt (get body "prompt")
                note (let [n (str/trim (str (or (get body "note") "")))]
                       (when-not (str/blank? n) n))
                step-n (when-let [sn (get body "step_n")] (try (int sn) (catch _ nil)))
                raw-target (get body "target")
                target (when (map? raw-target)
                         {:path (get raw-target "path")
                          :node-id (get raw-target "node_id")
                          :span [(or (get raw-target "span_start") 0) (or (get raw-target "span_end") 0)]
                          :line (or (get raw-target "line") 1)
                          :col (or (get raw-target "col") 1)
                          :tag (or (get raw-target "tag") "element")
                          :snippet (or (get raw-target "snippet") "")})
                contracts (vec (or (get body "contracts") []))
                dials (when (map? (get body "dials")) (get body "dials"))
                taste-rules (vec (or (get body "taste_rules") []))
                locked-spans (vec (or (get body "locked_spans") []))
                waivers (vec (or (get body "waivers") []))
                model (or (get body "model") chatgpt/DEFAULT-MODEL)
                allow-br (if (contains? body "allow_browser") (boolean (get body "allow_browser")) false)
                offline? (or (boolean (get body "offline"))
                             (= "1" (ec.sys/env "DESIGN_LOOPS_OFFLINE")))
                handle (when-not offline? (connection-handle ks))
                res (loops/run-loop! loop-id
                      {:source code
                       :prompt prompt
                       :note note
                       :step-n step-n
                       :target target
                       :contracts contracts
                       :dials dials
                       :taste-rules taste-rules
                       :locked-spans locked-spans
                       :waivers waivers
                       :handle handle
                       :model model
                       :allow-browser? allow-br
                       :on-telemetry push-telemetry!
                       :ledger-conn (agents/ledger-conn swarm)})]
            (json-resp (if (:ok res) 200 400) (loops/public-loop-response res)))

          (and (= method "POST") (= path "/api/loops/approve"))
          (let [body (try (ec.data.json/decode (str (:body conn))) (catch _ {}))
                lid (str (or (get body "id") ""))
                reason (str/trim (str (or (get body "override_reason") "")))]
            (if (str/blank? lid)
              (json-resp 400 {:ok false :error "Missing loop id"})
              (try
                (ledger/approve-loop! (agents/ledger-conn swarm) lid reason)
                (push-telemetry! {:kind "loop.approve" :run_id lid :override_reason reason})
                (json-resp 200 {:ok true :id lid :org_state "PROMOTED" :override_reason reason})
                (catch ex
                  (json-resp 409 {:ok false :id lid :error (str ex)})))))

          ;; ── Quantitative Page / Journey / Whole-App UX Evaluator ──
          (and (= method "POST") (= path "/api/ux/evaluate"))
          (let [body (try (ec.data.json/decode (str (:body conn))) (catch _ {}))
                code (or (get body "code") "")
                scope-s (or (get body "scope") "journey")
                comp-r (engine/compile-ui-source code nil)]
            (if (:error comp-r)
              (json-resp 400 {:error (:error comp-r)})
              (let [comp (:ok comp-r)
                    report (case scope-s
                             "page" (ux/evaluate-page-ux comp)
                             "app"  (ux/evaluate-app-ux {:compiled comp})
                             (:journey-ux (ux/evaluate-journey-ux comp)))
                    scope-kw (case scope-s "page" :page "app" :app :journey)]
                (when-let [lconn (agents/ledger-conn swarm)]
                  (try
                    (ledger/record-ux-audit! lconn {:scope scope-kw
                                                    :name (:title comp)
                                                    :score (:overall report)
                                                    :grade (:grade report)
                                                    :pass? (:pass? report)})
                    (catch _ nil)))
                (json-resp 200 {:ok true
                                :scope scope-s
                                :score (:overall report)
                                :grade (:grade report)
                                :pass (:pass? report)
                                :diagnostics (:diagnostics report)}))))

          :else
          (let [full (safe-dist-path DIST-DIR path)]
            (if (and full (ec.io.files/file? full))
              {:status 200
               :headers {"content-type" (mime-for full)}
               :resp-body (ec.io.files/read full)}
              {:status 404 :headers {"content-type" "text/plain"} :resp-body "Not found"})))))))

(defn start!
  ([]
   (let [host (or (ec.sys/env "HOST") "127.0.0.1")
         tailnet-host (ec.sys/env "TAILNET_HOST")
         port (let [p (ec.sys/env "PORT")] (if (and p (not= "" p)) (int (read-string p)) 4141))]
     (start! host port tailnet-host)))
  ([host port tailnet-host]
   (when-not (ec.io.files/file? (str DIST-DIR "/index.html"))
     (println "[design] dist/ missing — building static browser WASM bundle first...")
     (require '[design.build :as builder])
     ((resolve 'design.build/build!) DIST-DIR))
   (let [h (handler port)
         srv (ec.http/serve! host port h)
         extra (when (and (string? tailnet-host) (not (str/blank? tailnet-host)) (not= tailnet-host host))
                 (ec.http/serve! tailnet-host port h))]
     (println (str "[design] Listening at http://" host ":" (:port srv)))
     (when extra
       (println (str "[design] Also listening on tailnet http://" tailnet-host ":" (:port extra))))
     (println (str "[design] Zero-setup ChatGPT OAuth loopback callback: " (loopback-redirect (:port srv))))
     srv)))

(when (= (ec.sys/env "DESIGN_SERVER_NO_AUTORUN") nil)
  (start!)
  (loop [] (ec.system.process/sleep 60000) (recur)))
