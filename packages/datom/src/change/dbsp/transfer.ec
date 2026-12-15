(ns datom.change.dbsp.transfer
  "Pull one verified projection page over a private Unix socket. A trusted
   host binds each socket to a single stream and authenticated TLS peer."
  (:require [datom.change.dbsp.counts :as counts]
            [datom.change.dbsp.replica :as replica] [datom.change.dbsp.subscription :as sub] [datom.replica.apply :as log]
            [datom.replica.attributes :as a] [ec.system.cluster :as cluster] [clojure.string :as str]))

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
                 (ec.core.types/integer? after) (<= 0 after 9223372036854775807)
                 (ec.core.types/integer? limit) (<= 1 limit 64)) :invalid-request)
  (str stream "/" after "/" limit "\n"))

(defn- respond [stream query load-page]
  (let [[id offset count-str] (str/split (str/trim query) #"/")
        after (parse-long offset) limit (parse-long count-str)]
    (require! (and (= id stream) (= query (request stream after limit))) :invalid-request)
    (loop [n limit]
      (let [[page length] (load-page after n)
            frame (cluster/encode-wire page)]
        (if (<= (ec.data.bytes/size frame) max-frame)
          frame
          (do
            (require! (> length 1) :oversize-patch)
            (recur (quot length 2))))))))

(defn- serve-frame! [listener stream load-page]
  (let [sock (unwrap (ec.io.net/accept listener))]
    (try
      (let [frame (respond stream (line sock 160) load-page)]
        (require! (= :ok (ec.io.net/send sock frame)) :relay-unavailable)
        :sent)
      (catch e {:error (or (:kind (ex-data e)) :transfer-failed)})
      (finally (ec.io.net/close sock)))))

(defn serve-once!
  "Accept one projection request from a private authenticated relay."
  [source stream listener]
  (serve-frame! listener stream
    (fn [after n]
      (let [page (replica/committed-page! source stream after n (quot (* 3 max-frame) 4))]
        (require! (and (:from-prefix page) (:through-prefix page)) :unverified-stream)
        [page (count (:patches page))]))))

(defn serve-subscription!
  "Serve a private output log behind a trusted relay pinned to the
   subscription ID. Call once per request in the host's service loop."
  [source plan listener]
  (serve-frame! listener (:id plan)
    (fn [after n]
      (try
        (let [page (sub/page! source plan after n)]
          [page (count (:rows page))])
        (catch e
          (if (= :resnapshot-required (:kind (ex-data e)))
            [{:subscription (:id plan) :after after :error :resnapshot-required} 0]
            (throw e)))))))

(defn- fetch! [socket-path stream after limit]
  (let [q (request stream after limit)
        sock (unwrap (ec.io.net/connect-unix socket-path :line))
        frame (try
                (require! (= :ok (ec.io.net/send sock q)) :relay-unavailable)
                (line sock max-frame)
                (finally (ec.io.net/close sock)))]
    (cluster/decode-wire frame)))

(defn pull!
  "Resume from the synced position on a dedicated follower. Pull and apply
   at most limit patches. The socket belongs to the local authenticated
   relay. Use the returned :high as a floor for this sampled source basis."
  [follower stream socket-path limit]
  (let [after (log/position (log/committed-db! follower stream 0) stream)
        page (fetch! socket-path stream after limit)]
    (require! (and (= after (:after page)) (vector? (:patches page))
                   (<= (count (:patches page)) limit)) :invalid-frame)
    {:after after :high (:high page) :through (:through page)
     :position (replica/accept-page! follower stream page)}))

(defn pull-subscription!
  "Pull a page through a relay authenticated for this subscription.
   The returned cursor identifies the synced mirror prefix."
  [mirror token plan socket-path limit]
  (let [stream (:stream plan)
        after (log/position (log/committed-db! mirror stream 0) stream)
        page (fetch! socket-path (:id plan) after limit)]
    (require! (not= page {:subscription (:id plan) :after after :error :resnapshot-required})
              :resnapshot-required)
    (require! (and (= after (:after page)) (vector? (:rows page))
                   (<= (count (:rows page)) limit)) :invalid-frame)
    (sub/accept-page! mirror token plan page)))

(defn count-page-stream
  "Private projection relay ID. Obtain head from the trusted publisher.
   Never route these input bags through the public browser count channel."
  [{:keys [plan stream position receipt]}]
  (require! (and (a/label? stream) (int? position) (pos? position)
                 (every? #(and (string? %) (re-matches #"[a-f0-9]{64}" %)) [plan receipt]))
            :invalid-request)
  (a/digest ["datom.count-page.v1" plan stream position receipt]))

(defn serve-count-page!
  "Serve one request for an approved count history on a private listener."
  [source groups head listener]
  (serve-frame! listener (count-page-stream head)
    (fn [after n]
      (try
        (let [page (counts/export-page! source groups head after n)]
          [page (count (:batches page))])
        (catch e
          (if (= :resnapshot-required (:kind (ex-data e)))
            [{:head head :offset after :error :resnapshot-required} 0]
            (throw e)))))))

(defn pull-count-page!
  "Pull and atomically commit up to eight private batches. Repeat until
   the returned pin equals the independently supplied head. Use a TLS
   projection relay pinned to count-page-stream and the source peer."
  [replica head socket-path limit target]
  (let [id (count-page-stream head) after ((:pin replica))
        offset (:position after) end (:position head)]
    (require! (and (= (:plan head) (:plan after)) (= (:stream head) (:stream after))
                   (int? limit) (<= 1 limit 8) (< offset end)) :invalid-request)
    (let [page (fetch! socket-path id offset limit)
          batches (:batches page) through (:through page)]
      (require! (not= page {:head head :offset offset :error :resnapshot-required})
                :resnapshot-required)
      (require! (and (map? page) (= #{:head :after :through :batches} (set (keys page)))
                     (= head (:head page)) (= after (:after page))
                     (vector? batches) (<= 1 (count batches) limit)
                     (<= (count batches) (- end offset))
                     (or (< (count batches) (- end offset)) (= through head))) :invalid-frame)
      ((:commit-page! replica) page target))))

;; Checkpoint payloads are ASCII wire frames. Restrict each response to
;; half a MiB before the outer projection encoding and metadata.
(def ^:private chunk-size 524288)

(defn count-checkpoint-stream
  "Separate private route for one immutable checkpoint. Provision the
   expected descriptor independently, including its size and digest."
  [{:keys [head bytes digest]}]
  (require! (and (int? bytes) (pos? bytes) (string? digest)
                 (re-matches #"[a-f0-9]{64}" digest)) :invalid-request)
  (a/digest ["datom.count-checkpoint.v1" (count-page-stream head) bytes digest]))

(defn serve-count-checkpoint!
  "Serve one piece of a frozen private checkpoint to an authorized peer."
  [{:keys [expected payload]} listener]
  (let [size (:bytes expected)]
    (serve-frame! listener (count-checkpoint-stream expected)
      (fn [offset n]
        (require! (and (= 1 n) (< offset size) (zero? (mod offset chunk-size))) :invalid-request)
        (let [length (min chunk-size (- size offset))]
          [{:offset offset :data (subs payload offset (+ offset length))} 1])))))

(defn pull-count-checkpoint!
  "Install a private checkpoint into a fresh counts/schema store.
   Verify the complete payload against the trusted descriptor before
   decoding it. The receiver needs memory for the full checkpoint."
  [out token groups expected socket-path limit]
  (let [id (count-checkpoint-stream expected) size (:bytes expected)]
    (loop [offset 0 parts []]
      (if (= offset size)
        (counts/seed! out token groups expected (str/join "" parts) limit)
        (let [piece (fetch! socket-path id offset 1)
              data (:data piece) length (min chunk-size (- size offset))]
          (require! (and (= offset (:offset piece)) (string? data)
                         (= length (ec.data.bytes/size data))) :invalid-frame)
          (recur (+ offset length) (conj parts data)))))))

(defn ack-stream
  "Pin this separate return stream to the mirror certificate. Provision
   the expected importer name and epoch from trusted membership."
  [plan owner epoch]
  (require! (and (string? owner) (re-matches #"[A-Za-z0-9_.-]{1,128}" owner)
                 (int? epoch) (<= 1 epoch 9223372036854775807)) :invalid-member)
  (a/digest ["counts.ack.v1" (:id plan) owner epoch]))

(defn serve-ack!
  "Respond once on the mirror's private listener after local sync."
  [mirror token plan listener]
  (let [stream (ack-stream plan (:owner token) (:epoch token))]
    (serve-frame! listener stream
      (fn [after limit]
        (require! (and (zero? after) (= 1 limit)) :invalid-request)
        [{:stream stream :cursor (sub/mirror-cursor! mirror token plan)} 1]))))

(defn- poll! [plan owner epoch socket-path]
  (let [stream (ack-stream plan owner epoch)
        reply (fetch! socket-path stream 0 1)]
    (require! (and (map? reply) (= #{:stream :cursor} (set (keys reply)))
                   (= stream (:stream reply))) :invalid-frame)
    (:cursor reply)))

(defn confirmed-changes!
  "Poll a pinned mirror once for 1 to 64 private changes covered
   by its reply. The host chooses the endpoint, owner and epoch. Do
   not expose those arguments to callers or fall back on local reads."
  [out plan after owner epoch socket-path limit]
  (require! (and (int? limit) (<= 1 limit 64)) :invalid-request)
  (sub/confirmed-changes! out plan after (poll! plan owner epoch socket-path) limit))

(defn confirmed-replacement!
  "Explicit state reset through a pinned mirror. Check the old cursor
   when retained. Below the retained base, rely on trusted continuity
   across stores. Never use this for event delivery."
  [out plan after owner epoch socket-path]
  (let [ack (poll! plan owner epoch socket-path)]
    (require! (map? ack) :unconfirmed)
    (try
      (sub/confirmed-change! out plan after ack)
      (catch e
        (when-not (= :resnapshot-required (:kind (ex-data e))) (throw e))))
    (sub/replacement plan ack (sub/snapshot! out plan (:position ack)))))

(defn confirmed-change!
  "Poll a pinned mirror for one private change, or nil at the confirmed tip."
  [out plan after owner epoch socket-path]
  (first (confirmed-changes! out plan after owner epoch socket-path 1)))

(defn snapshot-stream [plan]
  (a/digest ["counts.snapshot.v1" (:id plan)]))

(defn serve-snapshot!
  "Serve one private snapshot over a separate authenticated stream."
  [out plan listener]
  (serve-frame! listener (snapshot-stream plan)
    (fn [position limit]
      (require! (= 1 limit) :invalid-request)
      [(sub/snapshot! out plan position) 1])))

(defn pull-snapshot!
  "Initialize an enrolled replacement. The host must independently
   verify the expected cursor before requesting this snapshot."
  [out token plan expected socket-path limit]
  (let [snapshot (fetch! socket-path (snapshot-stream plan) (:position expected) 1)]
    (sub/seed! out token plan expected snapshot limit)))
