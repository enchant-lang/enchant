;; Portable Enchant Edit state. Native and browser callers use the same
;; reader-produced candidates. Local history contains only reversible deltas.
(ns ec.code.rehearsal (:require [ec.code.experiment :as experiment] [ec.code.change :as delta] [ec.code.selection :as sel]))

(defn current [s] (get (:cells s) (:focus s)))
(defn code [s] (let [c (current s)] (or (get (:edits s) (:id c)) (:code c))))
(defn initial [catalog]
  {:original (:original catalog) :rows (:rows catalog) :title (:title catalog)
   :fields (:fields catalog) :spans (:spans catalog) :values {} :collapsed {}
   :cells (:cells catalog) :basis (:basis catalog) :file (:file catalog)
   :checks (:checks catalog) :program (:program catalog) :focus 0 :variant 0 :edits {} :past [] :future []
   :page "Document" :step 0 :fold "All" :cursor (:start (first (:cells catalog)))})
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
  (some (fn [x] (= (:op x) :scratch)) (:past s)))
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

(defn document-source [s]
  (let [edits (reduce (fn [xs slot]
                        (let [new (get (if (:field slot) (:values s) (:edits s)) (:id slot))
                              [a b] (:span slot)]
                          (if (and new a)
                            (conj xs [a b (if (:crlf slot)
                              (reduce (fn [acc ch] (str acc (if (= ch "\n") "\r\n" ch))) "" (seq new))
                              new)]) xs))) [] (:spans s))]
    (delta/apply-change (:original s) edits)))

(defn travel [s undo]
  (let [from (if undo :past :future) to (if undo :future :past)
        stack (get s from) r (get stack (dec (count stack)))]
    (if r
      (let [base (if (:field r) s (reset-focus s (:focus r)))
            src (if (:field r) (value s (:field r)) (code base))
            table (if (:field r) :values :edits)
            before (if undo (:after r) (:before r)) after (if undo (:before r) (:after r))
            value (delta/apply-change src (if undo (:inverse r) (:change r)))]
        (if (and (= src before) (= value after))
          (assoc base from (subvec stack 0 (dec (count stack))) to (conj (get s to) r)
                 table (assoc (get s table) (:id r) value))
          s))
      s)))
(defn move [s dir]
  (if (changed s (current s)) s
    (assoc s :cursor (sel/walk (:tree (current s)) (:cursor s) dir))))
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
    (= term "draft") (assoc s :draft val)
    (= term "cancel") (assoc s :draft nil)
    (and (:draft s) (= term "learn") (preview s))
    (assoc s :learned (:op (exact s)) :variant (:index (exact s)) :draft nil :page "Matches")
    (= term "scratch") (scratch s)
    (:draft s) s
    (= term "text-input") (assoc s :writing val)
    (= term "discard-text") (assoc s :writing nil :writing-field nil)
    (= term "commit-text")
    (let [saved (change-field s (:writing-field s) (:writing s))]
      (assoc saved :writing-field nil :writing nil))
    (:writing-field s) s
    (= term "text") (let [f (field-by-id s val)] (assoc s :writing-field f :writing (value s f)))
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
    (= term "edit") (assoc s :draft (code s))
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
