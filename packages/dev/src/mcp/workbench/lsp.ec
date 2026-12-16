;; dev.mcp.workbench.lsp — Warm Persistent LSP Stdio Client for Polyglot Workbenches.
;;
;; Speaks standard `Content-Length:` JSON-RPC 2.0 over `ec.kvm/spawn` pipes to
;; any installed LSP server (`typescript-language-server`, `rust-analyzer`,
;; `pyright`, `gopls`, `clangd`, or Enchant's own `ec lsp`).
;;
;; Keeps one warm session per `(root, argv)`, tracks document versions
;; (`didOpen` -> `didChange`), captures `textDocument/publishDiagnostics`, and
;; exposes `sync-and-symbols!`, `references!`, and `hover!`.

(ns ^:native dev.mcp.workbench.lsp
  "Warm persistent LSP stdio client capturing symbols, diagnostics, references, and hover."
  (:require [clojure.edn :as edn]
            [clojure.string :as str]))

(defn- lsp-frame [msg-map]
  (let [body (ec.data.json/encode msg-map)
        hdr (str "Content-Length: " (ec.str/byte-size body) "\r\n\r\n")]
    (ec.data.bytes/pack [:bytes (str hdr body)])))

(defn- try-parse-frame [buf]
  (let [sep (str/index-of buf "\r\n\r\n")]
    (when sep
      (let [hdr (subs buf 0 sep)
            m (re-find #"(?i)Content-Length:\s*(\d+)" hdr)
            clen (when m (edn/read-string (second m)))
            rest-str (subs buf (+ sep 4))]
        (when (and (int? clen) (>= (ec.str/byte-size rest-str) clen))
          (let [all-b (ec.data.bytes/pack [:bytes rest-str])
                frame-b (ec.data.bytes/part all-b 0 clen)
                tail-b (ec.data.bytes/part all-b clen (- (ec.data.bytes/size all-b) clen))]
            {:msg (ec.data.json/decode (ec.data.bytes/to-string frame-b))
             :rest (ec.data.bytes/to-string tail-b)}))))))

(defn- record-notification! [sess msg]
  (when (= "textDocument/publishDiagnostics" (get msg "method"))
    (let [params (or (get msg "params") {})
          uri (str (or (get params "uri") ""))
          diags (or (get params "diagnostics") [])]
      (when (seq uri)
        (swap! (:diagnostics sess) assoc uri diags)))))

(defn- read-until! [sess target-id timeout-ms]
  (let [out-fd (:out sess)
        buf-atom (:buf sess)
        end (+ (ec.kvm/mono-ns) (* (or timeout-ms 5000) 1000000))]
    (loop []
      (if-let [parsed (try-parse-frame @buf-atom)]
        (do
          (reset! buf-atom (:rest parsed))
          (let [msg (:msg parsed)]
            (if (and (some? target-id) (= target-id (get msg "id")))
              {:ok true :msg msg}
              (do (record-notification! sess msg) (recur)))))
        (if (> (ec.kvm/mono-ns) end)
          {:ok false :error :lsp-timeout}
          (do
            (ec.os/poll [out-fd] 15)
            (let [b (try (ec.kvm/read-nb out-fd 65536) (catch _ :eof))]
              (cond
                (= b :eof) (do (reset! (:alive? sess) false) {:ok false :error :lsp-eof})
                (pos? (count b)) (do (swap! buf-atom str (ec.data.bytes/to-string b)) (recur))
                :else (recur)))))))))

(defn- drain-notifications! [sess wait-ms]
  (let [out-fd (:out sess)
        buf-atom (:buf sess)
        end (+ (ec.kvm/mono-ns) (* (or wait-ms 80) 1000000))]
    (loop []
      (if-let [parsed (try-parse-frame @buf-atom)]
        (do
          (reset! buf-atom (:rest parsed))
          (record-notification! sess (:msg parsed))
          (recur))
        (when (< (ec.kvm/mono-ns) end)
          (ec.os/poll [out-fd] 15)
          (let [b (try (ec.kvm/read-nb out-fd 65536) (catch _ :eof))]
            (when (and (not= b :eof) (pos? (count b)))
              (swap! buf-atom str (ec.data.bytes/to-string b))
              (recur))))))))

(defn- send-msg! [sess msg]
  (ec.kvm/write (:in sess) (lsp-frame msg)))

(defn- request! [sess method params timeout-ms]
  (let [rid (swap! (:req-id sess) inc)]
    (send-msg! sess {"jsonrpc" "2.0" "id" rid "method" method "params" params})
    (read-until! sess rid timeout-ms)))

(defn close-session!
  "Gracefully shut down a warm LSP session and reap its child process."
  [sess]
  (when sess
    (when @(:alive? sess)
      (try
        (send-msg! sess {"jsonrpc" "2.0" "id" (swap! (:req-id sess) inc) "method" "shutdown" "params" nil})
        (send-msg! sess {"jsonrpc" "2.0" "method" "exit" "params" nil})
        (ec.os/poll [] 20)
        (catch _ nil))
      (try (ec.kvm/kill-tree (:pid sess) 9) (catch _ nil)))
    (try (ec.kvm/close (:in sess)) (catch _ nil))
    (try (ec.kvm/close (:out sess)) (catch _ nil))
    (reset! (:alive? sess) false))
  :ok)

(defn close-all!
  "Close every warm LSP session stored in `pool-atom`."
  [pool-atom]
  (doseq [[_ sess] (seq @pool-atom)]
    (close-session! sess))
  (reset! pool-atom {})
  :ok)

(defn ensure-session!
  "Return an initialized warm LSP session for `argv` in `root`, reusing an
   existing live session in `pool-atom` when available."
  [pool-atom root argv]
  (let [cmd (mapv str argv)
        existing (get @pool-atom cmd)]
    (if (and existing @(:alive? existing))
      existing
      (let [[pid in-fd out-fd] (ec.kvm/spawn cmd)
            root-abs (ec.io.files/expand-path (or root ".") (ec.sys/cwd))
            sess {:argv cmd :root root-abs :pid pid :in in-fd :out out-fd
                  :buf (atom "") :req-id (atom 0) :alive? (atom true)
                  :docs (atom {}) :diagnostics (atom {})}]
        (try
          (let [init-r (request! sess "initialize"
                                 {"processId" nil
                                  "rootUri" (str "file://" root-abs)
                                  "capabilities" {"textDocument" {"publishDiagnostics" {}}}}
                                 6000)]
            (when-not (:ok init-r)
              (throw (ex-info (str "LSP initialize failed: " (:error init-r)) init-r)))
            (send-msg! sess {"jsonrpc" "2.0" "method" "initialized" "params" {}})
            (swap! pool-atom assoc cmd sess)
            sess)
          (catch e
            (close-session! sess)
            (throw e)))))))

(defn sync-document!
  "Send `textDocument/didOpen` or `textDocument/didChange` for `abs-file`."
  [sess abs-file lang src]
  (let [uri (str "file://" abs-file)
        prev (get @(:docs sess) uri)]
    (if prev
      (let [ver (inc prev)]
        (swap! (:docs sess) assoc uri ver)
        (send-msg! sess {"jsonrpc" "2.0"
                         "method" "textDocument/didChange"
                         "params" {"textDocument" {"uri" uri "version" ver}
                                   "contentChanges" [{"text" src}]}}))
      (do
        (swap! (:docs sess) assoc uri 1)
        (send-msg! sess {"jsonrpc" "2.0"
                         "method" "textDocument/didOpen"
                         "params" {"textDocument" {"uri" uri
                                                   "languageId" (name lang)
                                                   "version" 1
                                                   "text" src}}})))
    uri))

(defn- lsp-kind->str [k]
  (case k
    1 "file" 2 "module" 3 "namespace" 5 "class" 6 "method" 7 "property"
    8 "field" 9 "constructor" 10 "enum" 11 "interface" 12 "function"
    13 "variable" 14 "constant" 23 "struct" (str "sym-" k)))

(defn- severity->str [s]
  (case s 1 "error" 2 "warning" 3 "info" 4 "hint" "info"))

(defn- flatten-symbols [syms rel-file lang file-basis]
  (let [out (atom [])]
    (letfn [(walk [xs]
              (doseq [s xs]
                (let [nm (str (or (get s "name") ""))
                      rng (or (get s "range") (get-in s ["location" "range"]))
                      ln (inc (or (get-in rng ["start" "line"]) 0))
                      kind (lsp-kind->str (get s "kind"))]
                  (when (seq nm)
                    (swap! out conj {:file rel-file :lang (name lang) :name nm :kind kind
                                     :line ln :start 0 :end 0 :basis file-basis :source "lsp"}))
                  (when (vector? (get s "children"))
                    (walk (get s "children"))))))]
      (walk (or syms []))
      @out)))

(defn- normalize-diagnostics [diags rel-file]
  (mapv (fn [d]
          (let [ln (inc (or (get-in d ["range" "start" "line"]) 0))
                col (inc (or (get-in d ["range" "start" "character"]) 0))
                sev (severity->str (get d "severity"))
                msg (str (or (get d "message") ""))
                src (str (or (get d "source") "lsp"))]
            {:file rel-file :line ln :col col :severity sev :message msg :source src}))
        (or diags [])))

(defn sync-and-symbols!
  "Sync `abs-file` to the warm LSP session, query `textDocument/documentSymbol`,
   and return both extracted symbols and latest `publishDiagnostics`."
  [pool-atom root argv abs-file rel-file lang file-basis src]
  (let [sess (ensure-session! pool-atom root argv)
        uri (sync-document! sess abs-file lang src)
        sym-r (request! sess "textDocument/documentSymbol" {"textDocument" {"uri" uri}} 5000)]
    (drain-notifications! sess 60)
    (if (:ok sym-r)
      {:ok true
       :source "lsp"
       :warm? true
       :symbols (flatten-symbols (get (:msg sym-r) "result") rel-file lang file-basis)
       :diagnostics (normalize-diagnostics (get @(:diagnostics sess) uri) rel-file)}
      {:ok false :error (str (:error sym-r))})))

(defn references!
  "Query `textDocument/references` at 1-based `line` and 0-based `character`."
  [pool-atom root argv abs-file lang src line character]
  (let [sess (ensure-session! pool-atom root argv)
        uri (sync-document! sess abs-file lang src)
        res (request! sess "textDocument/references"
                      {"textDocument" {"uri" uri}
                       "position" {"line" (max 0 (dec (or line 1)))
                                   "character" (max 0 (or character 0))}
                       "context" {"includeDeclaration" true}}
                      5000)]
    (if (:ok res)
      (let [root-prefix (str "file://" (:root sess) "/")
            locs (mapv (fn [loc]
                         (let [u (str (or (get loc "uri") ""))
                               f (if (str/starts-with? u root-prefix)
                                   (subs u (count root-prefix))
                                   (str/replace u #"^file://" ""))
                               ln (inc (or (get-in loc ["range" "start" "line"]) 0))
                               col (or (get-in loc ["range" "start" "character"]) 0)]
                           {:file f :line ln :col col}))
                       (or (get (:msg res) "result") []))]
        {:ok true :count (count locs) :references locs})
      {:ok false :error (str (:error res))})))

(defn hover!
  "Query `textDocument/hover` at 1-based `line` and 0-based `character`."
  [pool-atom root argv abs-file lang src line character]
  (let [sess (ensure-session! pool-atom root argv)
        uri (sync-document! sess abs-file lang src)
        res (request! sess "textDocument/hover"
                      {"textDocument" {"uri" uri}
                       "position" {"line" (max 0 (dec (or line 1)))
                                   "character" (max 0 (or character 0))}}
                      5000)]
    (if (:ok res)
      (let [contents (get-in (:msg res) ["result" "contents"])
            text (cond
                   (string? contents) contents
                   (map? contents) (str (or (get contents "value") ""))
                   (vector? contents) (str/join "\n" (map #(if (map? %) (get % "value") (str %)) contents))
                   :else nil)]
        {:ok true :hover text})
      {:ok false :error (str (:error res))})))
