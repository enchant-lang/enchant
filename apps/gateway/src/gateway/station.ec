(ns ^:native gateway.station
  (:require [bl.json :as json] [credential.flow :as flow] [gateway.enrollment.google-calendar :as calendar] [integrations.gateway.protocol :as wire]))

;; Station identifies the caller from the Unix peer. No configurable socket
;; for password entry and no fallback to a device vault on failure.
(def socket "/run/station-secrets/vault.sock")

(defn frame [request]
  (let [data (json/encode request) n (ec.data.bytes/size data)]
    (assert (< n 65536) "Station request too large")
    (ec.data.bytes/concat (ec.data.bytes/from-iolist [0 0 (quot n 256) (mod n 256)]) data)))

(defn receive! [read-chunk]
  (loop [buf ""]
    (let [n (ec.data.bytes/size buf)
          size (when (>= n 4)
                 (reduce (fn [a b] (+ (* 256 a) b)) 0
                         (ec.data.bytes/to-list (ec.data.bytes/part buf 0 4))))]
      (cond
        (and size (> size 524288)) nil
        (and size (= n (+ 4 size))) (json/decode (ec.data.bytes/utf8 (ec.data.bytes/part buf 4 size)))
        (and size (> n (+ 4 size))) nil
        :else (when-let [more (read-chunk)] (recur (ec.data.bytes/concat buf more)))))))

(defn- rpc [req]
  (try
    (let [fd (ec.unix/connect socket)]
      (try
        (ec.unix/write fd (frame req))
        (receive! #(wire/read-some! fd 5000))
        (finally (ec.unix/close fd))))
    (catch e nil)))

(defn connections []
  (when-let [rows (get (rpc {"op" "connections"}) "ok")]
    (mapv (fn [r] {:id (get r "provider") :url (get r "upstream")
                   :port (get r "gatewayPort") :client-id (get r "clientId") :version (get r "version") :status (get r "state")}) rows)))

(defn- submit! [row fields]
  (true? (get (rpc (merge {"op" "change_connection" "provider" (:id row)
                           "version" (:version row) "upstream" (:url row)}
                          fields)) "ok")))

(defn change! [row key]
  (submit! row (if key {"action" "save" "key" key} {"action" "remove"})))

(defn sign-in! [row]
  (if-not (and (= "google-calendar" (:id row)) (seq (:client-id row)))
    "Google sign-in needs a desktop registration on this system."
    (let [cfg (calendar/configuration {:client-id (:client-id row)})
          begun (flow/begin! cfg)
          opened (try (= 0 (second (ec.sys/cmd "xdg-open" [(:url begun)] {}))) (catch e false))]
      (if-not opened
        (do (gen_tcp/close (:lsock begun)) "Could not open the browser.")
        (let [result (flow/accept-callback (:lsock begun) (:state begun))]
          (if (and (:code result) (submit! row {"action" "google" "code" (:code result)
                                                "verifier" (:verifier begun) "redirect" (:redirect begun)}))
            "Calendar availability connected."
            "Sign-in incomplete. Check access and try again."))))))

(defn route-material [rows route]
  ;; Only the local gateway gets the opaque selector. Refuse ambiguous pools,
  ;; unrelated origins and old servers instead of trying a device credential.
  (let [pool (:pool route) service (first pool)
        provider (if (= service "google") "google-calendar" service)
        row (first (filter #(= provider (:id %)) rows))
        port (:port row)]
    (if (and (= 1 (count pool)) (= "active" (:status row))
             (= (:upstream route) (:url row)) (int? port) (<= 1 port 65535)
             (re-matches #"[a-z][a-z0-9-]{0,47}" provider))
      {:connection provider :gateway (str "http://127.0.0.1:" port "/" provider)
       :headers {"x-station-key-ref" (str "ph:" provider ":personal:enchant")}}
      {:error :not-connected})))

(defn material [route] (route-material (connections) route))
