;; ec/api/http.ec — HTTP/1.1 framing on a raw descriptor, byte-exact.
;;
;; One request per connection, close-delimited replies. Bodies stay raw
;; bytes from socket to upstream and back (`ec.bytes/*`), so a chunk boundary
;; inside a UTF-8 character, an audio stream or a multipart upload passes
;; through unchanged.
(ns ^:native apis.broker.http
  (:require [clojure.string :as str]
            [bl.json :as json]))

(def MAX-HEAD (* 64 1024))
(def MAX-BODY (* 32 1024 1024))

(defn- now [] (ec.core.time/monotonic-time :millisecond))

(defn- read-more [fd acc deadline]
  (let [ch (ec.unix/read fd 1048576)]
    (cond
      (= ch :eof) [:eof acc]
      (nil? ch) (do (ec.os/poll [fd] (max 1 (min 250 (- deadline (now))))) [:again acc])
      :else [:ok (ec.data.bytes/concat acc ch)])))

(defn- parse-head [text]
  (let [lines (str/split text #"\r\n")
        [method target version] (str/split (first lines) #" ")
        hs (keep (fn [l] (let [i (str/index-of l ":")]
                           (when (and i (pos? i))
                             [(str/lower-case (str/trim (subs l 0 i))) (str/trim (subs l (inc i)))])))
                 (rest lines))]
    {:method method :target target :version version
     :header-list (vec hs)
     :headers (into {} hs)}))

(defn read-request!
  "→ {:method :target :headers {lower v} :header-list [[k v]…] :body bytes}
   or {:error status :reason text}."
  ([fd timeout-ms] (read-request! fd timeout-ms ""))
  ([fd timeout-ms initial]
  (let [deadline (+ (now) timeout-ms)]
    (loop [acc (or initial "")]
      (let [end (ec.data.bytes/index-of acc "\r\n\r\n")]
        (cond
          (some? end)
          (let [head-text (ec.data.bytes/utf8 (ec.data.bytes/part acc 0 end))]
            (if (nil? head-text)
              {:error 400 :reason "request head is not UTF-8"}
              (let [h (parse-head head-text)
                    te (get (:headers h) "transfer-encoding")
                    cl (get (:headers h) "content-length")
                    n (if cl (parse-long cl) 0)
                    have (ec.data.bytes/part acc (+ end 4) (- (ec.data.bytes/size acc) end 4))]
                (cond
                  (not (and (:method h) (:target h) (str/starts-with? (str (:version h)) "HTTP/1.")))
                  {:error 400 :reason "malformed request line"}
                  (some? te) {:error 400 :reason "chunked request bodies are not accepted; send content-length"}
                  (or (nil? n) (neg? n)) {:error 400 :reason "bad content-length"}
                  (> n MAX-BODY) {:error 413 :reason "request body too large"}
                  :else
                  (loop [body have]
                    (cond
                      (>= (ec.data.bytes/size body) n) (assoc h :body (ec.data.bytes/part body 0 n))
                      (>= (now) deadline) {:error 408 :reason "request body timed out"}
                      :else (let [[st b] (read-more fd body deadline)]
                              (if (= st :eof) {:error 400 :reason "request body truncated"} (recur b)))))))))
          (> (ec.data.bytes/size acc) MAX-HEAD) {:error 431 :reason "request head too large"}
          (>= (now) deadline) {:error 408 :reason "request head timed out"}
          :else (let [[st b] (read-more fd acc deadline)]
                  (if (= st :eof) {:error :closed} (recur b)))))))))

(def REASONS {200 "OK" 201 "Created" 204 "No Content" 206 "Partial Content" 400 "Bad Request"
              401 "Unauthorized" 403 "Forbidden" 404 "Not Found" 405 "Method Not Allowed"
              408 "Request Timeout" 413 "Payload Too Large" 421 "Misdirected Request"
              422 "Unprocessable Entity" 429 "Too Many Requests" 431 "Request Header Fields Too Large"
              500 "Internal Server Error" 502 "Bad Gateway" 503 "Service Unavailable" 504 "Gateway Timeout"})

(defn write-head!
  "Status line and headers; the reply is close-delimited."
  [fd status headers]
  (ec.unix/write fd (str "HTTP/1.1 " status " " (get REASONS status "Status") "\r\n"
                         (apply str (map (fn [[k v]] (str k ": " v "\r\n"))
                                         (dissoc headers "connection" "content-length" "transfer-encoding")))
                         "connection: close\r\n\r\n")))

(defn write-body! [fd bytes]
  (when (pos? (ec.data.bytes/size bytes)) (ec.unix/write fd bytes)))

(defn error!
  "A JSON error in the shape SDKs already parse: {\"error\":{\"type\" \"message\"}}."
  [fd status type message]
  (write-head! fd status {"content-type" "application/json"})
  (write-body! fd (json/encode {"type" "error" "error" {"type" type "message" message}})))
