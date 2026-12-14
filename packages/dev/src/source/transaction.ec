(ns ^:native dev.source.transaction)

(defn begin-tx [label]
  {:label   label
   :staged  []
   :backups {}
   :status  :open})

(defn- file-state [path]
  (if (ec.io.files/exists? path)
    (let [[status info] (ec.io.files/lstat path)]
      (when-not (and (= :ok status) (= :regular (:type info)))
        (throw (str "expected regular source file " path)))
      {:existed true :content (ec.io.files/read path) :mode (:mode info)})
    {:existed false :content nil}))

(defn stage-write
  ([tx path content] (stage-write tx path content (file-state path)))
  ([tx path content before]
   (when (some #(= path (:path %)) (:staged tx)) (throw (str "duplicate staged path " path)))
   (update tx :staged conj {:path path :content content :before before})))

(defn verify-tx
  "Validate every staged file with a caller-supplied predicate `(fn [entry] true/false)`
   BEFORE any disk write occurs."
  [tx validator-fn]
  (let [results (mapv (fn [entry]
                        {:path (:path entry)
                         :ok   (boolean (validator-fn entry))})
                      (:staged tx))
        bad     (vec (filter (fn [r] (not (:ok r))) results))]
    {:ok (empty? bad) :checked (count results) :failed bad}))

(defn- install-file! [entry target]
  (let [path (:path entry) tmp (:temp entry)]
    (if (:existed target)
      (do
        (ec.io.files/write tmp (:content target))
        (when-let [mode (:mode target)] (ec.io.files/chmod tmp mode))
        (ec.io.files/sync tmp)
        (when-not (= :ok (ec.io.files/rename tmp path)) (throw (str "cannot replace " path))))
      (when (and (ec.io.files/exists? path) (not= :ok (ec.io.files/rm path)))
        (throw (str "cannot remove staged file " path))))
    (ec.io.files/sync (ec.io.path/dirname path))))

(defn- matches? [a b]
  (and (= [(:existed a) (:content a)] [(:existed b) (:content b)])
       (or (nil? (:mode b)) (= (:mode a) (:mode b)))))

(defn- restore! [entries]
  (doseq [e (reverse entries)]
    (let [actual (file-state (:path e))]
      (cond
        (matches? actual (:before e)) nil
        (matches? actual (:after e)) (install-file! e (:before e))
        :else (throw (str "source changed during recovery " (:path e)))))
    (when (ec.io.files/exists? (:temp e)) (ec.io.files/rm (:temp e)))))

(defn- journal-dir [root]
  (ec.io.files/expand-path ".enchant-cache/workbench" (ec.io.files/expand-path (or root ".") (ec.sys/cwd))))

(defn- open-journal [root]
  (let [dir (journal-dir root)]
    (loop [remaining 200]
      ;; Another writer (a concurrent commit) holds the journal: wait for it.
      (let [r (try {:store (ec.data.store/open dir)} (catch e {:error e}))]
        (if (:store r) (:store r)
          (if (and (pos? remaining)
                   (= :store-already-open (:reason (ex-data (:error r)))))
            (do (ec.system.process/sleep 5) (recur (dec remaining)))
            (throw (:error r))))))))

(defn- recover! [store]
  (when-let [raw (ec.data.store/get store "pending" nil)]
    (restore! (ec.data.bytes/term-decode raw))
    (ec.data.store/commit! store [[:del "pending"]] true)))

(defn recover-tx!
  "Recover any interrupted source commit for this project, preserving external edits."
  ([] (recover-tx! nil))
  ([root]
   (when (ec.io.files/exists? (journal-dir root))
     (let [store (open-journal root)]
       (try (recover! store) (finally (ec.data.store/close store)))))
   :ok))

(defn commit-tx!
  "Compare every staged source with its basis, journal originals, install via
   sibling renames, and acknowledge only after the entire batch is durable."
  [tx]
  (let [store (open-journal (:root tx))]
    (try
      (recover! store)
      (let [entries
            (mapv (fn [e]
                    (let [p (ec.io.files/expand-path (:path e) (ec.sys/cwd))
                          before (file-state p)]
                      (when-not (matches? before (:before e)) (throw (str "stale source basis " p)))
                      {:path p :temp (str p ".enchant-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 16)))
                       :before before :after {:existed true :content (:content e) :mode (:mode before)}}))
                  (:staged tx))]
        (ec.data.store/commit! store [[:put "pending" (ec.data.bytes/term-encode entries)]] true)
        (try
          (doseq [e entries] (install-file! e (:after e)))
          (ec.data.store/commit! store [[:del "pending"]] true)
          (assoc tx :status :committed :entries entries
                    :backups (into {} (map (fn [e] [(:path e) (:before e)]) entries)))
          (catch e (recover! store) (throw e))))
      (finally (ec.data.store/close store)))))

(defn rollback-tx! [tx]
  (let [store (open-journal (:root tx))]
    (try
      (recover! store)
      (let [entries (:entries tx)]
        (doseq [e entries]
          (when-not (matches? (file-state (:path e)) (:after e))
            (throw (str "source changed after commit " (:path e)))))
        ;; The pending record also makes an interrupted explicit rollback resumable.
        (ec.data.store/commit! store [[:put "pending" (ec.data.bytes/term-encode entries)]] true)
        (recover! store)
        (assoc tx :status :rolled-back))
      (finally (ec.data.store/close store)))))
