;; ec/api/dlp.ec — secrets do not leave, and our own never come back.
;;
;; Egress: a request body is scanned for well-known secret shapes and for
;; the exact secrets this broker holds. A route's `:dlp` decides: `:redact`
;; replaces them, `:block` refuses the request (422). Bodies that are not
;; text (audio, images) are only checked for exact secrets, byte-exact.
;;
;; Ingress: replies are scrubbed of the broker's own secrets. A streamed
;; reply keeps a tail of (longest secret − 1) bytes back between chunks, so a
;; secret split across two chunks is still caught.
(ns ^:native enchant.broker.dlp
  (:require [clojure.string :as str]))

(def MARK "[REDACTED]")

;; Compiled once, eagerly.
(def PATTERNS
  [[:anthropic #"sk-ant-[A-Za-z0-9_\-]{20,}"]
   [:openai #"sk-(proj-)?[A-Za-z0-9_\-]{20,}"]
   [:github #"(gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{40,})"]
   [:aws #"AKIA[0-9A-Z]{16}"]
   [:slack #"xox[abprs]-[A-Za-z0-9\-]{10,}"]
   [:private-key #"-----BEGIN [A-Z ]*PRIVATE KEY-----"]])

(defn- exact-scan
  "→ [bytes hits] with every exact secret (≥ 8 bytes) replaced."
  [bytes secrets]
  (reduce (fn [[b n] s]
            (if (and (string? s) (>= (count s) 8) (some? (ec.data.bytes/index-of b s)))
              [(ec.data.bytes/replace-all b s MARK) (inc n)]
              [b n]))
          [bytes 0] secrets))

(defn scan
  "→ {:body bytes :hits n :kinds #{…}} for an outgoing body."
  [bytes secrets]
  (let [[b n] (exact-scan bytes secrets)
        text (ec.data.bytes/utf8 b)]
    (if (nil? text)
      {:body b :hits n :kinds (if (pos? n) #{:exact} #{})}
      (let [[t hits kinds] (reduce (fn [[t h k] [kind re]]
                                     (if (re-find re t)
                                       [(str/replace t re MARK) (inc h) (conj k kind)]
                                       [t h k]))
                                   [text n (if (pos? n) #{:exact} #{})] PATTERNS)]
        {:body t :hits hits :kinds kinds}))))

(defn scrubber
  "A stateful scrubber for one streamed reply: (step chunk) → bytes to send
   now; (step :end) → the held-back tail."
  [secrets]
  (let [secrets (vec (filter #(and (string? %) (>= (count %) 8)) secrets))
        keep-n (max 0 (dec (reduce max 0 (map ec.data.bytes/size secrets))))
        tail (atom "")]
    (fn [chunk]
      (if (= chunk :end)
        (let [t @tail] (reset! tail "") (first (exact-scan t secrets)))
        (let [buf (first (exact-scan (ec.data.bytes/concat @tail chunk) secrets))
              n (ec.data.bytes/size buf)
              cut (max 0 (- n keep-n))]
          (reset! tail (ec.data.bytes/part buf cut (- n cut)))
          (ec.data.bytes/part buf 0 cut))))))
