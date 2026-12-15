(ns dev.review.internal.main
  (:require [datom :as d] [datom.store.ec :as disk] [dev.review :as review]
            [dev.build.jobs.cli :as flags] [dev.mcp.notebook :as notebook]))

(defn- commands [file cell]
  (notebook/query (ec.io.files/read file) {"action" "commands" "cell" cell}))

(defn- proposal [file cell op]
  (let [{:keys [basis options error]} (commands file cell)
        edit (some #(when (= op (name (:op %))) %) options)]
    (when-not edit (throw (or error "Operation unavailable. See ec review commands FILE CELL.")))
    {:basis basis :edits [(select-keys edit [:address :op])]}))

(defn- request [c [verb id & args] {:keys [at by]}]
  (let [q (review/view (d/db c) id)
        [arg cell op] args
        choice (get {"approve" :approve "abandon" :abandon "revise" :revise} arg)]
    (cond
      (and (= verb "run") (= 3 (count args)) (not at) (not by))
      (review/run! c {:id id :file arg :proposal (proposal arg cell op)})
      (nil? q) {:error :unknown-review}
      (and (= verb "run") (empty? args) (not at) (not by)) (review/run! c {:id id})
      (and (= verb "show") (empty? args) (not at) (not by)) q
      (and (contains? #{"answer" "preview"} verb) choice
           (= (count args) (if (= :revise choice) 3 1)))
      (if (and at (= at (:token q)))
        ((if (= verb "preview") review/preview review/answer!) c q
          {:choice choice :by by
           :proposal (when (= :revise choice) (proposal (:file q) cell op))})
        {:error :stale-decision})
      :else {:error :usage})))

(defn- execute [argv]
  (let [[words opts] (split-with #(not (starts-with? % "--")) (remove #{"--json"} argv))
        [verb id cell] words
        parsed (flags/parse-args opts {"--dir" {:key :dir :type :string}
                                      "--at" {:key :at :type :string} "--by" {:key :by :type :string}})
        args (get-in parsed [:ok :args])
        dir (get args :dir ".enchant/reviews")]
    (cond
      (:error parsed) parsed
      (or (not id) (seq (get-in parsed [:ok :verb]))) {:error :usage}
      (and (= verb "commands") (= 3 (count words)) (empty? args)) (commands id cell)
      (not (contains? #{"show" "run" "answer" "preview"} verb)) {:error :usage}
      (and (not (ec.io.files/exists? dir)) (not= verb "run")) {:error :unknown-review}
      :else (let [c (d/connect-with (disk/open dir))]
              (try (request c words args) (finally (d/close! c)))))))

(defn- display [preview? {:keys [id status error target options candidate choices token objection]}]
  (when preview? (println "Preview only. No decision saved."))
  (when id (println id (name status) target))
  (when (and options (empty? options)) (println "No structural commands available for this cell."))
  (when (and candidate (not (:edits candidate))) (println (pr-str candidate)))
  (doseq [edit (or options (when (:edits candidate) (:receipts candidate)))]
    (println (name (:op edit)) (get-in edit [:address :cell]))
    (println "-" (:before edit))
    (println "+" (:after edit)))
  (doseq [w (:witnesses candidate)] (println (:id w) (name (:verdict w))))
  (when objection (println (pr-str objection)))
  (when token (println (ec.str/join " | " (map name choices)) "--at" token))
  (when (and (= status :publish) (not preview?)) (println "Apply the approved edit with ec review run" id))
  (when error (println "Review failed" error "See ec review --help.")))

(let [args (ec.sys/argv)
      r (try (execute args) (catch e {:error (str e)}))]
  (if (some #{"--json"} args) (println (ec.data.json/encode r)) (display (= "preview" (first (remove #{"--json"} args))) r))
  (when (or (:error r) (contains? #{:failed :halted} (:status r))) (ec.sys/exit 1)))
