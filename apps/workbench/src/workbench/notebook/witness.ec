;; A closed numerical witness language for untrusted notebooks. Never eval.
(ns workbench.notebook.witness (:require [dev.source.syntax :as sx] [workbench.editor.experiment :as experiment]))

(defn form [tree id]
  (let [n (sx/node tree id) text (sx/text tree id)]
    (cond
      (= :list (:kind n)) (mapv #(form tree %) (sx/forms tree id))
      (= :vector (:kind n)) (mapv #(sx/text tree %) (sx/forms tree id))
      (re-matches #"-?[0-9]{1,8}" text) (first (ec.str/parse-int text))
      :else text)))

(defn program [doc]
  (reduce (fn [p c]
            (let [t (sx/read-tree (:code c)) ids (sx/forms t 0)
                  x (when (and (:balanced? c) (not (:open? c)) (= 1 (count ids))) (form t (first ids)))]
              (cond
                (and (vector? x) (= "defn" (first x)) (= 4 (count x)) (vector? (get x 2)))
                (let [k (second x)] (assoc-in p [:fns k] (if (contains? (:fns p) k) :ambiguous x)))
                (and (vector? x) (= "=" (first x)) (= 3 (count x)))
                (update p :checks conj [(:id c) (second x) (last x)])
                :else p))) {:fns {} :checks []} (:cells doc)))

(defn run [doc]
  (experiment/run (program doc)))
