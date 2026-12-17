(ns dev.verify.replay
  (:require [datom :as d] [datom.store.ec :as disk]
            [logic.kernel :as kernel] [logic.lean.content :as content]
            [logic.proof.identity :as identity]))

;; These rows are a durable index of locally checked inputs. Only the
;; kernel closure owns the exact identities that can skip a proof.
(def schema
  [{:db/ident :replay/key :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :replay/profile :db/valueType :db.type/string :db/index true}
   {:db/ident :replay/name :db/valueType :db.type/string :db/index true}
   {:db/ident :replay/kind :db/valueType :db.type/string}
   {:db/ident :replay/document :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :replay/data :db/valueType :db.type/string}
   {:db/ident :replay/content :db/valueType :db.type/string :db/index true}])

(defn open [path]
  (if path (d/connect-with (disk/open path) schema) (d/connect schema)))

(defn- entry [profile {:keys [name kind content]}]
  {:replay/key (identity/hash [profile name kind content])
   :replay/profile profile :replay/name (ec.data.json/encode name)
   :replay/kind (str kind) :replay/content content})

(defn- write! [conn attr entries]
  (let [db (d/db conn)
        changes (keep (fn [row]
                        (let [stored (d/entity db [attr (get row attr)])]
                          (when-not (= row (select-keys stored (keys row)))
                            [row (some? stored)])))
                      entries)
        pending (vec changes)]
    (doseq [batch (partition-all 256 pending)]
      (d/transact! conn (mapv (fn [i [row _]] (assoc row :db/id (- -1 i)))
                              (range (count batch)) batch)))
    {:indexed (count entries) :written (count pending)
     :repaired (count (filter second pending))}))

;; Batches may survive an interruption. Publish the root last so only
;; complete catalogs are discoverable by their returned snapshot IDs.
;; These IDs describe a set of checked inputs, independent of file order.
(defn- document [tag data]
  (let [encoded (ec.data.json/encode data)]
    {:replay/document (identity/hash [tag encoded]) :replay/data encoded}))

(defn- catalog-pages [members depth]
  ;; Split only overflowing prefixes of the sorted, unique SHA-256 keys.
  ;; Two bits per level limit the extra pages after a split to three.
  (cond
    (empty? members) []
    (<= (count members) 256) [(document :page (vec members))]
    :else
    (let [i (quot depth 2)
          bucket (fn [[_ key]]
                   (let [digit (ec.str/index-of "0123456789abcdef" (subs key i (inc i)))]
                     (if (even? depth) (quot digit 4) (mod digit 4))))]
      (mapcat #(catalog-pages % (inc depth)) (partition-by bucket members)))))

(defn- publish! [conn profile entries]
  (let [members (mapv (fn [row] [(:replay/name row) (:replay/key row)])
                      (sort-by :replay/key entries))
        pages (vec (catalog-pages members 0))
        root (document :snapshot [profile (mapv :replay/document pages)])
        changes (write! conn :replay/key entries)
        children (write! conn :replay/document pages)
        publication (write! conn :replay/document [root])]
    (assoc changes :profile profile :snapshot (:replay/document root)
           :documents-written (+ (:written children) (:written publication)))))

(defn- read-document [db tag id]
  (let [encoded (:replay/data (d/entity db [:replay/document id]))]
    (when-not (and (string? encoded) (= id (identity/hash [tag encoded])))
      (throw (ex-info "Missing or damaged replay document"
                      {:reason :invalid-snapshot :document id})))
    (ec.data.json/decode encoded)))

(defn- catalog [db pages]
  (reduce (fn [index page]
            (reduce (fn [m [name key]]
                      (update m (ec.data.json/decode name) (fn [ks] (conj (or ks #{}) key))))
                    index (read-document db :page page)))
          {} pages))

(defn changes
  "Compare two published input sets under one profile. A change includes
   transitive dependencies and any change in the set of proof variants.
   This comparison supplies no proof evidence."
  [conn before after]
  (let [db (d/db conn)
        [old-profile previous] (read-document db :snapshot before)
        [profile current] (read-document db :snapshot after)]
    (when-not (= old-profile profile)
      (throw (ex-info "Different replay profiles" {:reason :different-profiles})))
    (let [shared (set (filter (set previous) current))
          old (catalog db (remove shared previous))
          new (catalog db (remove shared current))
          missing (fn [a b] (set (remove #(contains? b %) (keys a))))
          removed (missing old new) added (missing new old)
          changed (set (filter #(and (contains? old %) (not= (get old %) (get new %))) (keys new)))
          candidates (into added removed)
          ;; A theorem can retain one proof on a shared page while another
          ;; variant appears or disappears. Scan shared pages once and keep
          ;; only those names. Always verify them, even on a self comparison.
          retained (reduce
                     (fn [hits page]
                       (let [rows (read-document db :page page)]
                         (if (= (count hits) (count candidates)) hits
                           (reduce (fn [s [encoded _]]
                                     (let [name (ec.data.json/decode encoded)]
                                       (if (contains? candidates name) (conj s name) s)))
                                   hits rows))))
                     #{} shared)]
      {:added (set (remove retained added)) :removed (set (remove retained removed))
       :changed (into changed retained)})))

(defn profile-id
  "Address a checker by its build, exact axiom declarations and fuel budget."
  [revision policy limit]
  (when-not (and (string? revision) (seq revision))
    (throw "Supply the kernel build revision"))
  (identity/hash [content/catalog-schema revision policy limit]))

(defn checker
  "Bind a live checker to an immutable build revision, policy and limit.
   Pass the complete ordered paths on every call. After restart, validate
   again before matching or repairing any persisted content identities.
   Worker count only affects scheduling. It leaves the profile unchanged."
  ([conn revision policy limit] (checker conn revision policy limit 1))
  ([conn revision policy limit workers]
   (let [profile (profile-id revision policy limit)
         run (kernel/incremental policy limit workers)]
     (fn [paths]
       (let [rows (atom {})
             collect (fn [event]
                       (let [row (entry profile event)]
                         (swap! rows assoc (:replay/key row) row)))
             result (run paths collect)]
         (if (= :checked (:status result))
           (let [entries (vec (vals @rows))]
             ;; Release the deduplication index before sorting and paging.
             (reset! rows {})
             (assoc result :ledger (publish! conn profile entries)))
           result))))))
