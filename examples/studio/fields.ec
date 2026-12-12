;; Studio fields are exact references into the original source. The WASM
;; client only receives literal display values and the legal transitions.
(ns studio.fields
  (:require [studio.document :as doc] [studio.spanned :as tm]
            [dossier.registry :as kit] [dossier.attrs :as attrs] [clojure.string :as str]))

(defn slot [src label range choices]
  (let [[a b] range]
    {:id (str "field-" a) :label label :span range :code (subs src a b) :choices (vec choices)}))

(defn field-at [src d line label a b values]
  (slot src label (doc/field d line a b) values))

(defn paragraph [src d i]
  (let [row (doc/row d i) text (:text row) box (tm/span-checkbox row)]
    (cond
      (or (str/blank? text) (str/starts-with? text "#+")) nil
      box {:line i :kind :task :title (:text box)
           :caption (field-at src d i "Task" (:text-from box) (:text-to box) []) :field (field-at src d i (:text box)
             (:box-from box) (:box-to box) ["[ ]" "[X]"])}
      :else (let [a (doc/pos d i)]
              {:line i :kind :paragraph :text text :field (slot src "Paragraph" [a (+ a (count text))] [])}))))

(defn matrix [src d sp spec title]
  (let [first-row (:code-from sp) options (:cell-enum spec)]
    {:kind :matrix :title title
     :rows (mapv (fn [i]
                   (mapv (fn [{:keys [idx from to text]}]
                           (if (and (> i first-row) (pos? idx) (some #{text} options))
                             {:field (field-at src d i "Readiness" from to options)}
                             {:caption (field-at src d i "Table cell" from to [])}))
                         (tm/span-pipe-row (doc/row d i))))
                 (range first-row (:code-to sp)))}))

(defn project [src d]
  (vec (mapcat
    (fn [sp]
      (let [{:keys [kind from to lang id code-from code-to]} sp]
        (case kind
          :heading (let [h (doc/heading d sp)]
                     [{:kind :heading :title (:title h) :line from :caption (slot src "Heading" (:title-range h) []) :level (:level sp)
                       :field (when (:state h) (slot src "Task state" (:token h) (:choices h)))}])
          :prose (keep #(paragraph src d %) (range from to))
          :cell [{:kind :cell :id id}]
          :result (for [i (range (inc from) to)
                        :let [line (doc/line d i) a (doc/pos d i)]
                        :when (not (str/blank? line))]
                    {:line i :kind :result :body (slot src "Recorded result"
                      [(+ a (if (str/starts-with? line ": ") 2 0)) (+ a (count line))] [])})
          :block
          (let [spec (kit/spec-of lang) a (attrs/attr-map (attrs/read-attrs (doc/line d from)))
                title (or (:title a) (:label spec) lang)
                attr (some #(when (= "title" (:key %)) %) (tm/span-header-attrs (doc/row d from)))
                caption (when (and attr (not (:open? sp)))
                          (field-at src d from "Block title" (:val-from attr) (:val-to attr) []))
                status (when (:status-opts spec)
                         (some #(when (= "status" (:key %)) %) (tm/span-header-attrs (doc/row d from))))]
            (if (and (not (:open? sp)) (= :matrix (:family spec)))
              [(assoc (matrix src d sp spec title) :caption caption :from from)]
              [{:kind :block :from from :title title :caption caption
                :body (when-let [span (and (not (:open? sp)) code-from code-to (doc/body-range d sp))]
                        (slot src "Block text" span [])) :label (or (:label spec) lang)
                :text (str/join "\n" (subvec (:lines d) (or code-from from) (or code-to to)))
                :field (when (and status (not (:open? sp)))
                         (field-at src d from title (:val-from status) (:val-to status)
                                   (:status-opts spec)))}]))
          []))) (:blocks d))))

(defn cover [src d]
  (some (fn [i]
          (let [line (doc/line d i) a (doc/pos d i)]
            (when (and (str/starts-with? (str/lower-case line) "#+title:")
                       (str/ends-with? line (:title d)))
              (slot src "Document title" [(+ a (- (count line) (count (:title d)))) (+ a (count line))] []))))
        (mapcat #(when (= :prose (:kind %)) (range (:from %) (:to %))) (:blocks d))))

(defn fields [rows]
  (vec (mapcat (fn [r] (keep identity (concat [(:field r) (:caption r) (:body r)]
                          (map #(or (:field %) (:caption %)) (mapcat identity (:rows r)))))) rows)))

;; Anchor insertions at the next physical line, outside fences and results.
(defn anchored [src d]
  (let [rows (project src d)
        after (fn [i] (or (get (:starts d) i) (count src)))
        ends (into {} (map (fn [sp] [(:from sp) (after (:to sp))]) (:blocks d)))
        cells (into {} (for [sp (:blocks d) :when (contains? #{:cell :result} (:kind sp))]
                         [(:id sp) (after (:to sp))]))]
    (mapv (fn [i r]
            (let [k (:kind r)
                  line (:line r)]
              (assoc r :anchor (cond (= k :cell) (get cells (:id r))
                                     (or (= k :block) (= k :matrix)) (get ends (:from r))
                                     (number? line) (after (inc line))
                                     :else (count src))
                       :key (str "row-" i))))
          (range (count rows)) rows)))
