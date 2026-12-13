;; Source partitions are the same ones used by Omega and the literate loader.
(ns ^:native enchant.editor.org
  (:require [bl.doc.spans :as spans]
            [live.edit.model :as model]
            [clojure.string :as str]))

(defn- prose [line]
  (let [s (str/trim line) low (str/lower-case s)]
    (cond
      (empty? s) {:role :blank}
      (str/starts-with? low "#+title:") {:role :meta :field :title :text (str/trim (subs s 8))}
      (str/starts-with? low "#+author:") {:role :meta :field :author :text (str/trim (subs s 9))}
      (str/starts-with? s "#+") {:role :meta}
      (str/starts-with? s "|") {:role :table}
      (and (str/starts-with? s ":") (str/ends-with? s ":")) {:role :drawer}
      (str/starts-with? s "-----") {:role :hr}
      (and (>= (count s) 6) (contains? #{"- [ ] " "- [X] " "- [x] "} (subs s 0 6)))
      {:role :check :checked? (not= " " (subs s 3 4)) :text (subs s 6)
       :token (+ (str/index-of line s) 3)}
      (or (str/starts-with? s "- ") (str/starts-with? s "+ ")) {:role :bullet :text (subs s 2)}
      :else {:role :body :text line})))

(defn rows [lines]
  (vec (mapcat
         (fn [{:keys [kind from to level todo title lang code-from code-to] :as span}]
           (mapv (fn [i]
                   (let [line (nth lines i)
                         row (cond
                               (= kind :heading)
                               {:role :heading :level level :todo (when todo (str/upper-case (name todo)))
                                :title title :token (inc level)}
                               (= kind :prose) (prose line)
                               :else
                               (let [quote? (= lang "quote")
                                     body? (and code-from (<= code-from i) (< i code-to))]
                                 {:role (if quote? (if body? :quote :quote-delim)
                                         (if body? :src :src-delim))
                                  :span span}))]
                     (assoc row :line i :source line)))
                 (range from to)))
         (spans/spans lines :org {:headings? true}))))

(defn preview [lines]
  (loop [rows (rows lines) section nil blocks [] meta {}]
    (if (empty? rows) {:meta meta :blocks blocks}
      (let [{:keys [line role span field text] :as r} (first rows)
            section (if (= role :heading) line section)
            block (cond
                    span (when (= line (:from span))
                           (let [quote? (= (:lang span) "quote")
                                 body (str/join "\n" (subvec lines (or (:code-from span) line)
                                                              (or (:code-to span) (:to span))))]
                             (if quote? {:type :quote :text body}
                               {:type :src :code body :executable? (= :cell (:kind span)) :lang (or (not-empty (:lang span)) "text")})))
                    (or field (= role :blank)) nil
                    :else (assoc r :type (case role :body :para :meta :para :table :para :drawer :para role)
                                 :text (or text (:source r))))]
        (recur (rest rows) section (if block (conj blocks (assoc block :section section :line line)) blocks)
               (if field (assoc meta field text) meta))))))

(defn toggle [row]
  (let [{:keys [source token todo role checked?]} row]
    (case role
      :check (str (subs source 0 token) (if checked? " " "X") (subs source (inc token)))
      :heading (let [start (+ token (count (take-while #(contains? #{" " "\t"} %) (map str (subs source token)))))
                     word (case todo "DONE" "TODO" "TODO" "DONE" nil)]
                 (if (and todo (nil? word)) source
                   (str (subs source 0 start) (or word "TODO ")
                        (subs source (+ start (count (or todo "")))))))
      source)))

(defn basis [text]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 text)))

(defn edit-span
  "The editable words of a projection. Heading syntax, tags and line endings stay in the source."
  [{:keys [source line level title todo role]}]
  (let [heading? (= role :heading)
        start (if heading?
                (let [after (inc level)
                      token (if todo (+ (str/index-of source todo after) (count todo)) after)]
                  (if (empty? title) token (str/index-of source title token))) 0)
        value (if heading? title (str/replace source #"\r$" ""))]
    {:line line :from start :to (+ start (count value)) :value value}))

(defn replace-words [source line replacement]
  (let [lines (model/lines source) row (get (rows lines) line)]
    (if (or (not (contains? #{:heading :body} (:role row)))
            (and (= :heading (:role row)) (or (str/includes? replacement "\n") (str/includes? replacement "\r"))))
      source
      (let [{:keys [from to]} (edit-span row) old (:source row)
            newlines (if (or (str/ends-with? old "\r")
                             (and (= (inc line) (count lines)) (pos? line)
                                  (str/ends-with? (nth lines (dec line)) "\r"))) "\r\n" "\n")
            value (str/replace (str/replace replacement "\r\n" "\n") "\n" newlines)
            value (if (and (= :heading (:role row)) (= from to) (pos? from)
                           (not (str/blank? (subs old (dec from) from))))
                    (str " " value) value)]
        (str/join "\n" (assoc lines line (model/splice-text old from to value)))))))
