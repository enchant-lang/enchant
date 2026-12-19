;; dev.mcp.workbench.daemon — Shared Warm Unix-Socket Workbench Daemon & Auto-Attach Proxy.
;;
;; Keeps ONE warm Workbench MCP server (ECR2 Datom DB, loaded Tree-sitter grammars,
;; and warm LSP pool) resident on `.enchant/workbench.sock` so multiple agents or
;; CLI invocations share instant ~5ms queries with zero WAL lock contention.
;;
;; Uses request-per-connection JSON-RPC lines over `ec.io.net/{listen-unix, connect-unix}`
;; (zero Rust plumbing, zero multi-client head-of-line blocking).

(ns ^:native dev.mcp.workbench.daemon
  "Pure-Enchant Unix-socket shared warm Workbench daemon and transparent stdio proxy."
  (:require [clojure.string :as str]))

(defn default-socket-path [root]
  (let [r (ec.io.files/expand-path (or root ".") (ec.sys/cwd))]
    (str r "/.enchant/workbench.sock")))

(defn- unwrap-ok [res label]
  (if (and (tuple? res) (= (elem res 0) :ok))
    (elem res 1)
    (throw (ex-info (str label ": " (pr-str res)) {:result res}))))

(defn- read-line-sock [sock timeout-ms]
  (let [r (ec.io.net/recv sock 0 (or timeout-ms 120000))]
    (when (and (tuple? r) (= (elem r 0) :ok))
      (let [raw (elem r 1)
            s (if (string? raw) raw (ec.str/from-unicode raw))]
        (ec.str/trim-right s)))))

(defn rpc-line
  "Send one raw JSON-RPC line to a running Workbench daemon at `sock-path` and
   return the raw JSON-RPC response line (or `nil` for notifications)."
  ([sock-path line] (rpc-line sock-path line 120000))
  ([sock-path line timeout-ms]
   (let [sock (unwrap-ok (ec.io.net/connect-unix sock-path :line) "connect-unix")]
     (try
       (ec.io.net/send sock (str line "\n"))
       (let [reply (read-line-sock sock timeout-ms)]
         (when (and (string? reply) (> (count reply) 0))
           reply))
       (finally
         (try (ec.io.net/close sock) (catch _ nil)))))))

(defn daemon-alive?
  "Return true if a healthy Workbench daemon is responding on `sock-path`."
  [sock-path]
  (if-not (and (string? sock-path) (seq sock-path) (ec.io.files/exists? sock-path))
    false
    (try
      (let [resp (rpc-line sock-path "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"ping\"}" 1500)
            decoded (when resp (ec.data.json/decode resp))]
        (and (map? decoded) (= 0 (get decoded "id")) (contains? decoded "result")))
      (catch _ false))))

(defn stop-daemon!
  "Request clean shutdown (including ECR2 checkpoint) of the daemon at `sock-path`."
  [sock-path]
  (try
    (let [resp (rpc-line sock-path "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"workbench/shutdown\"}" 5000)]
      (if resp (ec.data.json/decode resp) {:ok true}))
    (catch e
      {:ok false :error (str e)})))

(defn serve-daemon!
  "Host a warm Workbench MCP server on Unix socket `sock-path`.
   `handle-fn` is `(fn [json-line] -> response-line-or-nil)`.
   `close-fn` is `(fn [] ...)` called on clean shutdown."
  [sock-path handle-fn close-fn]
  (ec.io.files/mkdir-p (ec.io.path/dirname sock-path))
  (when (ec.io.files/exists? sock-path)
    (try (ec.io.files/rm sock-path) (catch _ nil)))
  (let [srv (unwrap-ok (ec.io.net/listen-unix sock-path :line) "listen-unix")
        stop (atom false)]
    (try
      (loop []
        (when-not @stop
          (let [acc (try (ec.io.net/accept srv) (catch _ nil))
                conn (when (and (tuple? acc) (= (elem acc 0) :ok)) (elem acc 1))]
            (when conn
              (try
                (let [line (read-line-sock conn 30000)]
                  (when (and (string? line) (> (count (str/trim line)) 0))
                    (let [trimmed (str/trim line)
                          req (try (ec.data.json/decode trimmed) (catch _ nil))
                          method (when (map? req) (get req "method"))
                          id (when (map? req) (get req "id"))]
                      (if (= method "workbench/shutdown")
                        (do
                          (reset! stop true)
                          (ec.io.net/send conn
                                          (str (ec.data.json/encode
                                                {"jsonrpc" "2.0"
                                                 "id" id
                                                 "result" {"ok" true "stopping" true}})
                                               "\n")))
                        (let [out (try
                                    (handle-fn trimmed)
                                    (catch e
                                      (ec.data.json/encode
                                       {"jsonrpc" "2.0"
                                        "id" id
                                        "error" {"code" -32603 "message" (str e)}})))]
                          (if (some? out)
                            (ec.io.net/send conn (str out "\n"))
                            (ec.io.net/send conn "\n")))))))
                (catch e
                  (try
                    (ec.io.net/send conn
                                    (str (ec.data.json/encode
                                          {"jsonrpc" "2.0"
                                           "id" nil
                                           "error" {"code" -32700 "message" (str e)}})
                                         "\n"))
                    (catch _ nil)))
                (finally
                  (try (ec.io.net/close conn) (catch _ nil))))))
          (recur)))
      (finally
        (try (ec.io.net/close srv) (catch _ nil))
        (when (ec.io.files/exists? sock-path)
          (try (ec.io.files/rm sock-path) (catch _ nil)))
        (when close-fn
          (try (close-fn) (catch _ nil)))))))

(defn proxy-stdio!
  "Proxy MCP JSON-RPC 2.0 stdio lines to an already-running warm daemon at `sock-path`."
  [sock-path]
  (loop []
    (let [line (ec.io/read-line)]
      (when (and (string? line) (not= line :eof))
        (let [trimmed (ec.str/trim line)]
          (when (> (count trimmed) 0)
            (let [out (try
                        (rpc-line sock-path trimmed 120000)
                        (catch e
                          (let [req (try (ec.data.json/decode trimmed) (catch _ nil))
                                id (when (map? req) (get req "id"))]
                            (ec.data.json/encode
                             {"jsonrpc" "2.0"
                              "id" id
                              "error" {"code" -32000 "message" (str "workbench daemon error: " e)}}))))]
              (when (and (string? out) (> (count out) 0))
                (println out)))))
        (recur)))))
