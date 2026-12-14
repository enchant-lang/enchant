;; ec/api/wire.ec — one EDN value per line over an AF_UNIX stream.
;;
;; Both ends of the API broker speak this: a request line in, a reply line
;; out, then the connection closes. `pr-str` escapes newlines inside strings,
;; so a value is always exactly one line. Reading uses the EDN reader — data,
;; never evaluation — and stops at a byte budget and a deadline, so a peer
;; that never finishes cannot hold a broker process forever.
(ns ^:native integrations.gateway.protocol
  (:require [ec.io.framing.lines :as lines]))

(def MAX-LINE lines/MAX-LINE)
(def read-some! lines/read-some!)
(def read-line! lines/read-line!)
(def read-value-from! lines/read-value-from!)
(def read-value! lines/read-value!)
(def write-value! lines/write-value!)

(defn home
  "The broker's private state directory."
  []
  (or (ec.sys/env "ENCHANT_API_HOME")
      (str (or (ec.sys/env "XDG_STATE_HOME") (str (ec.sys/env "HOME") "/.local/state"))
           "/enchant/api")))

(defn sock-path
  "Where the broker listens and clients connect."
  []
  (or (ec.sys/env "ENCHANT_API_SOCK")
      (when-let [rt (ec.sys/env "XDG_RUNTIME_DIR")] (str rt "/enchant/api.sock"))
      (str (home) "/api.sock")))

(defn raw-bytes?
  "Bytes that are not text. The native HTTP client hands back a string when
   the body is UTF-8 and raw bytes otherwise; only the latter need base64 to
   survive an EDN line."
  [x]
  (and (some? x) (= :default (type x)) (string? x)))

(defn pack-body
  "A reply body made safe for one EDN line: bytes travel as base64."
  [m]
  (if (raw-bytes? (:body m))
    (-> m (dissoc :body) (assoc :body-b64 (ec.io.crypto/b64-encode (:body m))))
    m))

(defn unpack-body [m]
  (if (and (map? m) (string? (:body-b64 m)))
    (-> m (dissoc :body-b64) (assoc :body (ec.io.crypto/b64-decode (:body-b64 m))))
    m))
