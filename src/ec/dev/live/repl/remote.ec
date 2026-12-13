;; Shared client for the namespace prompt and the portable UI prompt.
(ns ^:native ec.dev.live.repl.remote)

(defn- read-chunk [sock timeout-ms]
  (let [r (ec.io.net/recv sock 0 timeout-ms)]
    (if (= :ok (elem r 0)) (elem r 1)
      (throw (str "remote REPL read: " (elem r 1))))))

(defn- read-prompt [sock timeout-ms]
  (let [deadline (+ (ec.lang.time/monotonic) timeout-ms)]
    (loop [chunks []]
      (let [left (- deadline (ec.lang.time/monotonic))]
        (when (<= left 0) (throw "remote REPL prompt timed out"))
        (let [chunks (conj chunks (read-chunk sock left))
              text (str (ec.data.bytes/from-iolist chunks))
              i (ec.str/last-index-of text "\n")
              start (if i (inc i) 0)
              prompt (subs text start)]
          (if (or (= prompt "enchant-ui-repl> ")
                  (and (ec.str/ends-with? prompt "=> ")
                       (not (ec.str/contains? (subs prompt 0 (- (count prompt) 3)) " "))))
            {:ui? (= prompt "enchant-ui-repl> ") :body (ec.str/trim (subs text 0 start))}
            (recur chunks)))))))

(defn request [host port code]
  (when-not (and (integer? port) (< 0 port 65536))
    (throw "remote REPL port must be between 1 and 65535"))
  (let [conn (ec.io.net/connect-tcp host port :raw 3000)]
    (when-not (= :ok (elem conn 0)) (throw (str "remote REPL connect: " (elem conn 1))))
    (let [sock (elem conn 1)]
      (try
        (let [ui? (:ui? (read-prompt sock 3000))
              ;; Print the whole form as data on a single wire line. The reader
              ;; preserves embedded newlines and comments when the peer evaluates it.
              wire (if (and ui? (ec.str/contains? code "\n"))
                     (str "(eval (read-string " (pr-str (str "(do\n" code "\n)")) "))")
                     code)
              sent (ec.io.net/send sock (str wire "\n"))]
          (when-not (= sent :ok) (throw (str "remote REPL write: " sent)))
          (:body (read-prompt sock 15000)))
        (finally (ec.io.net/close sock))))))

(defn value [raw]
  (let [text (if (ec.str/starts-with? raw "=> ") (subs raw 3) raw)]
    (if (empty? text) nil
      (try
        (let [forms (read-string (str "[" text "\n]"))
              v (first forms)]
          (if (and (= 1 (count forms)) (not (symbol? v)) (not (list? v))) v text))
        (catch _ text)))))
