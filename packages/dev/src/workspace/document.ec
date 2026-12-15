;; Addresses are scoped to one document. A location is a hint, never authority.
(ns dev.workspace.document
  (:require [clojure.string :as str] [dev.notebook :as book]
            [dev.source.syntax :as sx] [dev.source.ops :as ops] [dev.source.deduce :as deduce]
            [dev.notebook.evidence :as witness] [ui.input.org :as org] [dev.source.transaction]))

(def commands
  [{:op :thread :label "Thread first" :arrow "->" :key "T"
    :help "Start with the innermost value. Feed it into the first slot of each call."}
   {:op :thread-last :label "Thread last" :arrow "->>"
    :help "Feed the value into the last slot of each call."}
   {:op :unthread :label "Nest calls" :help "Expand the pipeline into nested calls."}])

(defn address [c]
  {:cell (:explicit-id c) :revision (org/basis (str (str/replace (:header c) #"\r$" "") "\n" (:code c)))})

(defn target [doc handle]
  (let [id (:cell handle) matches (filter #(= id (:explicit-id %)) (:cells doc))
        c (first matches)]
    (cond
      (or (nil? id) (nil? c)) {:error :missing}
      (next matches) {:error :ambiguous}
      (or (:open? c) (:frozen? c) (not (:balanced? c))) {:error :protected}
      (not= handle (address c)) {:error :stale}
      :else c)))

(defn context
  "Bounded navigation over mention edges. Expand by explicit cell ID."
  [doc id budget]
  (let [rows (map (fn [key]
                    (let [c (book/cell doc key)]
                      {:address (address c) :defines (vec (sort (:defs c)))
                       :heading (get-in (last (:path c)) [:title]) :line (inc (:code-from c))}))
                  (mapcat identity (book/impact doc id)))]
    (loop [rs rows out [] remaining budget]
      (if (empty? rs) {:relation :mention :items out}
        (let [cost (count (pr-str (first rs)))]
          (if (> cost remaining) {:relation :mention :items out :more (get-in (first rs) [:address :cell])}
            (recur (rest rs) (conj out (first rs)) (- remaining cost))))))))

(defn- body [t]
  (let [ids (sx/forms t 0) id (first ids) fs (when id (sx/forms t id))]
    (when (and (= 1 (count ids)) (= :list (:kind (sx/node t id))))
      (case (sx/head-text t id)
        "defn" (when (and (= 4 (count fs)) (= :vector (:kind (sx/node t (nth fs 2))))) (last fs))
        "def" (when (= 3 (count fs)) (last fs))
        id))))

(defn candidate [c cmd]
  (let [src (:code c) tree (sx/read-tree src) id (body tree)
        node (when id (sx/node tree id)) sel [(:start node) (:end node)]]
    (when (and id (= :list (:kind node))
               (not-any? #(contains? #{:comment :discard :prefix} (:kind %)) (:nodes tree)))
      (let [r (if (:arrow cmd) (ops/thread tree sel (:arrow cmd)) (ops/unthread tree sel))]
        (when-let [delta (:change r)]
          (let [after (ops/apply-change src delta) inverse (ops/invert src delta)
                t2 (sx/read-tree after)]
            (when (and (not= src after) (sx/balanced? t2) (= src (ops/apply-change after inverse)))
              (merge cmd {:address (address c) :before src :after after
                          :range sel :change delta :inverse inverse}))))))))

(defn choices [doc handle]
  (let [c (target doc handle)]
    (if (:error c) [] (vec (keep #(candidate c %) commands)))))

(defn learn [doc handle after]
  (let [c (target doc handle)]
    (if (:error c) c
      (let [explanation (deduce/explain (:code c) after)
            match (some #(when (= after (:after %)) %) (choices doc handle))]
        (if (and match (:found? explanation))
          {:op (:op match) :example handle :explanation explanation}
          {:error :no-exact-replay :explanation explanation})))))

(defn opportunities [doc op]
  (vec (keep (fn [c] (some #(when (= op (:op %)) %) (choices doc (address c)))) (:cells doc))))

(defn trial
  "Recompute requested operations at the current basis. No replacement text is trusted."
  [source requests]
  (let [base (book/document source)]
    (loop [doc base src source xs requests seen #{} receipts []]
      (if (empty? xs)
        (if (empty? receipts) {:error :empty}
          {:basis (:basis base) :result (:basis doc) :source src :receipts receipts
           :witnesses (witness/run doc) :checks [:balanced :roundtrip :cell-boundaries]})
        (let [{:keys [address op]} (first xs) c (target doc address)
              choice (when-not (:error c) (some #(when (= op (:op %)) %) (choices doc address)))]
          (cond
            (contains? seen (:cell address)) {:error :duplicate}
            (:error c) {:error (:error c) :address address}
            (nil? choice) {:error :inapplicable :address address}
            :else
            (let [p (book/proposal doc (:id c) {:verdict :balanced :final {:source (:after choice)}})
                  applied (book/apply-indexed doc src p)]
              (if (:error applied) (select-keys applied [:error])
                (recur (book/refresh doc (:source applied)) (:source applied) (rest xs)
                       (conj seen (:cell address)) (conj receipts (assoc choice :impact (:impact p))))))))))))

(defn promote!
  "Apply verified operations at the exact basis. A host may pin the source
   journal to its project root across processes and working directories."
  ([path basis requests] (promote! path basis requests nil))
  ([path basis requests root]
   (let [src (ec.io.files/read path)]
     (if (not= basis (org/basis src)) {:error :stale}
       (let [r (trial src requests)]
         (cond
           (:error r) r
           (or (empty? (:witnesses r)) (some #(not= :proven (:verdict %)) (:witnesses r)))
           {:error :unverified :witnesses (:witnesses r)}
           :else
           (let [tx (assoc (dev.source.transaction/begin-tx "Apply reviewed Enchant edits") :root root)]
             (dev.source.transaction/commit-tx!
               (dev.source.transaction/stage-write tx path (:source r) {:existed true :content src}))
             (dissoc r :source))))))))
