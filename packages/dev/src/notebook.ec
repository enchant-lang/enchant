(ns dev.notebook
  (:require [clojure.string :as str]
            [bl.doc.spans :as spans]
            [ui.edit.model :as model]
            [ui.input.org :as org]
            [dev.source.syntax :as sx]
            [dev.source.analysis :as views]
            [dev.source.structure :as structure]))

(defn- analyze [code]
  (let [tree (sx/read-tree code)
        index (views/step (views/empty-views) tree)]
    {:defs (set (keep #(sx/def-name tree (:id %)) (:rows index)))
     :refs (set (keys (:callers index)))
     :balanced? (sx/balanced? tree)}))

(defn- link-cells [cells]
  (reduce (fn [m c]
            (reduce (fn [acc sym] (update acc sym (fnil conj []) (:id c))) m (:refs c)))
          {} cells))

(defn project
  "Consume a Studio or Omega document index. The source reader owns all block boundaries."
  [prior source index]
  (let [lines (model/lines source)
        parts (:blocks index)]
    (loop [xs parts path [] cells []]
      (if (empty? xs)
        {:basis (org/basis source) :lines lines :cells cells :blocks parts
         :by-id (into {} (map (fn [c] [(:id c) c]) cells))
         :readers (link-cells cells)}
        (let [{:keys [kind level code-from code-to] :as sp} (first xs)]
          (case kind
            :heading (recur (rest xs) (conj (vec (take-while #(< (:level %) level) path))
                                           (select-keys sp [:level :title :from :todo])) cells)
            :cell
            (let [raw (subvec lines code-from code-to)
                  code (str/join "\n" (map #(str/replace % #"\r$" "") raw))
                  old (get-in prior [:by-id (:id sp)])
                  facts (if (= code (:code old))
                          (select-keys old [:defs :refs :balanced?]) (analyze code))]
              (recur (rest xs) path
                     (conj cells (merge sp facts {:path path :code code :header (nth lines (:from sp))}))))
            (recur (rest xs) path cells)))))))

(defn refresh [prior source]
  (let [lines (model/lines source)]
    (project prior source {:blocks (spans/assign-ids lines (spans/spans lines :org {:headings? true}))})))

(defn document [source] (refresh nil source))
(defn cell [doc id] (get-in doc [:by-id id]))

(defn impact
  "Breadth-first layers of possible readers. A symbol mention is not a resolved call."
  [doc id]
  (loop [front [id] seen #{} layers []]
    (let [seen (into seen front)
          names (set (mapcat #(:defs (cell doc %)) front))
          more (vec (sort-by #(:from (cell doc %))
                             (remove seen (set (mapcat #(get-in doc [:readers %]) names)))))]
      (if (empty? more) (conj layers front)
        (recur more seen (conj layers front))))))

(def commands [:nav/in :nav/next :nav/prev :nav/out :struct/thread :struct/raise
               :struct/discard :hist/undo :hist/redo])


(defn observe [st]
  (let [[a b] (:sel st)]
    {:source (:src st) :selection (subs (:src st) a b)
     :range [a b] :balanced (sx/balanced? (structure/tree st))}))

(defn replay
  "Run only structural commands, never evaluation, file operations or arbitrary key input.
   Expectations are partial maps of observations. Keep the first bad frame."
  [c script]
  (loop [st (structure/initial (:code c) nil {:history? false}) todo script steps [] claims []]
    (let [i (inc (count steps)) {:keys [command expect]} (first todo)]
      (if (empty? todo)
        (let [bad (some #(when (= :refuted (:verdict %)) (:step %)) claims)]
          {:id (:id c) :title (str "Rehearse " (:id c)) :world :editor
           :verdict (cond bad :refuted (empty? steps) :unknown :else :proven)
           :first-failure bad :steps steps :claims claims :final (observe st)})
        (let [allowed (boolean (some #(= command %) commands))
              after (if allowed (structure/apply-command st command) st)
              obs (assoc (observe after) :allowed allowed)
              checks (mapv (fn [[k want]]
                             (let [actual (get obs k)]
                               {:step i :msg (name k)
                                :verdict (if (and (contains? obs k) (= want actual)) :proven :refuted)
                                :evidence {:view {:expected want :actual actual}}}))
                           (assoc (or expect {}) :balanced true :allowed true))
              bad (some #(= :refuted (:verdict %)) checks)
              step {:i i :actor :editor :label (or (:label (get structure/by-id command)) "Blocked command")
                    :views {:editor obs} :verdict (if bad :refuted :proven)
                    :trace {:kind :command :command command :outcome (if bad :failed :ok)}}]
          (recur after (rest todo) (conj steps step) (into claims checks)))))))

(defn proposal [doc id result]
  (let [c (cell doc id)]
    {:basis (:basis doc) :id id :explicit-id (:explicit-id c) :header (:header c)
     :before (:code c) :after (get-in result [:final :source]) :verdict (:verdict result)
     :path (mapv :title (:path c)) :line (inc (:code-from c)) :impact (impact doc id)}))

(defn apply-indexed
  "Re-resolve a unique named cell after unrelated edits. Verify the re-parsed splice."
  [doc source p]
  (let [c (cell doc (:id p))
        explicit (:explicit-id p)
        unique? (and explicit (= explicit (:explicit-id c))
                     (= 1 (count (filter #(= explicit (:explicit-id %)) (:cells doc)))))
        reject (fn [reason] {:source source :error reason})]
    (cond
      (not= (:basis doc) (org/basis source)) (reject "Source index changed")
      (or (nil? c) (:open? c) (:frozen? c)) (reject "Cell missing, open or frozen")
      (and explicit (not unique?)) (reject "Ambiguous cell identity")
      (and (not unique?) (not= (:basis p) (:basis doc))) (reject "Anonymous cell moved")
      (or (not= (:header c) (:header p)) (not= (:code c) (:before p))) (reject "Cell changed")
      (or (not (contains? #{:proven :balanced} (:verdict p))) (not (string? (:after p)))) (reject "Check the replay first")
      :else
      (let [lines (:lines doc) cr (if (str/ends-with? (:header c) "\r") "\r" "")
            body (mapv #(str % cr) (model/lines (:after p)))
            updated (str/join "\n" (concat (subvec lines 0 (:code-from c)) body
                                           (subvec lines (:code-to c))))
            check (cell (refresh doc updated) (:id c))]
        (if (and (:balanced? check) (= (:after p) (:code check)))
          {:source updated} (reject "The edit changed a cell boundary or identity"))))))

(defn apply-proposal [source p] (apply-indexed (document source) source p))
