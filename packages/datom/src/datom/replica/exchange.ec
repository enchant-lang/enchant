(ns datom.replica.exchange
  "Exchange private concurrent facts through the host's per-key relay.
   Run serving and pulling in separate supervised loops."
  (:require [datom.replica.concurrent :as peer] [ec.runtime.cluster :as wire]
            [clojure.string :as str]))

(defn- check [ok]
  (when-not ok (throw (ex-info "Peer exchange refused" {:kind :exchange-failed}))))

(defn- unwrap [result]
  (check (and (tuple? result) (= :ok (elem result 0))))
  (elem result 1))

(defn- line [sock limit]
  (let [raw (unwrap (ec.io.net/recv sock 0 15000))
        s (if (string? raw) raw (ec.str/from-unicode raw))]
    (check (and (<= 2 (ec.data.bytes/size s) limit) (str/ends-with? s "\n")))
    s))

(defn- request [key part]
  (check (and (string? key) (re-matches #"[a-zA-Z0-9_.-]{1,128}" key)
              (string? part) (re-matches #"heads|[a-f0-9]{64}" part)))
  (str key "/" part "\n"))

(defn serve-once!
  "Serve one scoped request on a private Unix listener. Caller handles
   listener errors. The socket directory must be private to this host."
  [source key listener]
  (let [sock (unwrap (ec.io.net/accept listener))]
    (try
      (let [query (line sock 194)
            part (second (str/split (str/trim query) #"/"))
            _ (check (= query (request key part)))
            source-view (peer/fetcher! source key)
            data (if (= "heads" part) (:heads source-view) ((:fetch source-view) part))
            frame (wire/encode-wire [key part data])]
        (check (<= (ec.data.bytes/size frame) 1048576))
        (check (= :ok (ec.io.net/send sock frame)))
        :sent)
      (catch e {:error :exchange-failed})
      (finally (ec.io.net/close sock)))))

(defn- ask [path key part]
  (let [query (request key part) sock (unwrap (ec.io.net/connect-unix path :line))]
    (try
      (check (= :ok (ec.io.net/send sock query)))
      (let [answer (wire/decode-wire (line sock 1048576))]
        (check (and (vector? answer) (= 3 (count answer))
                    (= key (first answer)) (= part (second answer))))
        (nth answer 2))
      (finally (ec.io.net/close sock)))))

(defn pull!
  "One anti-entropy round from an authenticated peer. Missing edits are
   requested by hash. Another round can resume after any lost connection."
  [target key path]
  (peer/pull! target key {:heads (ask path key "heads") :fetch #(ask path key %)}))
