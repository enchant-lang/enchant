(ns studio.atlas (:require [studio.fields :as fields] [studio.document :as studio] [ec.code.workspace :as w] [ec.code.notebook :as book]
                    [ec.code.witness :as witness] [ec.code.syntax :as sx] [clojure.string :as str]))

(defn graph [t]
  (mapv (fn [n] [(:start n) (:end n) (or (:parent n) 0) (sx/forms t (:id n))])
        (mapv #(sx/node t %) (range (:count t)))))

(defn projection [source projection file]
  (let [doc (:book projection) rows (fields/project source projection)
        id-counts (frequencies (map :id (:cells doc)))
        cover (fields/cover source projection) choices (cond-> (fields/fields rows) cover (conj cover)) checks (witness/run doc)]
    {:cover cover :title (:title projection) :rows rows :fields choices :original source
     :basis (:basis doc) :file file :checks checks :program (witness/program doc)
     :cells
     (mapv (fn [i c]
             (let [t (sx/read-tree (:code c)) choices (w/choices doc (w/address c))
                   options (mapv (fn [j choice]
                                   (let [trial (w/trial source [choice])
                                         verified (and (seq checks) (not (:error trial)) (= (mapv :actual checks) (mapv :actual (:witnesses trial)))
                                                       (every? #(= :proven (:verdict %)) checks))]
                                     (assoc choice :index j :verified verified :checks (:witnesses trial))))
                                 (range (count choices)) choices)
                   h (last (:path c))
                   heading (some #(when (and h (= (:from h) (:line %))) (:caption %)) rows)
                   prior (when (> i 0) (get (:cells doc) (dec i)))
                   from (max (or (:to prior) 0) (if h (inc (:from h)) 0))
                   paragraph (some (fn [r] (when (and (= :paragraph (:kind r))
                                   (<= (studio/pos projection from) (first (get-in r [:field :span])))
                                   (< (first (get-in r [:field :span])) (studio/pos projection (:from c)))) r)) rows)
                   prose (:text paragraph)
                   blank (and (not (:open? c)) (= (:code-from c) (:code-to c)))
                   position (when blank (studio/pos projection (:code-from c)))]
               {:index i :heading heading :protected (boolean (or (:frozen? c) (:open? c)
                  (not= 1 (get id-counts (:id c)))))
                :blank blank :span (if blank [position position] (studio/body-range projection c))
                :crlf (str/ends-with? (:header c) "\r") :id (:id c) :title (or (:title h) (:id c)) :summary prose :paragraph (:field paragraph)
                :code (:code c) :paint (sx/paint t) :tree (graph t) :options options
                :start (or (when-let [[a b] (:range (first options))] (sx/deepest t a b))
                           (first (sx/forms t 0)) 0)
                :line (inc (:code-from c)) :impact (vec (mapcat identity (book/impact doc (:id c))))}))
           (range (count (:cells doc))) (:cells doc))}))

(defn catalog [src doc file]
  (let [x (projection src doc file)
        spans (vec (sort-by #(first (:span %))
                   (concat (map #(assoc (select-keys % [:id :span]) :field true) (:fields x))
                           (map #(select-keys % [:id :span :crlf :blank]) (filter :span (:cells x))))))]
    (assoc x :spans spans)))
