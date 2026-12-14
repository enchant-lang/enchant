(ns ec.io.framing.lines
  "Bounded newline framing for nonblocking streams."
  (:require [clojure.edn :as edn]))

(def MAX-LINE (* 32 1024 1024))

(defn- now [] (ec.core.time/monotonic-time :millisecond))

(defn read-some!
  "Whatever bytes arrive first on non-blocking `fd` (raw), or nil on
   close/timeout."
  [fd timeout-ms]
  (let [deadline (+ (now) timeout-ms)]
    (loop []
      (let [ch (ec.unix/read fd 1048576)]
        (cond
          (or (= ch :closed) (= ch :eof)) nil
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
           (and (some? i) (> i MAX-LINE)) :too-large
           (some? i) (or (ec.data.bytes/utf8 (ec.data.bytes/part acc 0 i)) :malformed)
           (> (ec.data.bytes/size acc) MAX-LINE) :too-large
           (>= (now) deadline) :timeout
           :else
           (let [ch (ec.unix/read fd 1048576)]
             (cond
               (or (= ch :closed) (= ch :eof)) :eof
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
