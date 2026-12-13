;; Portable block operations. A new block is an ordered insertion at a reader
;; boundary. Existing field offsets stay valid across splits and continuations.
(ns ec.dev.source.flow (:require [ec.dev.source.change :as delta]))

(def kinds [["paragraph" "¶" "Text"] ["heading" "H" "Heading"] ["task" "☑" "To-do"]
            ["code" "λ" "Enchant"] ["decision" "◇" "Decision"] ["note" "✎" "Note"]])
(defn slot [id label text]
  {:id id :label label :code text :choices []})
(defn block [s kind id initial]
  (let [body (slot id "Text" initial)
        name (slot (str id "-title") "Title" "Decision")
        state (slot (str id "-state") "Status" "proposed")]
    (case kind
      "heading" {:kind :heading :level 2 :caption (assoc body :label "Heading")}
      "task" {:kind :task :caption (assoc body :label "Task")
              :field (assoc state :code "[ ]" :choices ["[ ]" "[X]"])}
      "code" {:kind :cell :id id :index (count (:cells s))}
      "decision" {:kind :block :caption name :body body :title "Decision" :label "Decision"
                  :field (assoc state :choices ["proposed" "accepted" "revisited"])}
      "note" {:kind :block :body body :title "Note" :label "Note"}
      {:kind :paragraph :field body})))
(defn value [s f] (get (:values s) (:id f) (:code f)))
(defn line-endings [text nl]
  (if (= nl "\r\n")
    (reduce (fn [acc ch] (str acc (if (= ch "\n") nl ch))) "" (seq text))
    text))
(defn materialize [s row]
  (let [v (value s (:field row)) title (value s (:caption row))
        body (value s (:body row)) nl "\n" id (:key row)]
    (line-endings (str (case (:kind row)
           :paragraph v
           :heading (str "** " title)
           :task (str "- " v " " title)
           :cell (str "#+begin_src enchant :id " id nl (get (:edits s) id "") nl "#+end_src")
           :block (if (:field row)
                    (str "#+begin_decision :id " id " :title \"" title "\" :status " v nl body nl "#+end_decision")
                    (str "#+begin_note" nl body nl "#+end_note"))) nl) (:newline s))))

(defn merge-edits [s edits]
  (loop [rows (filter :new (:rows s)) xs edits out [] last-pos nil]
    (if (empty? rows) (into out xs)
      (let [row (first rows) a (:anchor row)]
        (if (and (seq xs) (< (first (first xs)) a))
          (recur rows (rest xs) (conj out (first xs)) last-pos)
          (let [pad (and (not= last-pos a) (> a 0)
                         (not= "\n" (delta/slice (:original s) (dec a) a)))]
            (recur (rest rows) xs
              (conj out [a a (str (if pad (:newline s) "") (materialize s row))]) a)))))))

(defn fresh [s]
  (loop [n (inc (count (:past s)))]
    (let [id (str "block-" n)]
      (if (or (some #(= id (:id %)) (:cells s)) (some #(= id (:key %)) (:rows s))
              (ec.str/contains? (:original s) (str ":id " id)))
        (recur (inc n)) id))))
(defn snapshot [s]
  {:rows (:rows s) :cells (:cells s) :fields (:fields s) :values (:values s) :edits (:edits s)
   :focus (:focus s) :cursor (:cursor s) :variant (:variant s) :collapsed (:collapsed s)})
(defn insert [s index kind left right]
  (let [rows (:rows s) at (get rows index) id (fresh s)
        anchor (or (:anchor at) (count (:original s)))
        row (assoc (block s kind id right) :new true :anchor anchor :key id)
        code (= kind "code")
        replace (and (:slash s) (:new at) (= :paragraph (:kind at)) (= "" (value s (:field at))))
        pivot (if (and (= :cell (:kind at)) (= :result (:kind (get rows (inc index)))))
                (+ 2 index) (inc index))
        fields (filter identity [(:caption row) (:field row) (:body row)])
        cell {:index (:index row) :id id :title "New cell" :code "" :span [anchor anchor]
              :options [] :impact [id] :tree [] :start 0 :line "new"}
        prior (or (:caption at) (:field at))
        next (assoc s :slash false :rows (into (conj (subvec rows 0 (if replace index pivot)) row) (subvec rows pivot))
                    :fields (into (:fields s) fields)
                    :values (if left (assoc (:values s) (:id prior) left) (:values s))
                    :cells (if code (conj (:cells s) cell) (:cells s))
                    :collapsed (assoc (:collapsed s) (:key at) false))
        rec {:id id :label (str "Insert " kind) :op :block :before (if left (value s prior) "")
             :after (str (if left (str left (:newline s)) "") (materialize next row))
             :prior-blocks (snapshot s) :next-blocks (snapshot next)}]
    (assoc next :past (conj (:past s) rec) :future [] :page "Document"
           :focus-id (str "ink-" (if code (str "code-" (:index row)) id)))))

(defn split [s index offset text]
  (let [at (get (:rows s) index) pos (max 0 (min (count text) offset))
        kind (if (= :task (:kind at)) "task" "paragraph")]
    (insert s index kind (delta/slice text 0 pos) (delta/slice text pos))))

(defn remove-empty [s index]
  (let [rows (:rows s) row (get rows index) above (get rows (dec index))
        prev (or (:body above) (:caption above) (:field above))]
    (if (and (:new row) (or (= :paragraph (:kind row)) (= :task (:kind row)) (= :heading (:kind row))))
      (let [next (assoc s :rows (into (subvec rows 0 index) (subvec rows (inc index))))
            rec {:id (:key row) :label "Remove block" :op :block
                 :before (materialize s row) :after ""
                 :prior-blocks (snapshot s) :next-blocks (snapshot next)}]
        (assoc next :past (conj (:past s) rec) :future []
               :focus-id (when prev (str "ink-" (:id prev)))))
      s)))
