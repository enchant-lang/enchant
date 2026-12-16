(ns datom.codec.safe-edn
  "Hardened, size-bounded, depth-bounded, data-only EDN decoder for untrusted
   wire payloads, persisted checkpoints, process state, and webhook bodies.

   Fail-closed guards applied BEFORE and AFTER reading:
     - Byte size bound (`:max-bytes`, default 4 MiB)
     - Rejects reader-eval (`#=`), var-quote (`#'`), anonymous fn (`#(`), and
       arbitrary tagged literals unless explicitly allowlisted
     - Structural nesting depth bound (`:max-depth`, default 64)
     - Verifies the decoded tree contains ONLY pure immutable data values."
  (:require [clojure.string :as str]))

(def default-max-bytes 4194304) ;; 4 MiB
(def default-max-depth 64)

(defn- scan-unsafe-dispatch
  "Scan raw EDN string outside string literals for unsafe reader dispatch forms
   (`#=`, `#'`, `#(`, `#_`, unknown `#tag`)."
  [s]
  (let [n (count s)]
    (loop [i 0 in-str? false esc? false in-comment? false depth 0 max-d 0]
      (if (>= i n)
        {:max-depth max-d :unsafe nil}
        (let [ch (subs s i (inc i))]
          (cond
            in-comment?
            (recur (inc i) false false (not= ch "\n") depth max-d)

            in-str?
            (cond
              esc? (recur (inc i) true false false depth max-d)
              (= ch "\\") (recur (inc i) true true false depth max-d)
              (= ch "\"") (recur (inc i) false false false depth max-d)
              :else (recur (inc i) true false false depth max-d))

            (= ch ";")
            (recur (inc i) false false true depth max-d)

            (= ch "\"")
            (recur (inc i) true false false depth max-d)

            (or (= ch "(") (= ch "[") (= ch "{"))
            (let [d2 (inc depth)]
              (recur (inc i) false false false d2 (max max-d d2)))

            (or (= ch ")") (= ch "]") (= ch "}"))
            (recur (inc i) false false false (max 0 (dec depth)) max-d)

            (= ch "#")
            (let [nxt (when (< (inc i) n) (subs s (inc i) (+ i 2)))]
              (cond
                (= nxt "{") ;; set literal #{...} is safe data
                (let [d2 (inc depth)]
                  (recur (+ i 2) false false false d2 (max max-d d2)))

                (or (= nxt "=") (= nxt "'") (= nxt "(") (= nxt "_") (= nxt "?"))
                {:max-depth max-d :unsafe (str "#" nxt) :pos i}

                :else
                {:max-depth max-d :unsafe (str "#" (or nxt "")) :pos i}))

            :else
            (recur (inc i) false false false depth max-d)))))))

(defn- pure-data? [v depth max-depth]
  (when (> depth max-depth)
    (throw (ex-info "EDN payload exceeds maximum nesting depth"
                    {:kind :edn-depth-exceeded :max-depth max-depth})))
  (cond
    (or (nil? v) (boolean? v) (int? v) (float? v) (string? v) (keyword? v) (symbol? v))
    true

    (vector? v)
    (every? #(pure-data? % (inc depth) max-depth) v)

    (set? v)
    (every? #(pure-data? % (inc depth) max-depth) v)

    (map? v)
    (every? (fn [[k val]]
              (and (pure-data? k (inc depth) max-depth)
                   (pure-data? val (inc depth) max-depth)))
            v)

    (list? v)
    (every? #(pure-data? % (inc depth) max-depth) v)

    :else false))

(defn decode
  "Safely decode a data-only EDN string `s`. Throws typed `ex-info` on:
     :edn-too-large      — byte length exceeds `:max-bytes`
     :edn-unsafe-reader  — forbidden `#=` / `#'` / `#(` / tagged literal
     :edn-depth-exceeded — nesting depth exceeds `:max-depth`
     :edn-invalid        — malformed EDN or non-data value"
  ([s] (decode s {}))
  ([s opts]
   (when-not (string? s)
     (throw (ex-info "safe-edn/decode expects a string" {:kind :edn-invalid})))
   (let [max-bytes (or (:max-bytes opts) default-max-bytes)
         max-depth (or (:max-depth opts) default-max-depth)
         sz (ec.data.bytes/size s)]
     (when (> sz max-bytes)
       (throw (ex-info (str "EDN payload exceeds byte limit (" sz " > " max-bytes ")")
                       {:kind :edn-too-large :bytes sz :limit max-bytes})))
     (let [{:keys [max-depth-seen unsafe] :as scan} (scan-unsafe-dispatch s)]
       (when unsafe
         (throw (ex-info (str "Forbidden EDN reader dispatch: " unsafe)
                         {:kind :edn-unsafe-reader :dispatch unsafe :pos (:pos scan)})))
       (when (> (:max-depth scan) max-depth)
         (throw (ex-info (str "EDN nesting depth exceeded (" (:max-depth scan) " > " max-depth ")")
                         {:kind :edn-depth-exceeded :depth (:max-depth scan) :limit max-depth})))
       (let [val (try
                   (read-string s)
                   (catch e
                     (throw (ex-info (str "Malformed EDN: " (ex-message e))
                                     {:kind :edn-invalid}))))]
         (when-not (pure-data? val 0 max-depth)
           (throw (ex-info "Decoded EDN contains non-data value" {:kind :edn-invalid})))
         val)))))

(defn encode
  "Encode pure data `v` to canonical EDN string after checking data purity."
  ([v] (encode v {}))
  ([v opts]
   (let [max-depth (or (:max-depth opts) default-max-depth)]
     (when-not (pure-data? v 0 max-depth)
       (throw (ex-info "Cannot encode non-data value with safe-edn" {:kind :edn-invalid})))
     (pr-str v))))
