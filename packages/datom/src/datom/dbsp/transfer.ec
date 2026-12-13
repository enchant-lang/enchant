(ns datom.dbsp.transfer
  "Pull one verified projection page over a private Unix socket. A trusted
   host binds each socket to a single stream and authenticated TLS peer."
  (:require [datom.dbsp.replica :as replica] [datom.replica.apply :as log]
            [ec.runtime.cluster :as cluster] [clojure.string :as str]))

(def ^:private max-frame 1048576)

(defn- require! [ok kind]
  (when-not ok (throw (ex-info "Projection transfer refused" {:kind kind}))))

(defn- unwrap [result]
  (require! (and (tuple? result) (= :ok (elem result 0))) :relay-unavailable)
  (elem result 1))

(defn- line [sock cap]
  (let [raw (unwrap (ec.io.net/recv sock 0 15000))
        s (if (string? raw) raw (ec.str/from-unicode raw))]
    (require! (and (<= 2 (ec.data.bytes/size s) cap) (str/ends-with? s "\n")) :invalid-frame)
    s))

(defn- request [stream after limit]
  (require! (and (string? stream) (re-matches #"[A-Za-z0-9_.-]{1,128}" stream)
                 (ec.lang.types/integer? after) (<= 0 after 9223372036854775807)
                 (ec.lang.types/integer? limit) (<= 1 limit 64)) :invalid-request)
  (str stream "/" after "/" limit "\n"))

(defn- respond [source stream query]
  (let [[id offset count-str] (str/split (str/trim query) #"/")
        after (parse-long offset) limit (parse-long count-str)]
    (require! (and (= id stream) (= query (request stream after limit))) :invalid-request)
    (loop [n limit]
      (let [page (replica/committed-page! source stream after n (quot (* 3 max-frame) 4))
            _ (require! (and (:from-prefix page) (:through-prefix page)) :unverified-stream)
            frame (cluster/encode-wire page)]
        (if (<= (ec.data.bytes/size frame) max-frame)
          frame
          (do
            (require! (> (count (:patches page)) 1) :oversize-patch)
            (recur (quot (count (:patches page)) 2))))))))

(defn serve-once!
  "Accept one request from a trusted local relay on a private :line Unix
   listener. Call in a supervised loop outside the writer. A rejected
   request receives no page. Listener errors escape to the supervisor."
  [source stream listener]
  (let [sock (unwrap (ec.io.net/accept listener))]
    (try
      (let [frame (respond source stream (line sock 160))]
        (require! (= :ok (ec.io.net/send sock frame)) :relay-unavailable)
        :sent)
      (catch e {:error (or (:kind (ex-data e)) :transfer-failed)})
      (finally (ec.io.net/close sock)))))

(defn pull!
  "Resume from the synced position on a dedicated follower. Pull and apply
   at most limit patches. The socket belongs to the local authenticated
   relay. Use the returned :high as a floor for this sampled source basis."
  [follower stream socket-path limit]
  (let [after (log/position (log/committed-db! follower stream 0) stream)
        q (request stream after limit)
        sock (unwrap (ec.io.net/connect-unix socket-path :line))
        frame (try
                (require! (= :ok (ec.io.net/send sock q)) :relay-unavailable)
                (line sock max-frame)
                (finally (ec.io.net/close sock)))
        page (cluster/decode-wire frame)]
    (require! (and (= after (:after page)) (vector? (:patches page))
                   (<= (count (:patches page)) limit)) :invalid-frame)
    {:after after :high (:high page) :through (:through page)
     :position (replica/accept-page! follower stream page)}))
