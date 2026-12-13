;; ec/api/relay.ec — one request upstream, its reply streamed back exactly.
;;
;; The caller's credentials never travel: every auth header, cookie,
;; forwarding header and placeholder key is dropped, and the stored
;; credential is attached last. Accept-Encoding is dropped too, so replies
;; arrive uncompressed and can be scrubbed.
;;
;; Commitment: once the first reply byte is written, the request is never
;; replayed — a retry policy (provider plugins) runs only before that point.
(ns ^:native enchant.broker.relay
  (:require [clojure.string :as str]
            [ec.io.api.http :as http]
            [enchant.broker.dlp :as dlp]))

(def DROP-REQUEST
  #{"host" "connection" "keep-alive" "proxy-connection" "proxy-authorization" "te" "trailer"
    "transfer-encoding" "upgrade" "content-length" "expect"
    "x-station-key-ref" "authorization" "x-api-key" "api-key" "x-goog-api-key" "xi-api-key" "private-token"
    "cookie" "forwarded" "x-forwarded-for" "x-forwarded-host" "x-forwarded-proto" "x-real-ip"
    "accept-encoding"})

(def DROP-RESPONSE
  #{"set-cookie" "content-encoding" "content-length" "transfer-encoding" "connection"
    "keep-alive" "strict-transport-security" "alt-svc"})

(def UNION #{"anthropic-beta"})

(defn upstream-headers
  "caller headers − DROP-REQUEST + route headers + credential headers.
   Headers in UNION merge their comma lists instead of replacing."
  [caller route-headers cred-headers]
  (let [base (into {} (remove (fn [[k v]] (or (contains? DROP-REQUEST k) (re-find #"[\r\n]" (str v))))
                              caller))
        lower (fn [m] (into {} (map (fn [[k v]] [(str/lower-case (name k)) (str v)]) m)))
        put (fn [acc [k v]]
              (if (and (contains? UNION k) (get acc k))
                (assoc acc k (str/join "," (distinct (map str/trim (concat (str/split (get acc k) #",")
                                                                            (str/split v #","))))))
                (assoc acc k v)))]
    (reduce put base (concat (lower (or route-headers {})) (lower (or cred-headers {}))))))

(defn- query-string [m]
  (str/join "&" (map (fn [[k v]] (str (URI/encode_www_form (name k)) "=" (URI/encode_www_form (str v)))) m)))

(defn target-url [upstream path query]
  (let [u (str (str/replace upstream #"/+$" "") path)
        qs (query-string (or query {}))]
    (cond (= qs "") u (str/includes? u "?") (str u "&" qs) :else (str u "?" qs))))

(defn- reply-headers [hs]
  (into {} (keep (fn [h]
                   (let [[k v] (if (vector? h) h [(nth (vec h) 0) (nth (vec h) 1)])
                         k (str/lower-case (str k))]
                     (when-not (contains? DROP-RESPONSE k) [k (str v)])))
                 (if (map? hs) (seq hs) hs))))

(defn- hdr-val [x]
  (cond (string? x) x
        (sequential? x) (apply str (map char x))
        :else (str x)))

(defn- norm-list [hs]
  (map (fn [h] (let [h (vec h)] [(hdr-val (nth h 0)) (hdr-val (nth h 1))])) hs))

(defn forward!
  "Send `req` upstream and stream the reply to `fd`.
   req: {:method \"POST\" :url … :headers {} :body bytes}
   → {:status n :bytes-out n :committed bool :error kw?}"
  [fd req secrets timeout-ms]
  (let [r (ec.http/stream-start {:method (str/upper-case (:method req)) :url (:url req)
                                 :headers (:headers req) :body (or (:body req) "")
                                 :timeout-ms timeout-ms})
        rid (cond (and (tuple? r) (= :ok (elem r 0))) (elem r 1)
                  (and (vector? r) (= :ok (first r))) (second r))
        scrub (dlp/scrubber secrets)]
    (if (nil? rid)
      {:status 0 :error :upstream-unreachable :committed false}
      (loop [status nil out 0]
        (receive
          [:http [x :stream_start hs]] :when (= x rid)
          (let [h (reply-headers (norm-list hs))
                st (if (get h "content-range") 206 200)]
            (http/write-head! fd st h)
            (recur st out))
          [:http [x :stream_start hs _]] :when (= x rid)
          (let [h (reply-headers (norm-list hs))
                st (if (get h "content-range") 206 200)]
            (http/write-head! fd st h)
            (recur st out))
          [:http [x :stream chunk]] :when (= x rid)
          (let [b (scrub chunk)]
            (http/write-body! fd b)
            (recur status (+ out (ec.data.bytes/size b))))
          [:http [x :stream_end _]] :when (= x rid)
          (let [b (scrub :end)]
            (http/write-body! fd b)
            {:status status :bytes-out (+ out (ec.data.bytes/size b)) :committed true})
          [:http [x [:error reason]]] :when (= x rid)
          (if status
            {:status status :bytes-out out :committed true :error :upstream-broken}
            {:status 0 :error :upstream-failed :committed false :detail (str reason)})
          [:http [x resp]] :when (= x rid)
          ;; a non-2xx reply arrives whole: [[version status reason] headers body]
          (let [st (nth (vec (nth (vec resp) 0)) 1)
                h (reply-headers (norm-list (nth (vec resp) 1)))
                b0 (nth (vec resp) 2)
                b (ec.data.bytes/concat (scrub b0) (scrub :end))]
            {:status st :headers h :body b :committed false :whole true})
          (after timeout-ms
            (do (ec.http/stream-cancel rid)
                (if status
                  {:status status :bytes-out out :committed true :error :timeout}
                  {:status 0 :error :timeout :committed false}))))))))

(defn deliver-whole!
  "Write a reply that arrived whole (non-2xx, not yet committed)."
  [fd r]
  (http/write-head! fd (:status r) (:headers r))
  (http/write-body! fd (:body r))
  (ec.data.bytes/size (:body r)))
