(ns calibre.db.views
  "DBSP O(Delta) incremental Tag Browser projections, Virtual Library filtering,
   multi-column locale-aware sorting, and Quickview cross-referencing."
  (:require [clojure.string :as str]
            [datom]
            [datom.change.dbsp :as dbsp]
            [calibre.db.store :as store]
            [calibre.db.library :as lib]))

;; ── DBSP Incremental Tag Browser Engine ─────────────────────────────────────

(defn- book->category-entries
  "Emit `[category-key rating]` pairs for a book across all standard & custom tag-browser categories."
  [book]
  (let [r (or (:rating book) 0)
        base (concat
              (map (fn [a] [[:authors a] r]) (:authors book))
              (map (fn [t] [[:tags t] r]) (:tags book))
              (map (fn [f] [[:formats f] r]) (:formats book))
              (map (fn [l] [[:languages l] r]) (:languages book))
              (when-let [s (:series book)] [[[:series s] r]])
              (when-let [p (:publisher book)] [[[:publisher p] r]])
              (when (> r 0) [[[:rating (str (quot r 2) " stars")] r]])
              (map (fn [[tp _]] [[:identifiers tp] r]) (:identifiers book)))]
    (vec base)))

(defn build-tag-browser
  "Build a Tag Browser snapshot using `datom.change.dbsp/create-group-by` O(Delta)
   aggregators over `books` (filtered by Virtual Library / search restriction).
   Returns `{category -> [{:name :count :avg-rating :has-note? :link :children}]}`."
  ([library] (build-tag-browser library (lib/list-books library) {}))
  ([library books] (build-tag-browser library books {}))
  ([library books opts]
   (let [flat-entries
         (vec (for [b books
                    [idx [ck r]] (map-indexed vector (book->category-entries b))]
                {:entry-id (str (:id b) ":" idx) :cat-key ck :rating r}))
         counts-gb  (dbsp/create-group-by flat-entries :entry-id :cat-key (constantly 1) nil)
         rated-gb   (dbsp/create-group-by flat-entries :entry-id :cat-key :rating #(> (:rating %) 0))
         counts-map (:groups @(:state counts-gb))
         rated-map  (:groups @(:state rated-gb))
         notes-set  (set (map (fn [n] [(:field n) (:item n)]) (lib/list-notes library)))
         links-map  (let [d (store/db library)
                          eids (mapv first (datom/q '[:find ?e :where [?e :cat/link ?l]] d))]
                      (into {} (keep (fn [e]
                                       (let [c (datom/entity d e)]
                                         (when (seq (:cat/link c))
                                           [[(:cat/field c) (:cat/name c)] (:cat/link c)])))
                                     eids)))
         sort-mode  (or (:sort-by opts) :name)
         grouped    (atom {})]
     (doseq [[[cat item-name] agg] counts-map]
       (let [cnt (:count agg 0)]
         (when (> cnt 0)
           (let [r-agg (get rated-map [cat item-name])
                 r-sum (or (:sum r-agg) 0)
                 r-cnt (or (:count r-agg) 0)
                 avg-r (if (> r-cnt 0) (/ (double r-sum) r-cnt) 0.0)
                 entry {:name item-name
                        :count cnt
                        :avg-rating avg-r
                        :has-note? (contains? notes-set [cat item-name])
                        :link (get links-map [cat item-name] "")}]
             (swap! grouped update cat (fnil conj []) entry)))))
     (into {}
           (map (fn [[cat items]]
                  (let [sorted (case sort-mode
                                 :popularity (vec (sort-by (fn [x] [(- (:count x)) (str/lower-case (:name x))]) items))
                                 :rating     (vec (sort-by (fn [x] [(- (:avg-rating x)) (str/lower-case (:name x))]) items))
                                 (vec (sort-by #(str/lower-case (:name %)) items)))]
                    [cat sorted]))
                @grouped)))))

(defn build-hierarchical-tags
  "Group dot-delimited tags (e.g. `SciFi.Hard.Cyberpunk`) into nested Tag Browser tree nodes."
  [tag-items]
  (let [root (atom {})]
    (doseq [it tag-items]
      (let [parts (str/split (:name it) #"\.")
            top   (first parts)]
        (swap! root update top
               (fn [cur]
                 (let [base (or cur {:name top :full-name top :count 0 :children []})]
                   (if (= 1 (count parts))
                     (assoc base :count (+ (:count base) (:count it)) :avg-rating (:avg-rating it))
                     (-> base
                         (update :count + (:count it))
                         (update :children conj (assoc it :short-name (str/join "." (rest parts)))))))))))
    (vec (sort-by #(str/lower-case (:name %)) (vals @root)))))

;; ── Multi-Column Book List Sorting ──────────────────────────────────────────

(defn- field-sort-key [book field]
  (case (keyword field)
    :id          (or (:id book) 0)
    :title       (str/lower-case (or (:sort book) (:title book) ""))
    :authors     (str/lower-case (or (:author-sort book) (str/join " & " (:authors book)) ""))
    :series      [(str/lower-case (or (:series book) "\uffff")) (double (or (:series-index book) 0.0))]
    :rating      (or (:rating book) 0)
    :size        (or (:size book) 0)
    :pages       (or (:pages book) 0)
    :publisher   (str/lower-case (or (:publisher book) ""))
    :timestamp   (or (:timestamp book) 0)
    :pubdate     (or (:pubdate book) "")
    :last-modified (or (:last-modified book) 0)
    :tags        (str/lower-case (str/join ", " (:tags book)))
    :formats     (str/lower-case (str/join ", " (:formats book)))
    (str/lower-case (str (or (get (:custom book) (keyword (str/replace (name field) #"^#" ""))) "")))))

(defn sort-books
  "Sort `books` by Calibre multi-column sort stack `[[field :asc|:desc] ...]`."
  [books sort-spec]
  (let [spec (if (seq sort-spec) sort-spec [[:timestamp :desc]])]
    (vec (sort (fn [a b]
                 (loop [rem spec]
                   (if (empty? rem)
                     (compare (:id a) (:id b))
                     (let [[fld dir] (first rem)
                           ka (field-sort-key a fld)
                           kb (field-sort-key b fld)
                           c  (compare ka kb)]
                       (if (zero? c)
                         (recur (rest rem))
                         (if (= dir :desc) (- c) c))))))
               books))))

;; ── Quickview & Similar Books ───────────────────────────────────────────────

(defn quickview-books
  "Calibre Quickview (`Q`): given a focal `book` and `field` (`:authors`, `:series`,
   `:tags`, `:publisher`), return all books in `books` sharing any value in that field."
  [books book field]
  (let [f (keyword field)]
    (case f
      :authors
      (let [aset (set (:authors book))]
        (filterv #(some aset (:authors %)) books))
      :tags
      (let [tset (set (:tags book))]
        (filterv #(some tset (:tags %)) books))
      :series
      (if-let [s (:series book)]
        (sort-books (filterv #(= s (:series %)) books) [[:series :asc]])
        [])
      :publisher
      (if-let [p (:publisher book)]
        (filterv #(= p (:publisher %)) books)
        [])
      [])))
