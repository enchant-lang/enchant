;; One HTTP request per connection. After a desktop upgrade, copy the
;; original WebSocket frames unchanged (ECWM Delta or WayVNC).
(ns wire (:require [clojure.string :as str]))

(defn ok [pair]
  (if (= :ok (first pair)) (second pair) (throw (str "Socket " (second pair)))))

(defn header [line]
  (let [[k v] (str/split line #":" 2)]
    [(str/lower-case k) (str/trim v)]))

(defn read-request [sock]
  (loop [buf ""]
    (when (> (ec.data.bytes/size buf) 81920) (throw "Request too large"))
    (let [text (ec.data.bytes/to-string buf) i (str/index-of text "\r\n\r\n")]
      (if i
        (let [[line & fields] (str/split-lines (subs text 0 i))
              [method path] (str/split line #" ")
              h (into {} (map header fields))
              len (get h "content-length" "0")]
          (when (or (> i 16384) (get h "transfer-encoding")
                    (not (re-matches #"[0-9]{1,5}" len)))
            (throw "Unsupported request"))
          (let [n (read-string len)
                start (+ 4 (ec.data.bytes/size (subs text 0 i)))
                missing (- (+ start n) (ec.data.bytes/size buf))]
            (when (or (> n 65536) (neg? missing)) (throw "Invalid length"))
            (let [data (if (pos? missing)
                         (ec.data.bytes/from-iolist [buf (ok (ec.io.net/recv sock missing 10000))]) buf)]
              {:sock sock :method method :path path :headers h
               :body (ec.data.bytes/to-string (ec.data.bytes/part data start n))})))
        (recur (ec.data.bytes/from-iolist [buf (ok (ec.io.net/recv sock 0 10000))]))))))

(defn reply [req status mime data headers]
  (let [sock (:sock req)]
    (ec.io.net/send sock
      (str "HTTP/1.1 " status " " (if (< status 400) "OK" "Error") "\r\n"
           "Content-Type: " mime "\r\nContent-Length: " (ec.data.bytes/size data)
           "\r\nCache-Control: no-store\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\n"
           headers "Connection: close\r\n\r\n"))
    (when-not (= "HEAD" (:method req)) (ec.io.net/send sock data))))

(defn json [req status data] (reply req status "application/json" (ec.data.codec.json/encode data) ""))

(defn upgrade [req target]
  (let [key (get-in req [:headers "sec-websocket-key"])]
    (when-not (and (= "websocket" (str/lower-case (get-in req [:headers "upgrade"] "")))
                   (re-matches #"[A-Za-z0-9+/=]{24}" key))
      (throw "Invalid upgrade"))
    (str "GET " target " HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
         "Sec-WebSocket-Key: " key "\r\nSec-WebSocket-Version: 13\r\n\r\n")))

(defn tunnel [sock fd handshake]
  (try
    (ec.unix/write fd handshake)
    (loop []
      (let [[status bytes] (ec.io.net/recv sock 0 5)]
        (when (or (= :timeout bytes)
                  (and (= status :ok) (not= :closed (ec.unix/write fd bytes))))
          (when (loop []
                  (let [data (ec.unix/read fd 65536)]
                    (cond (nil? data) true
                          (= :eof data) false
                          (= :ok (ec.io.net/send sock data)) (recur)
                          :else false)))
            (recur)))))
    (finally (ec.unix/close fd))))

(defn serve [host port handler]
  (let [listener (ok (ec.io.net/listen-tcp host port {}))]
    (ec.runtime.process/spawn
      (fn []
        (loop []
          (let [sock (ok (ec.io.net/accept listener))]
            (ec.runtime.process/spawn
              (fn []
                (try (handler (read-request sock))
                     (catch e (json {:sock sock} 400 {:error (str e)}))
                     (finally (ec.io.net/close sock))))))
          (recur))))
    (ok (ec.io.net/port listener))))
