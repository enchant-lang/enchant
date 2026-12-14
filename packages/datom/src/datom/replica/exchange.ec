(ns datom.replica.exchange
  "Exchange private concurrent facts through the host's per-key relay.
   Run serving and pulling in separate supervised loops."
  (:require [datom.replica.concurrent :as peer] [datom.replica.attributes :as a] [ec.runtime.cluster :as wire]
            [clojure.string :as str]))

(defn- check [ok]
  (when-not ok (throw (ex-info "Peer exchange refused" {:kind :exchange-failed}))))

(defn- unwrap [result]
  (check (and (tuple? result) (= :ok (elem result 0))))
  (elem result 1))

(defn- receive-line [sock limit timeout-ms]
  (let [raw (unwrap (ec.io.net/recv sock 0 timeout-ms))
        s (if (string? raw) raw (ec.str/from-unicode raw))]
    (check (and (<= 2 (ec.data.bytes/size s) limit) (str/ends-with? s "\n")))
    s))

(defn- line [sock limit] (receive-line sock limit 15000))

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

(defn- page-request [[key offset chain limit budget]]
  (check (and (re-matches #"[a-f0-9]{64}" key)
              (re-matches #"[a-f0-9]{64}" chain)
              (int? offset) (<= 0 offset 100000000)
              (int? limit) (<= 1 limit 64)
              (int? budget) (<= 512 budget 1048576)))
  (str key "/" offset "/" chain "/" limit "/" budget "\n"))

(defn serve-page!
  "Serve one repair/serve handler behind a private --attributes relay."
  [handler listener]
  (let [sock (unwrap (ec.io.net/accept listener))]
    (try
      (let [query (line sock 160)
            [key offset chain limit budget] (str/split (str/trim query) #"/")
            args [key (parse-long offset) chain (parse-long limit) (parse-long budget)]]
        (check (= query (page-request args)))
        (check (= :ok (ec.io.net/send sock (handler args))))
        :sent)
      (catch e {:error :exchange-failed})
      (finally (ec.io.net/close sock)))))

(defn page-client
  "Create once per trusted membership entry. Return the same function
   from the resolver until revocation. The relay pins the source endpoint.
   An optional shorter receive timeout bounds idle waits on the relay."
  ([path] (page-client path 15000))
  ([path timeout-ms]
   (check (and (int? timeout-ms) (<= 1 timeout-ms 15000)))
   (fn [args]
     (let [query (page-request args)
           sock (unwrap (ec.io.net/connect-unix path :line))]
       (try
         (check (= :ok (ec.io.net/send sock query)))
         (receive-line sock (nth args 4) timeout-ms)
         (finally (ec.io.net/close sock)))))))

(defn edit-endpoint
  "Dedicated write destination for one private policy, peer and epoch.
   Use a separate --edits relay and a trusted writer identity."
  [p name epoch]
  (check (and (a/valid-plan? p) (a/label? name) (int? epoch) (pos? epoch)))
  (a/digest ["datom-edits/1" (:version p) name epoch]))

(defn- edit-frame [key e]
  (let [frame (str key "/!" (wire/encode-wire [key (:id e) (:nonce e) (:ops e) (:after e)]))]
    (check (<= (ec.data.bytes/size frame) 262144))
    frame))

(defn- parse-edit [p key frame]
  (let [prefix (str key "/!")]
    (check (and (<= (ec.data.bytes/size frame) 262144) (str/starts-with? frame prefix)))
    (let [args (wire/decode-wire (subs frame (count prefix)))]
      (check (and (vector? args) (= 5 (count args)) (= key (first args))))
      (let [[_ id nonce ops after] args
            e (a/envelope p nonce ops after)]
        (check (and (= id (:id e)) (= frame (edit-frame key e))))
        e))))

(defn- receipt [key id] (wire/encode-wire ["accepted" key id]))

(defn serve-edit!
  "Serve one submission from a trusted replica behind a pinned --edits
   relay. Grant this listener only to writers for p. Loss of the reply
   leaves the outcome uncertain even when the edit was accepted."
  [c p name epoch listener]
  (let [key (edit-endpoint p name epoch)
        sock (unwrap (ec.io.net/accept listener))]
    (try
      (let [e (parse-edit p key (line sock 262144))
            result (a/retry! c p e)]
        (check (= (:id result) (:id e)))
        (check (= :ok (ec.io.net/send sock (receipt key (:id result)))))
        :sent)
      (catch e :refused)
      (finally (ec.io.net/close sock)))))

(defn edit-client
  "A routing node's :write function. Resolve the private relay socket
   from trusted membership. Each attempt needs a fresh matching reply."
  [p name epoch path]
  (let [key (edit-endpoint p name epoch)]
    (fn [e]
      (let [query (edit-frame key (a/validate! p e))
            sock (unwrap (ec.io.net/connect-unix path :line))]
        (try
          (check (= :ok (ec.io.net/send sock query)))
          (check (= (receipt key (:id e)) (line sock 512)))
          (:id e)
          (finally (ec.io.net/close sock)))))))
