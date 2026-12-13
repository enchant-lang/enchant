(ns studio.document
  (:require [clojure.string :as str] [live.edit.model :as model]
            [omega.document-source :as doc] [omega.org-heading-model :as h]
            [dossier.registry :as kit] [dossier.attrs :as attrs]
            [studio.spanned :as tm] [harness.doc :as harness]
            [enchant.notebook :as book] [enchant.workspace :as work]
            [ec.dev.source.transaction] [ec.dev.source.syntax :as sx] [ec.dev.source.ops :as ops] [ec.dev.source.history :as hist]))

(def catalogue (kit/catalogue-entries))

(defn project [src]
  (let [idx (doc/index src)
        lines (model/lines src)
        prose (mapcat #(when (= :prose (:kind %)) (subvec lines (:from %) (:to %))) (:blocks idx))]
    (assoc idx :book (book/project nil src idx) :lines lines :starts (sx/line-starts src) :basis (hist/digest src)
           :workflow (h/workflow prose h/default-workflow))))

(defn initial [path src]
  {:path path :src src :saved src :doc (project src) :hist (hist/open path src)
   :mode :split :folds #{} :query "" :cursor 0 :note "Click a title, task or table value to edit."})

(defn line [d i] (str/replace (nth (:lines d) i) #"\r$" ""))
(defn row [d i] {:text (line d i) :from 0})
(defn pos [d i] (nth (:starts d) i))
(defn point [s byte] (count (tm/bpart s 0 byte)))
(defn field [d i a b]
  (let [s (line d i) p (pos d i)]
    [(+ p (point s a)) (+ p (point s b))]))

(defn heading [d sp]
  (let [i (:from sp) k (inc (:level sp)) base (+ (pos d i) k)
        f (h/fields (subs (line d i) k) (:workflow d))
        seqs (get-in d [:workflow :sequences])
        states (some #(let [xs (vec (concat (:open %) (:done %)))]
                        (when (some #{(:state f)} xs) xs)) seqs)]
    (assoc f :title-range [(+ base (:title/from f)) (+ base (:title/to f))]
             :token [(+ base (:state/from f)) (+ base (:state/to f))]
             :choices (or states ["TODO" "DONE"]))))

(defn body-range [d sp]
  (let [a (:code-from sp) b (:code-to sp)]
    (when (< a b) [(pos d a) (+ (pos d (dec b)) (count (line d (dec b))))])))

(defn proposals [doc id]
  (let [b (:book doc)] (work/choices b (work/address (book/cell b id)))))

(defn cycle-value [values current]
  (or (second (drop-while #(not= current %) values)) (first values)))

(defn commit [s label [a b] replacement]
  (let [src (:src s) change [[a b replacement]] out (ops/apply-change src change)]
    (if (= src out) s
      (let [projection (project out)
            history (hist/commit (:hist s) {:before src :after out :steps [change] :op :document
                       :label label :sel-before [a b] :sel-after [a (+ a (count replacement))]})]
        (assoc s :src out :doc projection :hist history :note label :folds #{} :panel nil)))))

(defn append-text [s label text]
  (let [src (:src s) end (count src) nl (if (str/includes? src "\r\n") "\r\n" "\n")]
    (when (some :open? (:blocks (:doc s))) (throw "Close the unfinished block before adding another."))
    (commit s label [end end]
      (str (when (and (pos? end) (not (str/ends-with? src "\n"))) nl)
           nl (str/replace (str/trimr text) #"\r?\n" nl) nl))))

(defn append-cell [s]
  (let [ids (set (keep :id (get-in s [:doc :blocks])))
        id (loop [i 1]
             (let [candidate (str "c" i)]
               (if (contains? ids candidate) (recur (inc i)) candidate)))]
    (append-text s (str "Added cell " id)
      (harness/cell-block :org id "(+ (* 2 3) 4)"))))

(defn insert-block [s lang]
  (let [spec (kit/spec-of lang) text (kit/template-for lang)
        id (:id (attrs/attr-map (attrs/read-attrs (first (model/lines text)))))
        free (when id (first (remove #(str/includes? (:src s) %)
                                     (map #(str lang "-" %) (range 1 10001)))))]
    (when-not spec (throw "Unknown block"))
    (append-text s (str "Added " (:label spec))
      (if (and id free) (str/replace text (str ":id " id) (str ":id " free)) text))))

(defn restore [s direction]
  (let [r ((if (= direction :undo) hist/undo hist/redo) (:hist s) (:src s))]
    (if (and r (not (:error r)))
      (assoc s :hist (:hist r) :src (:src r) :doc (project (:src r)) :folds #{}
               :note (str (name direction) " · " (:label (:record r))))
      (assoc s :note (or (:error r) "No further edits.")))))

(defn save! [s]
  (let [path (:path s) src (:src s)]
    (when-not (and path (= (:saved s) (ec.io.fs/read path)))
      (throw "Disk changed. Copy your draft before reopening."))
    (ec.dev.source.transaction/commit-tx! (ec.dev.source.transaction/stage-write (ec.dev.source.transaction/begin-tx "Save document") path src {:existed true :content (:saved s)}))
    (let [history (hist/mark-live (:hist s) src :save [])]
      (when (= path ".local/studio/practice.ec.org")
        (ec.io.fs/write ".local/studio/practice-saved" (str (count (:records history)) " " (hist/digest src))))
      (assoc s :saved src :hist history :note (str "Saved " path)))))

(defn event [s [op x y z payload]]
  (let [d (:doc s)]
    (when (and (contains? #{:proposal :promote :replace :words :insert :append :apply :fold} op) (not= x (:basis d)))
      (throw "Document changed. Choose the field again."))
    (when (and (:draft s) (not (contains? #{:draft :apply :cancel} op)))
      (throw "Apply or discard the draft first."))
    (case op
      :proposal (let [item (some #(when (= z (:op %)) %) (proposals d y))]
                  (when-not item (throw "No applicable operation."))
                  (assoc s :panel :proposal :proposal item))
      :promote (let [p (:proposal s) r (work/trial (:src s) [p])
                     c (book/cell (:book d) (get-in p [:address :cell]))
                     span (when c (body-range d c))]
                 (when (or (:error r) (nil? span) (some #(not= :proven (:verdict %)) (:witnesses r)))
                   (throw "Could not verify the change."))
                 (let [[a b] span end (- (count (:source r)) (- (count (:src s)) b))]
                   (commit s (:label p) span (subs (:source r) a end))))
      :replace (commit s y z payload)
      :words (let [v (or (:value payload) (get payload "value"))]
               (when-not (and (string? v) (not (re-find #"[\r\n]" v))) (throw "Use Source for multiline edits."))
               (commit s y z v))
      :fold (update s :folds (if (contains? (:folds s) y) disj conj) y)
      :insert (if (= y :cell) (append-cell s) (insert-block s y))
      :append (if (str/blank? (:turn s)) (throw "Write a message first.")
                (assoc (append-text s "Appended steer"
                         (str (harness/heading :org "steer") (harness/safe-prose :org (:turn s)))) :turn ""))
      :turn (assoc s :turn x)
      :draft (assoc s :draft (if (str/includes? (:src s) "\r\n")
                                  (str/replace x #"\r?\n" "\r\n") x)
                      :note "Draft · Apply to record one edit.")
      :cancel (assoc s :draft nil :note "Draft discarded.")
      :apply (if (:draft s) (assoc (commit s "Edited source" [0 (count (:src s))] (:draft s)) :draft nil) s)
      :mode (assoc s :mode x :panel nil)
      :panel (assoc s :panel (when-not (= x (:panel s)) x) :query "" :cursor 0)
      :query (assoc s :query x :cursor 0)
      :undo (restore s :undo)
      :redo (restore s :redo)
      :save (save! s)
      s)))
