;; ec/api/wire.ec — one EDN value per line over an AF_UNIX stream.
;;
;; Both ends of the API broker speak this: a request line in, a reply line
;; out, then the connection closes. `pr-str` escapes newlines inside strings,
;; so a value is always exactly one line. Reading uses the EDN reader — data,
;; never evaluation — and stops at a byte budget and a deadline, so a peer
;; that never finishes cannot hold a broker process forever.
(ns ^:native enchant.broker.wire
  (:require [clojure.string :as str]
            [clojure.edn :as edn]))

(def MAX-LINE (* 32 1024 1024))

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

(defn- now [] (ec.core.time/monotonic-time :millisecond))

(defn read-some!
  "Whatever bytes arrive first on non-blocking `fd` (raw), or nil on
   close/timeout."
  [fd timeout-ms]
  (let [deadline (+ (now) timeout-ms)]
    (loop []
      (let [ch (ec.unix/read fd 1048576)]
        (cond
          (= ch :eof) nil
          (some? ch) ch
          (>= (now) deadline) nil
          :else (do (ec.os/poll [fd] (max 1 (min 250 (- deadline (now))))) (recur)))))))

(defn read-line!
  "The next newline-terminated line from non-blocking `fd` → string, or a
   keyword: :eof (peer closed before a full line), :timeout, :too-large,
   :malformed (not UTF-8). Bytes are joined raw, so a character split
   across two reads survives."
  ([fd timeout-ms] (read-line! fd timeout-ms ""))
  ([fd timeout-ms initial]
   (let [deadline (+ (now) timeout-ms)]
     (loop [acc initial]
       (let [i (ec.data.bytes/index-of acc "\n")]
         (cond
           (some? i) (or (ec.data.bytes/utf8 (ec.data.bytes/part acc 0 i)) :malformed)
           (> (ec.data.bytes/size acc) MAX-LINE) :too-large
           (>= (now) deadline) :timeout
           :else
           (let [ch (ec.unix/read fd 1048576)]
             (cond
               (= ch :eof) :eof
               (nil? ch) (do (ec.os/poll [fd] (max 1 (min 250 (- deadline (now))))) (recur acc))
               :else (recur (ec.data.bytes/concat acc ch))))))))))

(defn read-value-from!
  "The line that starts with `initial` bytes, parsed as one EDN value →
   {:ok v} | {:error kw}."
  [fd initial timeout-ms]
  (let [line (read-line! fd timeout-ms initial)]
    (if (keyword? line)
      {:error line}
      (try {:ok (edn/read-string line)}
           (catch e {:error :malformed})))))

(defn read-value!
  "The next line parsed as one EDN value → {:ok v} | {:error kw}."
  [fd timeout-ms]
  (read-value-from! fd "" timeout-ms))

(defn write-value!
  "Write `v` as one EDN line → true when every byte was accepted."
  [fd v]
  (not= :closed (ec.unix/write fd (str (pr-str v) "\n"))))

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
