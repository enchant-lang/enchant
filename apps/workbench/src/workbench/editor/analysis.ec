;; workbench.editor.analysis — what the editor shows, maintained by deltas.
;;
;; The file's definitions are a Z-set: one row per top-level form, keyed by
;; its name and the hash of its text. An edit becomes a delta, rows retracted
;; (-1) and inserted (+1), and only that delta flows into the views:
;;
;;   outline   every definition in order, with what changed since the save
;;   callers   symbol → the definitions that mention it (a join kept by
;;             adding and removing each changed definition's references)
;;   facts     what the compiler infers about a definition (pure? returns?),
;;             asked once per distinct text and kept by hash
;;
;; so a keystroke inside one function re-reads that function, not the file.
(ns ^:native workbench.editor.analysis
  (:require [clojure.string :as str]
            [ec.data.views :as dbsp]
            [dev.source.syntax :as sx]
            [dev.source.org :as org]))

(defn- form-row [tree id]
  (let [n (sx/node tree id) t (subs (:src tree) (:start n) (:end n))]
    {:id id :name (or (sx/def-name tree id) (sx/head-text tree id) (str "form " id))
     :head (sx/head-text tree id) :hash (hash t) :start (:start n) :end (:end n)
     :line (sx/line-of tree (:start n))}))

(defn rows
  "One row per top-level form of `tree`."
  [tree]
  (if (org/org-tree? tree)
    (org/outline-rows tree)
    (mapv (fn [id] (form-row tree id)) (sx/forms tree 0))))

(defn- row-key [r] [(:name r) (:hash r)])

(defn- refs-of
  "The symbols a top-level form mentions (its ids are contiguous)."
  [tree id]
  (let [src (:src tree)]
    (loop [stack (list id) acc #{}]
      (if (empty? stack) acc
        (let [m (sx/node tree (first stack))]
          (recur (into (rest stack) (:children m))
                 (if (= :symbol (:kind m)) (conj acc (subs src (:start m) (:end m))) acc)))))))

(defn empty-views []
  {:defs {} :saved {} :callers {} :refs {} :facts {} :rows [] :delta []})

(defn step
  "Advance the views to `tree`: compute the Z-set delta against the last
   rows and fold only that delta into each view."
  [views tree]
  (let [new-rows (rows tree)
        old (:defs views)
        new (reduce (fn [z r] (dbsp/zset-add z (row-key r) 1)) {} new-rows)
        delta (concat (for [[k w] old :when (not (contains? new k))] [k (- w)])
                      (for [[k w] new :when (not (contains? old k))] [k w]))
        by-key (into {} (map (fn [r] [(row-key r) r]) new-rows))
        ;; references of inserted rows are read once; retracted rows reuse theirs
        refs (reduce (fn [m [k w]]
                       (if (pos? w)
                         (assoc m k (refs-of tree (:id (get by-key k))))
                         m))
                     (:refs views) delta)
        callers (reduce (fn [c [k w]]
                          (reduce (fn [c s] (update c s (fn [z] (dbsp/zset-add (or z {}) (first k) w))))
                                  c (get refs k)))
                        (:callers views) delta)
        refs (reduce (fn [m [k w]] (if (neg? w) (dissoc m k) m)) refs delta)]
    (assoc views :defs new :rows new-rows :delta (vec delta) :callers callers :refs refs)))

(defn mark-saved
  "The current definitions are what is on disk now."
  [views]
  (assoc views :saved (:defs views)))

(defn changes
  "Since the save: name → :new, :changed or :removed (the difference of the
   current and saved Z-sets)."
  [views]
  (let [cur (:defs views) saved (:saved views)
        diff (reduce (fn [z [k w]] (dbsp/zset-add z k (- w))) cur saved)
        plus (set (keep (fn [[k w]] (when (pos? w) (first k))) diff))
        minus (set (keep (fn [[k w]] (when (neg? w) (first k))) diff))]
    (merge (into {} (map (fn [nm] [nm :removed]) (remove plus minus)))
           (into {} (map (fn [nm] [nm (if (contains? minus nm) :changed :new)]) plus)))))

(defn callers
  "The definitions that mention `sym` (other than its own definition)."
  [views sym]
  (vec (sort (keep (fn [[nm w]] (when (and (pos? w) (not= nm sym)) nm)) (get (:callers views) sym)))))

(defonce ^:private facts-memo (atom {}))

(defn facts
  "What the compiler infers about the definition with `row`'s text:
   {:pure bool :ret \"Int\" …}. Asked once per distinct text."
  [views tree row]
  (or (get @facts-memo (:hash row))
      (let [t (subs (:src tree) (:start row) (:end row))
            info (try (let [r (ec.anf/inspect t)]
                        (or (first (filter (fn [s] (= (:name s) (:name row))) (:summaries r)))
                            (first (:summaries r)) {}))
                      (catch _ {}))]
        (swap! facts-memo (fn [m] (assoc (if (> (count m) 500) {} m) (:hash row) info)))
        info)))

(defn remember-facts [views row info]
  (assoc-in views [:facts (:hash row)] info))
