;; Browser projection of Enchant Edit. Only closed, pure editor actions are
;; exported. Buffers have no path, evaluator, shared history or write access.
(ns enchant.editor.surface
  (:require [enchant.editor :as ed] [ec.dev.source.syntax :as sx]
    [ec.dev.source.history :as history] [clojure.string :as str]))

(def tools
  (vec (filter #(or (= :structure (:group %))
                    (contains? #{:edit/drag-up :edit/drag-down :edit/delete :nav/definition} (:id %)))
               ed/commands)))
(def actions
  (mapv (fn [c] {:term (str (:id c)) :label (:label c) :key (first (:keys c)) :doc (:doc c)}) tools))

(defn graph [t]
  (mapv (fn [i] (let [n (sx/node t i)]
                   [(:start n) (:end n) (or (:parent n) 0) (sx/forms t i)]))
        (range (:count t))))

(defn analyze [src]
  (let [st (ed/init src nil) t (ed/tree st)]
    {:code src :paint (sx/paint t) :tree (graph t) :balanced (sx/balanced? t)
     :outline (mapv #(select-keys % [:name :head :line :id]) (get-in st [:views :rows]))
     :start (or (ed/sel-node st) 0)}))

(defn plain [src path]
  (let [name (last (str/split path #"/"))]
    {:original src :basis (history/digest src) :file path :plain true :title name
     :fields [] :rows [] :checks [] :actions actions
     :spans [{:id "file" :span [0 (count src)]}]
     :cells [(assoc (analyze src) :title name :id "file" :span [0 (count src)]
                :index 0 :options [] :impact [] :line 1)]}))

(defn excerpt [text start end]
  (let [a (inc (or (str/last-index-of (subs text 0 start) "\n") -1))
        b (or (str/index-of text "\n" end) (count text))]
    (subs text a b)))

(defn preview [{:keys [src node action]} _viewer _tenant]
  (let [cmd (some #(when (= action (str (:id %))) %) tools)]
    (cond
      (or (not (string? src)) (> (count src) 65536)) {:error :size}
      (= action "analyze") {:before src :parsed (analyze src)}
      (nil? cmd) {:error :unsupported}
      :else
      (let [st (ed/init src nil) t (ed/tree st)
            n (when (and (integer? node) (< 0 node (:count t))) (sx/node t node))]
        (if-not n {:error :selection}
          (let [out (ed/handle-event (assoc st :sel [(:start n) (:end n)]) [:ed/run (:id cmd)])
                after (:src out)
                rec (last (get-in out [:hist :records]))
                changes (first (:steps rec))
                start (when (seq changes) (first (first changes)))
                end (when start (second (last changes)))]
            {:before src :node node :action action :label (:label cmd)
             :steps (:steps rec) :reverse-steps (:inverse rec)
             :old-lines (when start (excerpt src start end))
             :new-lines (when start (excerpt after start (+ end (- (count after) (count src)))))
             :message (get-in out [:msg :text]) :after after :target (or (ed/sel-node out) 0)
             :parsed (when (not= src after) (analyze after))}))))))
