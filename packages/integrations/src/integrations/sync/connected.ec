(ns integrations.sync.connected
  "Broker-backed connector reads. Provider code owns result validation.
   Only projected, scoped observations cross the Datom persistence boundary."
  (:require [integrations.gateway.client :as api] [datom :as d] [datom.store :as ds]
            [integrations.sync.observation :as obs] [integrations.providers.google.drive :as drive] [clojure.string :as str]))

(defn session [conn service location generation ttl-ms]
  (when-not (and (string? location) (seq location)
                 (int? generation) (pos? generation) (int? ttl-ms) (pos? ttl-ms))
    (throw (ex-info "Invalid observation scope or TTL" {})))
  {:conn conn :service service :location location :generation generation
   :ttl ttl-ms :lock (ec.system.process/lock)})

(def calendar-path "/calendar/v3/freeBusy")

(defn context! [c path]
  (let [method (if (= calendar-path path) :post :get)
        r (api/read-scope (:service c) method path)]
    (when-not (and (string? (:scope r)) (seq (:scope r))) (throw (ex-info "Read unavailable" {:reason (:error r)})))
    {:connection (:service c) :scope [(:location c) (:scope r)]
     :grant-generation (:generation c)}))

(defn now [] (ec.core.time/system-time :millisecond))

(defn persist! [c ctx query at complete? payload]
  (let [conn (:conn c)]
    (obs/put! conn ctx query
              {:at at :expires-at (if complete? (+ at (:ttl c)) at)
               :complete? complete? :coverage {:location (:location c)}
               :payload payload})
    (when (ds/durable? (:store conn)) (ds/-sync (:store conn)))))

(defn usable [db ctx query at]
  (let [row (obs/latest db ctx query at)]
    (when (and (:observation/complete? row) (:observation/fresh? row)
               (<= (:observation/at row) at))
      row)))

(defn fetch!
  "Call while holding the session lock. A projection throws on incomplete
   provider data. A refused or changed grant cannot provide a cache hit."
  [c ctx query path request project]
  (when-not (= (:method request) (if (= path calendar-path) :post :get))
    (throw (ex-info "Only provider read operations may be cached" {})))
  (let [at (now)]
    (when-not (= ctx (context! c path))
      (throw (ex-info "Connection changed before read" {})))
    (if-let [hit (let [row (usable (d/db (:conn c)) ctx query at)]
                   (when (and row (< (- at (:observation/at row)) (:ttl c))) row))]
      [(:observation/payload hit) true]
      (let [reply (api/call (:service c) (assoc request :path path :expected-scope (second (:scope ctx))))]
        (when-not (and (api/ok? reply) (= ctx (context! c path)))
          (throw (ex-info "Unusable provider response" {:status (:status reply) :reason (:error reply)})))
        (let [value (project (:body reply))]
          (persist! c ctx query at true value)
          [value false])))))

(defn google-get
  "Adapt Google provider URLs to the connector.keep GET contract. Preserve
   opaque page tokens. Writes and credential handling stay inside the broker."
  [service expected-scope]
  (fn [url]
    (let [origin "https://www.googleapis.com"]
      (if (and (string? url) (str/starts-with? url (str origin "/"))
               (not (str/includes? url "#")))
        (let [reply (api/get service (subs url (count origin)) {:expected-scope expected-scope})]
          (if (api/ok? reply)
            {:ok (:body reply)}
            {:error {:status (or (:status reply) 0) :reason (:error reply)}}))
        {:error {:status 0 :reason :unexpected-origin}}))))

(defn drive-keep
  "One feed namespace per authorized account lifetime. Reopen the same
   session to resume, or get a fresh namespace after a reconnect. Pin
   every HTTP page to the connection that owns the cursor."
  [c roots]
  (let [ctx (context! c "/drive/v3/changes/startPageToken")
        account (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (pr-str [(:connection ctx)
                         (:scope ctx) (:grant-generation ctx)])) :lower)]
    {:conn (:conn c) :feed (drive/feed account)
     :get (google-get (:service c) (second (:scope ctx)))
     :roots (fn [_] (mapv (fn [id] [:gdrive account id]) roots))}))

(defn calendar-busy!
  "Google Calendar free/busy is a read-only POST. Cache only the requested
   calendar's complete intervals for this exact window."
  [c calendar start end]
  (ec.system.process/with-lock (:lock c)
    (fn []
      (let [ctx (context! c calendar-path)
            body {"timeMin" start "timeMax" end "items" [{"id" calendar}]}
            [busy hit] (fetch! c ctx [:calendar/free-busy calendar start end]
                        calendar-path {:method :post :body body}
                        (fn [response]
                          (let [row (get-in response ["calendars" calendar])
                                intervals (get row "busy")]
                            (when-not (and (empty? (get row "errors")) (vector? intervals)
                                           (every? #(and (string? (get % "start")) (string? (get % "end"))) intervals))
                              (throw (ex-info "Incomplete calendar response" {})))
                            (mapv (fn [v] [(get v "start") (get v "end")]) intervals))))]
        {:busy busy :hit? hit}))))
