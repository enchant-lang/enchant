;; Portable Enchant Edit state. Native and browser callers use the same
;; reader-produced candidates. Refresh boundaries retain the previous index.
(ns enchant.editor.rehearsal (:require [ec.dev.source.flow :as flow] [enchant.editor.experiment :as experiment] [ec.dev.source.change :as delta] [ec.dev.source.selection :as sel]))

(defn current [s] (get (:cells s) (:focus s)))
(defn code [s] (let [c (current s)] (or (get (:edits s) (:id c)) (:code c))))
(defn initial [catalog]
  {:plain (:plain catalog) :actions (:actions catalog) :themes (:themes catalog)
   :newline (or (:newline catalog) "\n") :cover (:cover catalog) :original (:original catalog) :rows (:rows catalog) :title (:title catalog)
   :fields (:fields catalog) :spans (:spans catalog) :values {} :collapsed {}
   :cells (:cells catalog) :basis (:basis catalog) :file (:file catalog)
   :checks (:checks catalog) :program (:program catalog) :focus 0 :variant 0 :edits {} :past [] :future []
   :page (if (:plain catalog) "Explore" "Document") :step 0 :fold "All" :cursor (:start (first (:cells catalog)))})
(defn option [s] (get (:options (current s)) (:variant s)))
(defn exact [s]
  (let [c (current s)]
    (if (:draft s)
      (some (fn [o] (when (= (:after o) (:draft s)) o)) (:options c))
      (option s))))
(defn preview [s]
  (let [o (exact s) src (code s)]
    (when (and o (= src (:before o)))
      (let [after (delta/apply-change src (:change o))]
        (when (and (= after (:after o)) (= src (delta/apply-change after (:inverse o))))
          after)))))
(defn reset-focus [s i]
  (assoc s :focus i :step 0 :variant 0 :draft nil :cursor (:start (get (:cells s) i))))
(defn changed [s c] (not= (:code c) (get (:edits s) (:id c) (:code c))))
(defn record [s o]
  (let [r (assoc o :focus (:focus s) :id (:id (current s)))]
    (assoc s :past (conj (:past s) r) :future [] :draft nil
             :edits (assoc (:edits s) (:id r) (:after o)) :page "Review")))
(defn scratch [s]
  (let [before (code s) text (:draft s)]
    (if (and (string? text) (not= text before))
      (let [change [[0 (count before) text]]]
        (record s {:before before :after text :change change :op :scratch
                   :label "Typed draft · unchecked" :inverse (delta/invert before change)}))
      s)))
(defn unchecked [s]
  (loop [xs (:past s)]
    (let [i (dec (count xs)) x (get xs i)]
      (cond (or (nil? x) (:after-read x)) false
            (= (:op x) :scratch) true
            :else (recur (subvec xs 0 i))))))
(defn save-edit [s]
  (let [o (exact s) after (preview s)]
    (if (and after (:verified o))
      (record s o)
      s)))
(defn value [s f] (get (:values s) (:id f) (:code f)))
(defn field-by-id [s id]
  (some (fn [field] (when (= id (:id field)) field)) (:fields s)))
(defn change-field [s f after]
  (let [old (value s f) id (:id f)]
    (if (and f after (not= after old))
      (let [change [[0 (count old) after]]
            rec {:op :field :field f :id id :before old :after after :label (:label f)
                 :change change :inverse (delta/invert old change)}]
        (assoc s :past (conj (:past s) rec) :future [] :values (assoc (:values s) id after)))
      s)))

(defn projected-source [s]
  (let [edits (reduce (fn [xs slot]
                        (let [new (get (if (:field slot) (:values s) (:edits s)) (:id slot))
                              [a b] (:span slot)
                              new (if (and new (:blank slot) (not= "" new)) (str new "\n") new)]
                          (if (and new a)
                            (conj xs [a b (if (:crlf slot)
                              (flow/line-endings new "\r\n")
                              new)]) xs))) [] (:spans s))]
    (delta/apply-change (:original s) (flow/merge-edits s edits))))

(defn document-source [s] (or (:raw s) (projected-source s)))

(defn edit-code [s c text]
  (let [before (get (:edits s) (:id c) (:code c))]
    (if (or (nil? (:span c)) (:protected c) (= before text)) s
      (let [target (assoc (reset-focus s (:index c)) :draft text)
            known (when (preview target) (exact target))
            next (if (and known (:verified known)) (record target known) (scratch target))]
        (assoc next :page (:page s))))))

(defn slot-value [s slot]
  (if (:field slot)
    (value s (field-by-id s (:id slot)))
    (let [c (some #(when (= (:id slot) (:id %)) %) (:cells s))]
      (get (:edits s) (:id c) (:code c)))))

;; Match the unchanged prefix and suffix against current (possibly moved)
;; intervals. Accept a projection only if it reconstructs the exact input.
(defn project-source-edit [s before after]
  (loop [slots (:spans s) shift 0]
    (when (seq slots)
      (let [slot (first slots) [a b] (:span slot) from (+ a shift)
            size (count (slot-value s slot)) end (+ from size)
            to (+ end (- (count after) (count before)))
            fits (and (>= to from) (<= to (count after))
                      (= (delta/slice before 0 from) (delta/slice after 0 from))
                      (= (delta/slice before end) (delta/slice after to)))]
        (if fits
          (let [text (delta/slice after from to)
                next (if (:field slot) (change-field s (field-by-id s (:id slot)) text)
                       (edit-code s (some #(when (= (:id slot) (:id %)) %) (:cells s)) text))]
            (when (= after (projected-source next)) next))
          (recur (rest slots) (+ shift (- size (- b a)))))))))

(defn edit-source [s text]
  (let [before (document-source s)]
    (if (= text before) s
      (or (when-not (:raw s) (project-source-edit s before text))
          (let [record {:op :source :label "Source edit" :id "Org" :before before :after text
                        :prior (:raw s)}]
            (assoc s :raw text :future [] :past (conj (:past s) record)))))))

(defn commit-inline [s term text]
  (cond
    (= term "source") (edit-source s text)
    (:raw s) s
    :else (if-let [f (field-by-id s term)]
            (change-field s f text)
            (edit-code s (some #(when (= term (str "code-" (:index %))) %) (:cells s)) text))))

(defn travel-one [s undo]
  (let [from (if undo :past :future) to (if undo :future :past)
        stack (get s from) r (get stack (dec (count stack)))]
    (cond
      (= :block (:op r))
      (assoc (merge s (if undo (:prior-blocks r) (:next-blocks r))) :page "Document"
             from (subvec stack 0 (dec (count stack))) to (conj (get s to) r))
      (= :source (:op r))
      (assoc s :raw (if undo (:prior r) (:after r)) :page "Source"
             from (subvec stack 0 (dec (count stack))) to (conj (get s to) r))
      r
      (let [base (if (:field r) s (reset-focus s (:focus r)))
            base (if (:steps r)
                   (assoc base :parsed (assoc (or (:parsed base) {}) (:id r)
                                              (if undo (:prior-tree r) (:next-tree r)))
                               :cursor (if undo (:prior-cursor r) (:next-cursor r)))
                   base)
            src (if (:field r) (value s (:field r)) (code base))
            table (if (:field r) :values :edits)
            before (if undo (:after r) (:before r)) after (if undo (:before r) (:after r))
            value (if (:steps r)
                    (reduce delta/apply-change src (if undo (:reverse-steps r) (:steps r)))
                    (delta/apply-change src (if undo (:inverse r) (:change r))))]
        (if (and (= src before) (= value after))
          (assoc base from (subvec stack 0 (dec (count stack))) to (conj (get s to) r)
                 table (assoc (get s table) (:id r) value))
          s))
      :else s)))
(defn refresh [s catalog]
  ;; A refresh is a new representation of the last edit, not an undo step.
  ;; Only use a response for the exact draft the user is still looking at.
  (let [past (:past s) i (dec (count past)) rec (get past i)]
    (cond
      (:error catalog) (assoc s :notice (case (:error catalog)
                          :too-large "Preview limit · 32 cells or 32,768 characters"
                          "Reader unavailable · your copy is still here"))
      (or (nil? rec) (not= (:original catalog) (document-source s))) (assoc s :notice nil)
      :else
      (let [before (assoc s :past [] :future [] :notice nil)
            next (assoc (initial catalog) :refreshed true :actions (:actions s) :themes (:themes s))
            step (assoc rec :before-read before :after-read next)]
        (assoc next :past (conj (subvec past 0 i) step))))))

(defn travel [s undo]
  (let [stack (if undo (:past s) (:future s)) i (dec (count stack)) rec (get stack i)]
    (cond
      (and undo (:before-read rec))
      (travel-one (assoc (:before-read rec) :past stack :future (:future s)) true)
      (and (not undo) (:after-read rec))
      (assoc (:after-read rec) :past (conj (:past s) rec) :future (subvec stack 0 i))
      :else (travel-one s undo))))
(defn parsed [s]
  (let [c (current s) update (get (:parsed s) (:id c))]
    (if (changed s c)
      (when (= (code s) (:code update)) update)
      c)))
(defn move [s dir]
  (if-let [t (:tree (parsed s))]
    (assoc s :cursor (sel/walk t (:cursor s) dir) :proposal nil)
    s))
(defn locate [s pos]
  (let [tree (:tree (parsed s))]
    (loop [id 0]
      (let [child (some (fn [i] (let [[a b] (get tree i)]
                                 (when (and (<= a pos) (< pos b)) i)))
                        (get (get tree id) 3))]
        (if child (recur child) (if (= id 0) s (assoc s :cursor id :proposal nil)))))))
(defn editor-answer [s result]
  (cond
    (:error result) (assoc s :hint "Choose a form, or re-read the code and try again.")
    (or (not= (:before result) (code s))
        (and (:node result) (not= (:node result) (:cursor s)))) (assoc s :hint "Selection changed · try again")
    (nil? (:action result))
    (assoc s :parsed (assoc (or (:parsed s) {}) (:id (current s)) (:parsed result))
             :cursor (get-in result [:parsed :start]) :hint "Updated form tree")
    (= (:after result) (code s)) (assoc s :cursor (:target result) :proposal nil
                                      :hint (or (:message result) "No change at this form"))
    :else (assoc s :proposal result :hint nil)))
(defn apply-tool [s]
  (let [p (:proposal s) c (current s)]
    (if (and p (= (:before p) (code s)) (= (:node p) (:cursor s)) (not (:protected c))
             (= (:after p) (reduce delta/apply-change (:before p) (:steps p)))
             (= (:before p) (reduce delta/apply-change (:after p) (:reverse-steps p))))
      (let [next (edit-code s c (:after p)) stack (:past next) i (dec (count stack))]
        (assoc next :cursor (:target p) :proposal nil :hint (:label p)
                    :past (assoc stack i (assoc (get stack i) :label (:label p)
                                 :prior-tree (parsed s) :next-tree (:parsed p)
                                 :prior-cursor (:cursor s) :next-cursor (:target p)
                                 :steps (:steps p) :reverse-steps (:reverse-steps p)))
                    :parsed (assoc (or (:parsed s) {}) (:id c) (:parsed p))))
      s)))
(defn learned-edit [s]
  (let [c (current s)]
    (some #(when (= (:after %) (code s)) %) (:options c))))
(defn matching [s]
  (let [op (:learned s)]
    (filter (fn [c] (and (not (changed s c)) (some (fn [o] (= (:op o) op)) (:options c)))) (:cells s))))
(defn choose [s i]
  (let [s1 (reset-focus s i)
        o (some (fn [x] (when (= (:learned s) (:op x)) x)) (:options (current s1)))]
    (assoc s1 :variant (or (:index o) 0) :page "Explore")))
(defn visible [s]
  (case (:fold s)
    "Edited" (filter (fn [c] (changed s c)) (:cells s))
    "Impact" (filter (fn [c] (some (fn [id] (= (:id c) id)) (:impact (current s)))) (:cells s))
    "Checks" (filter (fn [c] (some (fn [w] (= (:id c) (:id w))) (:checks s))) (:cells s))
    (:cells s)))
(defn event [s term val]
  (cond
    (and (:raw s) (not (some #(= term %) ["undo" "redo" "page"]))) s
    (= term "learn-edited") (if-let [o (learned-edit s)] (assoc s :learned (:op o) :page "Matches") s)
    (= term "field") (let [f (field-by-id s val) opts (:choices f)]
                       (change-field s f (or (sel/neighbor opts (value s f) 1) (first opts))))
    (= term "select") (assoc s :cursor (first (ec.str/parse-int val)))
    (= term "collapse") (assoc s :collapsed (assoc (:collapsed s) val (not (get (:collapsed s) val))))
    (= term "input")
    (let [n (first (ec.str/parse-int val))]
      (assoc s :probe (experiment/probe (:program s) n) :input n :step 0))
    (= term "restore") (assoc s :probe nil :input nil :step 0)
    (= term "step") (assoc s :step (first (ec.str/parse-int val)))
    (= term "fold") (assoc s :fold val)
    (= term "choose") (choose s (first (ec.str/parse-int val)))
    (= term "variant") (assoc s :variant (first (ec.str/parse-int val)))
    (= term "page") (assoc s :page val)
    (= term "undo") (travel s true)
    (= term "redo") (travel s false)
    (= term "apply") (save-edit s)
    (= term "learn") (if (preview s) (assoc s :learned (:op (exact s)) :page "Matches") s)
    (= term "move") (move s (first (ec.str/parse-int val)))
    (= term "key") (case val "h" (move s 0) "j" (move s 1) "k" (move s 2) "l" (move s 3)
                        "u" (travel s true) "T" (save-edit s) s)
    :else s))
