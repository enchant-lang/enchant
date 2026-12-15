(ns gen.harness.coding
  "Review editor operations. The host chooses the file and supplies the examples."
  (:require [dev.workspace.document :as doc] [dev.notebook :as book]
            [dev.realm.revision :as revision] [dev.source.transaction :as tx]
            [ec.system.realm.image :as image] [clojure.string :as str]))

(defn- script-trial [source script examples]
  (let [run (book/replay {:id "source" :code source} script)
        after (get-in run [:final :source])]
    (if (or (not= :proven (:verdict run)) (= source after))
      {:error :invalid-edit :step (:first-failure run)}
      (let [rev (revision/prepare [["candidate.ec" after]] examples)]
        {:basis (image/hash-source source) :result (image/hash-source after)
         :source after :script script :revision rev :receipts (:steps run)}))))

(defn trial
  "Pure preview. Supply addressed notebook edits, or a closed editor script
   and executable examples for a first-order .ec definition."
  [source request]
  (try
    (if-let [edits (:edits request)]
      (assoc (doc/trial source edits) :edits edits)
      (script-trial source (:script request) (:examples request)))
    (catch e {:error :trial-failed :reason (str e)})))

(defn- proven? [patch]
  (if (:revision patch) (= (:revision patch) (revision/verify (:revision patch)))
    (and (seq (:witnesses patch)) (every? #(= :proven (:verdict %)) (:witnesses patch)))))

(defn- reproduce [source patch]
  (let [out (trial source (assoc patch :examples (get-in patch [:revision :examples])))]
    (when (and (nil? (:error out)) (= patch (dissoc out :source))) out)))

(defn- promote! [path {:keys [target patch-artifact]}]
  (let [source (ec.io.files/read path) patch (:artifact/content patch-artifact)
        out (reproduce source patch)]
    (when (and (= target path) out (proven? patch))
      (if (:edits patch)
        (let [receipt (doc/promote! path (:basis patch) (:edits patch))]
          (when (= (:result patch) (:result receipt)) {:ok true :receipt (:result patch)}))
        (let [write (tx/stage-write (tx/begin-tx "Apply reviewed editor commands")
                                    path (:source out) {:existed true :content source})]
          (tx/commit-tx! write)
          {:ok true :receipt (:result patch)})))))

(defn adapters
  "Compose with workflow/run! and an independent verifier. Propose receives
   the current source and builder context. Only editor commands are consumed."
  ([path propose] (adapters path propose nil))
  ([path propose examples]
   {:publish-target path :checks [:replay :examples]
    :builder-fn
    (fn [ctx]
      (let [source (ec.io.files/read path) edit (propose source ctx)
            request (if (str/ends-with? path ".org") {:edits (:edits edit)}
                      {:script (:script edit) :examples examples})
            result (trial source request)]
        (if (:error result) result {:patch (dissoc result :source) :tokens (:tokens edit)})))
    :gate-fn
    (fn [{:keys [patch-artifact]}]
      (let [patch (:artifact/content patch-artifact)]
        {:ok true :checks [{:check :replay :ok (some? (reproduce (ec.io.files/read path) patch))}
                           {:check :examples :ok (boolean (proven? patch))}]}))
    :publish-fn #(promote! path %)
    :reconcile-fn
    (fn [{:keys [patch-artifact target]}]
      (let [wanted (get-in patch-artifact [:artifact/content :result])]
        (when (and (= target path) (= wanted (image/hash-source (ec.io.files/read path))))
          {:ok true :receipt wanted})))}))
