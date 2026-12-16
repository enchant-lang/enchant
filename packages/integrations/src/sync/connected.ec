(ns integrations.sync.connected
  "Broker-backed connector reads. Provider code owns result validation.
   Only projected, scoped observations cross the Datom persistence boundary."
  (:require [gateway.client :as api] [datom :as d] [datom.store :as ds] [datom.conn :as writer]
            [integrations.sync.observation :as obs] [integrations.providers.google.drive :as drive] [clojure.string :as str]))

;; Bound the number of concurrent provider calls without keeping a lock for
;; every account ever seen. Collisions serialize unrelated reads. No results
;; or authority are shared. A second handle for a lane waits and rechecks.
(def ^:private lanes (mapv (fn [_] (ec.system.process/lock)) (range 16)))

(defn- lane [service location]
  (let [digest (ec.io.crypto/sha256 (ec.data.bytes/term-encode [service location]))]
    (nth lanes (mod (ec.data.bytes/at digest 0) (count lanes)))))

(defn session [conn service location generation ttl-ms]
  (when-not (and (string? location) (seq location)
                 (int? generation) (pos? generation) (int? ttl-ms) (pos? ttl-ms))
    (throw (ex-info "Invalid observation scope or TTL" {})))
  {:conn conn :service service :location location :generation generation
   :ttl ttl-ms :lock (lane service location)})

(def calendar-path "/calendar/v3/freeBusy")

(defn context! [c path]
  (let [method (if (= calendar-path path) :post :get)
        r (api/read-scope (:service c) method path)]
    (when-not (and (string? (:scope r)) (seq (:scope r))) (throw (ex-info "Read unavailable" {:reason (:error r)})))
    (when (and (:expected-scope c) (not= (:expected-scope c) (:scope r)))
      (throw (ex-info "Account binding changed" {:reason :connection-changed})))
    {:connection (:service c) :scope [(:location c) (:scope r)]
     :grant-generation (:generation c)}))

(defn now [] (ec.core.time/system-time :millisecond))

(defn persist! [c ctx query at complete? payload]
  (let [conn (:conn c)]
    (obs/put! conn ctx query
              ;; Include an event ID in the observation digest. Two identical
              ;; results separated by a barrier can share a millisecond.
              {:event (crypto/strong_rand_bytes 16)
               :at at :expires-at (if complete? (+ at (:ttl c)) at)
               :complete? complete? :coverage {:location (:location c)}
               :payload payload})
    (when (ds/durable? (:store conn)) (ds/sync! (:store conn)))))

(defn usable [db ctx query at]
  (let [row (obs/latest db ctx query at)]
    (when (and (:observation/complete? row) (:observation/fresh? row))
      row)))

(defn plan
  "Trusted adapter plus application arguments. The identity includes the
   projection revision and the actual request. Only a digest enters the key."
  [operation args]
  (let [{:keys [id revision request project]} operation]
    (when-not (and (keyword? id) (int? revision) (pos? revision)
                   (fn? request) (fn? project))
      (throw (ex-info "Invalid read operation" {:reason :invalid-operation})))
    (let [req (request args) path (:path req) method (:method req)]
      (when-not (and (map? req) (string? path) (re-matches #"/[a-zA-Z0-9_/-]+" path)
                     (not (str/starts-with? path "//"))
                     (if (= path calendar-path)
                       (and (= :post method) (= id :calendar/free-busy)
                            (= #{:path :method :body} (set (keys req))) (map? (:body req)))
                       (and (= :get method) (every? #{:path :method :query} (keys req))
                            (or (nil? (:query req)) (map? (:query req))))))
        (throw (ex-info "Unsupported read request" {:reason :invalid-request})))
      {:request req
       :query [id revision (ec.io.crypto/hex-encode
                            (ec.io.crypto/sha256 (ec.data.bytes/term-encode [(:partition operation) args req])) :lower)]})))

(defn query-at
  "Pure replay under a trusted host. A receipt describes the exact scope,
   query and maximum age used for a read. It grants no access."
  [db receipt at]
  (let [row (usable db (:context receipt) (:query receipt) at)]
    (when (and row (< (- at (:observation/at row)) (:ttl receipt)))
      {:value (:observation/payload row) :observation (:db/id row)
       :expires-at (min (:observation/expires-at row) (+ (:observation/at row) (:ttl receipt)))})))

(defn- same-scope! [c ctx path]
  (when-not (= ctx (context! c path))
    (throw (ex-info "Connection changed during read" {:reason :connection-changed}))))

(defn- publish! [c ctx query at expected complete? value]
  (writer/serialized! (:conn c)
    (fn []
      (let [latest (obs/latest (d/db (:conn c)) ctx query at)]
        (when (or (not= expected (:db/id latest))
                  (and latest (> (:observation/at latest) at)))
          (throw (ex-info "Observation changed during read" {:reason :superseded})))
        (persist! c ctx query at complete? value)))))

;; Only provider calls consume quota. One lane already serializes a location.
;; A full table forgets the earliest deadline, never another user's results.
(def ^:private cooldowns (atom {}))
(defn- monotonic-ms [] (ec.core.time/monotonic-time :millisecond))

(defn- throttle! [ctx reply]
  (let [raw (get-in reply [:headers "retry-after"])
        seconds (if (and (string? raw) (re-matches #"[0-9]{1,8}" raw))
                  (max 1 (parse-long raw)) 60)
        until (+ (monotonic-ms) (* 1000 (min seconds 86400)))]
    (swap! cooldowns
      (fn [m]
        (let [m (if (and (>= (count m) 1024) (not (contains? m ctx)))
                  (dissoc m (first (first (sort-by second m)))) m)]
          (assoc m ctx until))))))

(defn- provider! [c ctx req]
  (when-let [until (get @cooldowns ctx)]
    (let [remaining (- until (monotonic-ms))]
      (when (pos? remaining)
        (throw (ex-info "Provider cooling down" {:status 429 :retry-after-ms remaining})))))
  (let [reply (api/call (:service c) (assoc req :expected-scope (second (:scope ctx))))]
    (when (= 429 (:status reply)) (throttle! ctx reply))
    reply))

(defn- full-response? [reply]
  ;; These operations never request ranges or asynchronous submissions.
  (and (= 200 (:status reply)) (nil? (get-in reply [:headers "content-range"]))))

(defn- resolve! [c ctx query req project mode]
  (let [path (:path req) at (now)
        receipt {:context ctx :query query :ttl (:ttl c)}
        before (d/db (:conn c))
        hit (when (not= mode :refresh) (query-at before receipt at))]
    (when (and (nil? hit) (not= mode :cache-only))
      ;; A refresh supersedes old evidence even if the provider times out or
      ;; returns partial coverage. Persist the barrier before network I/O.
      (let [start-id (:db/id (obs/latest before ctx query at))
            expected (if (= mode :refresh)
                       (writer/serialized! (:conn c)
                         (fn []
                           (publish! c ctx query at start-id false {:refreshing true})
                           (:db/id (obs/latest (d/db (:conn c)) ctx query at))))
                       start-id)
            reply (provider! c ctx req)]
        (when-not (full-response? reply)
          (throw (ex-info "Provider read failed" {:status (:status reply) :reason (:error reply)})))
        (let [value (project (:body reply))]
          (when (nil? value) (throw (ex-info "Incomplete projection" {:reason :incomplete})))
          (same-scope! c ctx path)
          (publish! c ctx query at expected true value))))
    (same-scope! c ctx path)
    (let [db (d/db (:conn c))
          row (if (and hit (= (d/basis-t db) (d/basis-t before)))
                hit (query-at db receipt (now)))
          checked (now)
          answer (when (and row (<= at checked) (< checked (:expires-at row))) row)]
      (when (and (nil? answer) (not= mode :cache-only))
        (throw (ex-info "Observation unavailable at release" {:reason :expired})))
      (merge {:receipt receipt :basis (d/basis-t db) :at checked
              :source (cond (nil? answer) :miss hit :cache :else :provider)}
             (or answer {})))))

(defn read!
  "Run a trusted read operation. :cache-only still requires broker permission."
  ([c operation args] (read! c operation args :prefer-cache))
  ([c operation args mode]
   (when-not (contains? #{:prefer-cache :cache-only :refresh} mode)
     (throw (ex-info "Invalid read mode" {:reason :invalid-mode})))
   (let [{:keys [request query]} (plan operation args)]
     (ec.system.process/with-lock (:lock c)
       (fn []
         (let [ctx (context! c (:path request))]
           (resolve! c ctx query request (fn [body] ((:project operation) args body)) mode)))))))

(defn invalidate!
  "Record a loss of freshness after an authenticated change."
  [c operation args]
  (let [{:keys [request query]} (plan operation args)]
    (let [ctx (context! c (:path request))]
      ;; Do not queue invalidation behind the network request it cancels.
      (writer/serialized! (:conn c)
        (fn []
          (let [at (now)
                previous (obs/latest (d/db (:conn c)) ctx query at)]
            (persist! c ctx query (max at (or (:observation/at previous) at))
                      false {:invalidated true})
            :ok))))))

(defn fetch!
  "Compatibility helper for trusted adapters with a pre-existing query key.
   Caller holds the session lock. New providers use read!."
  [c ctx query path request project]
  (when-not (and (= (:method request) (if (= path calendar-path) :post :get))
                 (every? #{:method :query :body} (keys request)))
    (throw (ex-info "Unsupported provider read" {:reason :invalid-request})))
  (same-scope! c ctx path)
  (let [r (resolve! c ctx query (assoc request :path path) project :prefer-cache)]
    [(:value r) (= :cache (:source r))]))

(defn- google-reader [fetch]
  (fn [url]
    (let [origin "https://www.googleapis.com"]
      (if (and (string? url) (str/starts-with? url (str origin "/"))
               (not (str/includes? url "#")))
        (let [reply (fetch (subs url (count origin)))]
          (if (full-response? reply)
            {:ok (:body reply)}
            {:error {:status (or (:status reply) 0) :reason (:error reply)}}))
        {:error {:status 0 :reason :unexpected-origin}}))))

(defn google-get
  "Adapt Google URLs to integrations.sync.keep GET and preserve opaque page tokens."
  [service expected-scope]
  (google-reader (fn [path] (api/get service path {:expected-scope expected-scope}))))

(defn- drive-reader [c ctx]
  (google-reader
    (fn [path]
      (ec.system.process/with-lock (:lock c)
        (fn []
          (try (provider! c ctx {:method :get :path path})
               (catch e
                 (if (= 429 (:status (ex-data e)))
                   {:status 429 :error :cooldown}
                   (throw e)))))))))

(defn drive-keep
  "One feed namespace per authorized account lifetime. Reopen the same
   session to resume, or get a fresh namespace after a reconnect. Pin
   every HTTP page to the connection that owns the cursor."
  [c roots]
  (let [ctx (context! c "/drive/v3/changes/startPageToken")
        account (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (pr-str [(:connection ctx)
                         (:scope ctx) (:grant-generation ctx)])) :lower)]
    {:conn (:conn c) :feed (drive/feed account)
     :get (drive-reader c ctx)
     :check-scope! #(try (= ctx (context! c "/drive/v3/changes/startPageToken"))
                         (catch _ false))
     :roots (fn [_] (mapv (fn [id] [:gdrive account id]) roots))}))

(def calendar-busy
  {:id :calendar/free-busy :revision 1
   :request (fn [{:keys [calendar start end]}]
              (when-not (every? #(and (string? %) (seq %)) [calendar start end])
                (throw (ex-info "Invalid calendar request" {:reason :invalid-resource})))
              {:method :post :path calendar-path
               :body {"timeMin" start "timeMax" end "items" [{"id" calendar}]}})
   :project (fn [{:keys [calendar]} response]
              (let [row (get-in response ["calendars" calendar])
                    intervals (get row "busy")]
                (when-not (and (empty? (get row "errors")) (vector? intervals)
                               (every? #(and (string? (get % "start")) (string? (get % "end"))) intervals))
                  (throw (ex-info "Incomplete calendar response" {:reason :incomplete})))
                (mapv (fn [v] [(get v "start") (get v "end")]) intervals)))})

(defn calendar-busy! [c calendar start end]
  (let [r (read! c calendar-busy {:calendar calendar :start start :end end})]
    {:busy (:value r) :hit? (= :cache (:source r))}))
