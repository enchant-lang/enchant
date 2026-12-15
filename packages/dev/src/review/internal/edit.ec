(ns dev.review.internal.edit
  "A file review uses the editor's commands, proofs and journal."
  (:require [dev.workspace.document :as doc] [dev.notebook :as book]
            [dev.realm.revision :as revision] [dev.source.transaction :as tx]
            [ec.system.realm.image :as image] [clojure.string :as str]))

(defn proposal [path {:keys [basis edits script]}]
  (when (string? basis)
    (cond
      (and (or (str/ends-with? path ".ec.org") (str/ends-with? path ".bl.org")) (vector? edits) (seq edits))
      {:basis basis :edits (mapv #(select-keys % [:address :op]) edits)}
      (and (str/ends-with? path ".ec") (vector? script) (seq script))
      {:basis basis :script (mapv #(select-keys % [:command :expect]) script)})))

(defn- script-trial [source script examples]
  (let [run (book/replay {:id "source" :code source} script)
        after (get-in run [:final :source])]
    (if (or (not= :proven (:verdict run)) (= source after))
      {:error :invalid-edit :step (:first-failure run)}
      (let [rev (revision/prepare [["candidate.ec" after]] examples)]
        {:basis (image/hash-source source) :result (image/hash-source after)
         :source after :script script :revision rev :receipts (:steps run)}))))

(defn- trial [source {:keys [basis edits script]} examples]
  (if (not= basis (image/hash-source source)) {:error :stale}
    (if edits (assoc (doc/trial source edits) :edits edits)
      (script-trial source script examples))))

(defn- proven? [candidate]
  (if-let [rev (:revision candidate)]
    (= rev (revision/verify rev))
    (and (seq (:witnesses candidate)) (every? #(= :proven (:verdict %)) (:witnesses candidate)))))

(defn- reproduce [source candidate]
  (let [out (trial source candidate (get-in candidate [:revision :examples]))]
    (when (= candidate (dissoc out :source)) out)))

(defn- promote! [{:keys [target candidate root]}]
  (let [source (ec.io.files/read target) out (reproduce source candidate)]
    (if-not (and out (proven? candidate))
      {:error :stale}
      (if (:edits candidate)
        (let [r (doc/promote! target (:basis candidate) (:edits candidate) root)]
          (if (= (:result candidate) (:result r)) {:ok true :receipt (:result r)} r))
        (do (tx/commit-tx! (tx/stage-write (assoc (tx/begin-tx "Apply reviewed editor commands") :root root)
                            target (:source out) {:existed true :content source}))
            {:ok true :receipt (:result candidate)})))))

(def workers
  {:prepare (fn [{:keys [file proposal examples]}]
              (try (let [r (trial (ec.io.files/read file) proposal examples)]
                     (if (:error r) r {:candidate (dissoc r :source)}))
                   (catch e {:error :trial-failed :reason (str e)})))
   :check (fn [_ {:keys [candidate]}] {:ok (boolean (proven? candidate))})
   :verify (fn [{:keys [target candidate root]}]
             {:ok (some? (reproduce (ec.io.files/read target) candidate))})
   :publish promote!
   :lookup (fn [{:keys [target candidate root]}]
             (tx/recover-tx! root)
             (when (= (:result candidate) (image/hash-source (ec.io.files/read target)))
               {:ok true :receipt (:result candidate)}))})
