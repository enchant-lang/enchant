;; Source validation runs on an extraction copy, without Conn or app callbacks.
;; This pass is also rerun by the independent destination verifier.
(ns datom.offline.audit
 (:require [datom.offline.layout :as l] [datom.store-fjall :as fj] [datom.codec :as codec]
           [datom.schema :as schema] [datom.index-coverage :as coverage]))

(defn fold-pages
 "Bounded native reads; the caller owns accumulator bounds and the quiesced
  extraction copy. Iterator failures and oversize records always propagate."
 [st lo hi f initial]
 (loop [after nil acc initial]
  (let [page (fj/raw-page st (when (nil? after) lo) after hi 512 4194304)
        result (reduce f acc (:entries page))]
   (if (:done? page) result
    (do (when (or (nil? (:last page)) (= after (:last page)))
         (l/refuse! :offline-page-did-not-advance))
        (recur (:last page) result))))))

(defn read-slot [st key]
 (let [raw (fj/raw-get st key)] (when (some? raw) (l/checked-slot raw))))

(defn counters [st version]
 (when-not (or (ec.core.compare/= 1 version) (ec.core.compare/= 2 version))
  (l/refuse! :offline-unsupported-source-format))
 (let [raw-format (fj/raw-get st l/FORMAT-KEY)
       format (when raw-format (l/checked-slot raw-format))
       tx-raw (fj/raw-get st l/TX-KEY) entity-raw (fj/raw-get st l/ENTITY-KEY)
       tx (when tx-raw (l/checked-slot tx-raw))
       entity (when entity-raw (l/checked-slot entity-raw))]
  (when-not (or (and (= version 1) (nil? raw-format))
                (ec.core.compare/= {:version version} format))
   (l/refuse! :offline-unsupported-source-format))
  (when (or (and tx-raw (not (and (ec.core.types/integer? tx) (<= (- l/FIRST-TX 1) tx))))
            (and entity-raw (not (and (ec.core.types/integer? entity) (<= 0 entity)))))
   (l/refuse! :offline-invalid-counter))
  (let [first (fj/raw-page st (l/bytes [1]) nil (l/bytes [1 255]) 1 4194304)]
   (when (and (seq (:entries first)) (or (nil? tx) (< tx l/FIRST-TX)))
    (l/refuse! :offline-invalid-counter)))
  {:basis (or tx (- l/FIRST-TX 1)) :entity-counter entity :source-format version}))

(def SCHEMA-FIELDS (set schema/SCHEMA-ATTRS))

(defn- window-datoms
 ;; One attribute entity's history is small. The :db/ident window of a legacy
 ;; store holds every boot's copy of the schema, so it gets a wider budget.
 ([st version index components basis] (window-datoms st version index components basis 16384 16777216))
 ([st version index components basis max-rows max-bytes]
 (let [lo (l/prefix version index components)]
  (:rows
   (fold-pages st lo (l/prefix-end lo)
    (fn [out [key raw]]
     (let [size (+ (:bytes out) (ec.str/byte-size key) (ec.str/byte-size raw))]
      (when (or (>= (count (:rows out)) max-rows) (> size max-bytes))
       (l/refuse! :offline-schema-history-budget))
      (let [d (l/checked-datom raw basis)]
       (when-not (= key (l/key-for version index d)) (l/refuse! :offline-source-key-mismatch))
       {:rows (conj (:rows out) d) :bytes size}))) {:rows [] :bytes 0})))))

(defn- live-schema-datoms [datoms version]
 (let [latest (reduce (fn [m d]
                (let [k [(get d 0) (get d 1) (codec/encode-for-format version (get d 2))]
                      old (get m k)]
                 (if (or (nil? old) (> (get d 3) (get old 3))
                         (and (= (get d 3) (get old 3)) (not (get d 4))))
                  (assoc m k d) m))) {} datoms)
       live (filterv #(get % 4) (vals latest))]
  ;; Schema fields are cardinality-one. Do not arbitrarily pick one of two
  ;; surviving declarations and make a corrupt schema appear usable.
  (doseq [[_ choices] (group-by (fn [d] [(get d 0) (get d 1)]) live)]
   (when (> (count choices) 1) (l/refuse! :offline-ambiguous-schema)))
  live))

;; ── legacy duplicate schema ─────────────────────────────────────────
;; Runtimes up to db92b849 re-transacted every installed definition on a
;; FRESH entity id at each boot (`definition-datoms` with `next-entity-id`, a
;; resolved id that bypassed :db/ident upsert). Such a store carries the same
;; :db/ident on N attribute entities whose histories are identical. Data datoms
;; name attributes by keyword, never by these ids, so the copies are pure
;; redundancy. Conversion keeps ONE canonical entity per ident (earliest
;; assertion, then lowest id) and elides the redundant copies' schema rows;
;; every other payload stays byte-identical. Copies that ever differed, carry
;; anything but schema fields, retract anything, or are referenced by a ref
;; value refuse by name: those need a human migration, not a mapping.

(defn- schema-entity [st version basis id]
 (let [all (window-datoms st version :eavt [id] basis)
       history (filterv #(contains? SCHEMA-FIELDS (get % 1)) all)
       live (live-schema-datoms history version)]
  {:id id :history history :other (- (count all) (count history))
   :definitions (schema/schema-from-datoms (mapv #(subvec % 0 3) live))
   :names (set (mapv #(get % 2) (filterv #(= :db/ident (get % 1)) history)))
   :first-tx (if (seq history) (apply min (mapv #(get % 3) history)) 0)
   :assertions (set (mapv (fn [d] [(get d 1) (codec/encode-for-format version (get d 2))]) history))
   :retracts? (some #(not (get % 4)) history)}))

(defn- canonical-group
 "One canonical attribute entity for a group of entities defining `name`, or
  a named refusal when the copies are not provably the same attribute."
 [name members]
 (let [ordered (sort-by (fn [m] [(:first-tx m) (:id m)]) members)
       canonical (first ordered)
       aliases (rest ordered)]
  (when-not (and (every? #(= (:assertions canonical) (:assertions %)) aliases)
                 (every? #(= #{name} (:names %)) ordered)
                 (not-any? :retracts? ordered)
                 (every? #(zero? (:other %)) aliases))
   (l/refuse-with! :offline-ambiguous-schema {:reason :divergent-duplicate-definitions :idents [name]}))
  {:ident name :entity (:id canonical) :aliases (vec (sort (mapv :id aliases)))
   :rows (reduce + 0 (mapv #(count (:history %)) aliases))}))

(defn recover-schema [st version basis]
 (let [idents (window-datoms st version :aevt [:db/ident] basis 1048576 67108864)
       ids (vec (sort (set (mapv first idents))))
       entities (:entities
                 (reduce (fn [out id]
                          (let [entity (schema-entity st version basis id)
                                size (+ (:bytes out) (ec.str/byte-size (ec.data.bytes/term-encode (:history entity))))]
                           (when (> size 67108864) (l/refuse! :offline-schema-budget))
                           {:entities (conj (:entities out) entity) :bytes size}))
                         {:entities [] :bytes 0} ids))
       by-name (reduce (fn [m entity]
                        (reduce (fn [m name] (update m name #(conj (or % []) entity)))
                                m (keys (:definitions entity)))) {} entities)
       ;; Refuse every divergent ident at once, so an operator sees the whole set.
       divergent (vec (sort (keep (fn [[name members]]
                                   (when (> (count members) 1)
                                    (try (canonical-group name members) nil
                                     (catch error (if (= :offline-ambiguous-schema (:kind (ex-data error))) name (throw error))))))
                                  by-name)))
       _ (when (seq divergent)
           (l/refuse-with! :offline-ambiguous-schema {:reason :divergent-duplicate-definitions :idents divergent}))
       canonical (vec (sort-by #(str (:ident %))
                       (keep (fn [[name members]] (when (> (count members) 1) (canonical-group name members))) by-name)))
       aliases (into {} (mapcat (fn [g] (mapv (fn [a] [a (:entity g)]) (:aliases g))) canonical))
       kept (filterv #(not (contains? aliases (:id %))) entities)
       recovered
        (reduce (fn [result entity]
          (let [definitions (:definitions entity) history (:history entity) names (:names entity)
                was-unique? (some #(and (= :db/unique (get % 1)) (get % 4)) history)
                was-file? (some #(and (= :db/valueType (get % 1)) (= :db.type/file (get % 2)) (get % 4)) history)]
           (doseq [[name definition] definitions]
            (when (or (contains? (:definitions result) name) (schema/validate-attr-def definition))
             (l/refuse-with! :offline-ambiguous-schema {:reason :invalid-or-conflicting-definition :idents [name]})))
           (let [next {:definitions (merge (:definitions result) definitions)
                       :file-attrs (if was-file? (into (:file-attrs result) names) (:file-attrs result))
                       :historical-unique (if was-unique? (into (:historical-unique result) names)
                                              (:historical-unique result))}]
            (when (> (ec.str/byte-size (ec.data.bytes/term-encode next)) 16777216)
             (l/refuse! :offline-schema-budget))
            next))) {:definitions {} :historical-unique #{} :file-attrs #{}} kept)
       sch (merge (schema/empty-schema) (:definitions recovered))]
  {:schema sch
   ;; The alias mapping is part of what conversion promises, so it is bound
   ;; into the same digest the job, proof and publication recheck. A store
   ;; without duplicates keeps its previous digest.
   :schema-digest (l/digest (if (seq aliases) {:schema sch :aliases aliases} sch))
   :file-attrs (:file-attrs recovered)
   :aliases aliases :canonical canonical
   :unique-attrs (into (:historical-unique recovered)
                  (filterv #(schema/unique? sch %) (keys sch)))}))

(defn canonicalized?
 "Whether source datom `d` is a redundant legacy schema copy that conversion
  elides (its canonical entity carries the identical assertion)."
 [inspected d]
 (contains? (:aliases inspected) (get d 0)))

(defn- committed-marks [st basis]
 (let [raw (fj/raw-get st (l/derived-key [:datom.attr-basis]))
       marks (if (nil? raw) {} (l/checked-slot raw))]
  (when-not (and (ec.core.types/map? marks)
                 (every? (fn [[a t]] (and (keyword? a) (ec.core.types/integer? t) (<= 0 t basis))) marks))
   (l/refuse! :offline-invalid-attribute-marks))
  marks))

(defn- covered-attrs [st sch basis marks]
 (into #{} (filterv
  (fn [a]
   (let [c (read-slot st (l/derived-key [:datom.index-coverage/avet a]))
         through (or (:through c) (:basis c))
         attrs (conj (mapv first (:tuple (:definition c))) a)]
    (and (schema/indexed? sch a) (= :complete (:status c))
         (= (coverage/definition sch a) (:definition c))
         (ec.core.types/integer? (:basis c)) (<= 0 (:basis c) basis)
         (ec.core.types/integer? through) (<= 0 through basis)
         (every? #(<= (get marks % through) through) attrs)))) (keys sch))))

(defn- require-copy! [st version index d]
 (let [raw (fj/raw-get st (l/key-for version index d))]
  (when (nil? raw) (l/refuse! :offline-missing-source-index))
  ;; Backfills may encode a legacy ETF row in the newer packed lane. Compare
  ;; representation of the decoded payload, including metadata/list/vector
  ;; shape, rather than insisting redundant slots use the same envelope.
  (when-not (ec.core.compare/= (ec.data.bytes/term-encode d)
                       (ec.data.bytes/term-encode (l/checked-slot raw)))
   (l/refuse! :offline-conflicting-source-index))))

(defn inspect-store
 "Exhaustive read-only logical inventory. No initialization, counter repair,
  schema install or cache adoption. A coordinator must bind this to a sealed
  snapshot and its working-copy identity before calling it migration proof."
 [st version]
 (let [state (counters st version)
       basis (:basis state)
       recovered (recover-schema st version basis)
       sch (:schema recovered)
       marks (committed-marks st basis)
       covered (covered-attrs st sch basis marks)
       result (fold-pages st nil nil
        (fn [acc [key raw]]
         (let [classification (l/classify key)
               acc (-> acc (update :entries inc)
                           (update :bytes + (ec.str/byte-size key) (ec.str/byte-size raw))
                           (update :digest #(crypto/hash_update % (ec.data.bytes/term-encode [key raw]))))]
          (case (:kind classification)
           :index
            (let [d (l/checked-datom raw basis) idx (:index classification) a (get d 1)]
             (when-not (= key (l/key-for version idx d)) (l/refuse! :offline-source-key-mismatch))
             (when (and (= idx :eavt) (seq (:aliases recovered)) (schema/ref? sch a)
                        (contains? (:aliases recovered) (get d 2)))
              (l/refuse-with! :offline-ambiguous-schema
               {:reason :duplicate-schema-entity-referenced :idents [a]}))
             (if (= idx :eavt)
              (do (require-copy! st version :aevt d)
                  (when (and (contains? covered a) (schema/indexed? sch a))
                   (require-copy! st version :avet d))
                  (when (and (contains? covered a) (schema/ref? sch a))
                   (require-copy! st version :vaet d)))
              (require-copy! st version :eavt d))
             (cond-> (update-in acc [:indexes idx] inc)
              (and (= idx :eavt) (contains? (:aliases recovered) (get d 0))) (update :canonicalized inc)))
           :counter (do (l/checked-slot raw) (update acc :authoritative inc))
           :authoritative (do (l/checked-slot raw) (update acc :authoritative inc))
           :format (update acc :format-entries inc)
           :cache (update acc :disposable inc))))
        {:entries 0 :bytes 0 :digest (crypto/hash_init :sha256)
         :indexes {:eavt 0 :aevt 0 :avet 0 :vaet 0}
         :authoritative 0 :format-entries 0 :disposable 0 :canonicalized 0})]
  (merge state recovered
   (assoc result :digest (String/downcase (binary/encode_hex (crypto/hash_final (:digest result))))))))
