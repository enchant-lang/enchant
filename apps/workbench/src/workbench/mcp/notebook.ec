;; One read-only request format for MCP clients and headless callers.
(ns workbench.mcp.notebook
  (:require [workbench.notebook :as book] [workbench.workspace :as ws]
            [workbench.notebook.witness :as witness] [clojure.string :as str]))

(defn query [source args]
  (let [doc (book/document source) id (get args "cell") c (book/cell doc id)
        op (get {"thread" :thread "thread-last" :thread-last "unthread" :unthread} (get args "operation"))
        act (get args "action")
        addr (when c (ws/address c))]
    (cond
      (and (get args "basis") (not= (:basis doc) (get args "basis"))) {:error :stale}
      (= act "outline")
      {:basis (:basis doc) :commands ws/commands
       :cells (mapv (fn [x] {:address (ws/address x) :id (:id x) :definitions (vec (:defs x))
                              :protected (boolean (or (:frozen? x) (:open? x)))}) (:cells doc))}
      (= act "check") {:basis (:basis doc) :witnesses (witness/run doc)}
      (and (= act "find") op) {:basis (:basis doc) :matches (mapv :address (ws/opportunities doc op))}
      (nil? c) {:error :missing}
      (= act "context") (assoc (ws/context doc id (max 0 (min 16384 (get args "budget" 4096))))
                               :basis (:basis doc))
      (= act "commands") {:basis (:basis doc) :options (ws/choices doc addr)}
      (= act "learn") (ws/learn doc addr (get args "after"))
      (and (= act "trial") op)
      (dissoc (ws/trial source [{:address addr :op op}]) :source)
      :else {:error :invalid-request})))

(defn request [root args]
  (let [file (get args "file")]
    (if (and (string? file) (not (str/starts-with? file "/"))
             (not (some #{".."} (str/split file "/")))
             (or (str/ends-with? file ".ec.org") (str/ends-with? file ".bl.org")))
      (try (query (ec.io.files/read (str root "/" file)) args)
           (catch e {:error :notebook-request-failed :message (str e)}))
      {:error :expected-relative-notebook})))
