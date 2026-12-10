;; Enchant Portable UI — Standalone Zero-Dep Live UI REPL Client (`ec.ui.repl-client`).
;;
;; Connects to any running GUI / TUI / Web app launched with `--repl-port N`
;; (default `127.0.0.1:7888`) and evaluates expressions synchronously — ideal
;; for Enchant MCP (`enchant_probe`) or CLI scripting.
(ns ec.ui.repl-client
  (:require [clojure.string :as str]))

(defn eval!
  "Send `code` to the live UI REPL server on `host`:`port` and return the result string."
  ([code] (eval! "127.0.0.1" 7888 code))
  ([port code] (eval! "127.0.0.1" port code))
  ([host port code]
   (let [fd (ec.tcp/connect host (int port))]
     (try
       ;; Drain initial prompt
       (ec.pty/poll [] [fd] 150)
       (ec.unix/read fd 1024)
       ;; Send single-line wire command
       (let [wire (str (str/replace (str code) "\n" " ") "\n")]
         (ec.unix/write fd wire))
       (loop [acc "" tries 0]
         (if (or (str/ends-with? acc "enchant-ui-repl> ") (>= tries 50))
           (str/trim (str/replace acc "enchant-ui-repl> " ""))
           (do
             (ec.pty/poll [] [fd] 100)
             (let [chunk (ec.unix/read fd 16384)]
               (if (and (string? chunk) (not (empty? chunk)))
                 (recur (str acc chunk) tries)
                 (recur acc (inc tries)))))))
       (finally
         (try (ec.unix/close fd) (catch _ nil)))))))
