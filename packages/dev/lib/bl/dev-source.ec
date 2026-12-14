;; One-file reader checks and an outline. Never evaluate source or discover a tree.
(ns bl.dev-source
  (:require [bl.util :as u] [reader-node :as node] [runtime.activity :as activity]
            [data.provenance :as provenance] [data.single-flight :as flight]))

(def max-bytes 65536)
(def max-items 32)
(def definition-heads #{"def" "defn" "defn-" "defmacro" "defmulti" "defprotocol" "defrecord" "deftype"})

(defn- definition [form]
  (let [bare (node/node-form form)]
    (when (= :list (node/node-tag bare))
      (let [[op arg] (node/node-items bare)]
        (when (and (= :symbol (node/node-tag op))
                   (contains? definition-heads (node/node-name op))
                   (= :symbol (node/node-tag (node/node-form arg))))
          {:name (node/node-name (node/node-form arg)) :line (:line (node/node-pos form))})))))

(defn- outline [forms]
  (let [[namespace requires] (BeamLisp.SourceGraph/header*-nodes forms)
        definitions (vec (keep definition forms))
        repeated (->> definitions (map :name) frequencies (filter #(> (second %) 1)) (map first) sort)]
    {:namespace namespace :definitions (count definitions) :symbols (vec (take max-items definitions))
     :imports (count requires) :requires (vec (take max-items requires))
     :repeat-count (count repeated) :repeated (vec (take max-items repeated))}))

(defn- summary [src]
  (let [parsed (BeamLisp.Ns.Reader/read src {:diagnostics :collect})]
    (if-let [error (:error parsed)]
      {:error (select-keys error [:line :col :msg])}
      (outline (:ok parsed)))))

(defn inspect-source
  "Read and outline one source buffer. Tools share one exact parsed summary."
  [mode path src]
  (when-not (and (string? src) (<= (ec.str/byte-size src) max-bytes))
    (throw (ex-info "Quick tools read at most 64 KiB from one source" {})))
  (let [digest (Base/encode16 (crypto/hash :sha256 src) (list (tuple :case :lower)))
        namespaces ["bl.dev-source" "reader" "reader-node" "diag"]]
    (activity/with-operation mode {:subject (or path "Document") :path path :source digest}
      (fn []
        (let [revision (provenance/namespace-revision namespaces)
              _ (activity/evidence! revision namespaces)
              result (flight/value :bl.dev-source.summary digest revision #(summary src))]
          (when-let [error (:error result)]
            (activity/source-line! (:line error))
            (throw (ex-info (:msg error) error)))
          (activity/note! (if (= mode :quick-check)
                            {:repeated (:repeat-count result)}
                            {:definitions (:definitions result) :imports (:imports result)}))
          result)))))

(defn- read-bounded [path]
  (when-not (and (= ".bl" (Path/extname path)) (File/regular? path))
    (throw (ex-info "Quick tools need a regular .bl file" {})))
  (let [bytes (File/open! path (list :read :binary) #(IO/binread % (inc max-bytes)))]
    (cond
      (= :eof bytes) ""
      (not (and (string? bytes) (<= (ec.str/byte-size bytes) max-bytes)))
      (throw (ex-info "Quick tools read at most 64 KiB from one source" {}))
      (String/starts_with? bytes "#!") (let [lines (String/split bytes "\n" (list (tuple :parts 2)))]
                                      (if (second lines) (str "\n" (second lines)) ""))
      :else bytes)))

(defn- remember [entries relative digest]
  (vec (take 64 (cons [relative digest] (remove #(= relative (first %)) entries)))))

(defn watch! [root directory reader]
  (let [seen (atom [])
        saved (fn [path]
                (let [relative (Path/relative_to path root)]
                  (when (and (= ".bl" (Path/extname path)) (activity/location relative)
                             (not-any? #(String/starts_with? % ".") (Path/split relative)))
                    (if (File/regular? path)
                      (try
                        (let [src (read-bounded path) digest (sha256-hex src)]
                          (when-not (some #{[relative digest]} @seen)
                            (try (activity/with-reader reader #(inspect-source :quick-check relative src))
                              (finally (swap! seen remember relative digest)))))
                        (catch _ nil))
                      (swap! seen #(vec (remove (fn [item] (= relative (first item))) %))))))
                {:status :checked})]
    (BeamLisp.ReloadWatcher/start_link
      (u/kw [:name (tuple :global (tuple :dev-source (ec.system.process/make-ref)))]
            [:dirs (list directory)] [:on_save saved]))))

(defn- show-summary [mode result]
  (if (= :quick-check mode)
    (str "Source reads · " (:repeat-count result) " repeated definitions"
         (when (seq (:repeated result)) (str "\n" (join ", " (:repeated result)))))
    (str (or (:namespace result) "Script") " · " (:definitions result) " definitions · " (:imports result) " imports"
         (when (seq (:symbols result))
           (str "\n" (join "\n" (map #(str (:line % "-") "  " (:name %)) (:symbols result)))))
         (when (seq (:requires result)) (str "\nImports: " (join ", " (:requires result)))))))

(defn- command [mode args st]
  (if (or (not= 1 (count args)) (some #(get st %) [:fix :update :changed :install-hook]))
    (u/usage-error (if (= mode :quick-check) "usage: bl check --quick FILE [--json]" "usage: bl codebase FILE [--json]"))
    (let [path (u/resolve (first args))]
      (try
        (let [result (activity/with-cli #(inspect-source mode (u/rel-path path) (read-bounded path)))]
          (u/emit st result #(show-summary mode %))
          0)
        (catch e (u/io-err (str (u/rel-path path) ": " (ex-message e))) 1)))))

(defn check [args st] (command :quick-check args st))
(defn run [args st] (command :outline args st))
