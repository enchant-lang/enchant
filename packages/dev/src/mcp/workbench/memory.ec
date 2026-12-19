;; dev.mcp.workbench.memory — Lean v4 ECR2 Bitemporal Memory & Knowledge Store.
;;
;; Owns the Workbench Datom schema, durable ECR2 lifecycle (with automatic WAL
;; checkpointing), `remember` / `recall`, institutional `whispers`, and the
;; append-only living `.ec.org` session transcript.
;;
;; Zero UI or proof-engine imports: keeps Workbench cold boot lean & fast.

(ns ^:native dev.mcp.workbench.memory
  "Lean ECR2 bitemporal Datom store, remember/recall, whispers, and .ec.org transcript."
  (:require [clojure.edn :as edn]
            [clojure.string :as str]
            [datom]
            [datom.store.durable :as durable]
            [datom.time :as dtime]
            [dev.notebook :as book]))

;; ── Core Helpers ─────────────────────────────────────────────────────────────

(defn now-ms [] (ec.core.time/system-time :millisecond))

(defn gen-id [prefix]
  (str prefix "-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6))))

(defn default-state-dir [root]
  (let [home (or (try (ec.sys/env "HOME") (catch _ nil)) "/tmp")
        h (subs (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str (or root ".")))) 0 12)]
    (str home "/.cache/enchant/workbench/" h)))

(defn clip-text [s max-len]
  (let [t (str (or s ""))]
    (if (> (count t) max-len)
      (str (subs t 0 max-len) "\n;; ... clipped (" (count t) " chars)")
      t)))

(defn parse-valid-time [v]
  (cond
    (nil? v) nil
    (int? v) v
    (string? v)
    (let [s (str/trim v)]
      (if (str/blank? s)
        nil
        (* 1000 (:from (dtime/read-iso8601 s)))))
    :else (throw (ex-info (str "invalid date/valid-time value: " (pr-str v)) {:value v}))))

(defn notify-view! [wb]
  (when-let [f (:notify-view! wb)]
    (try (f wb) (catch _ nil))))

;; ── Lean v4 Datom Schema ─────────────────────────────────────────────────────
;; v4 eliminates redundant per-symbol `:code.sym/{basis,source,start,end}` writes
;; (joining `basis` & `source`/`engine` from `:wb.file/path`) and adds indexed
;; cardinality-many reverse lookup attributes `:wb.file/callee-names` and
;; `:wb.file/imported-modules` plus per-file counters for O(files) `stats`.
;; Legacy attributes remain in schema for 100% read compatibility with v3 stores.

(def workbench-schema
  [;; Knowledge facts
   {:db/ident :wb.fact/id         :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :wb.fact/entity     :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :wb.fact/attr       :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :wb.fact/value      :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/tags       :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/source     :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/confidence :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/at         :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   ;; Polyglot code symbols (v4 writes 6 lean datoms/symbol; legacy attrs kept for compatibility)
   {:db/ident :code.sym/key       :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :code.sym/file      :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :code.sym/lang      :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/name      :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :code.sym/kind      :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/line      :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/start     :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/end       :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/basis     :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :code.sym/source    :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   ;; Per-file content basis, metadata, edges, and reverse-indexed graph lookups
   {:db/ident :wb.file/path             :db/valueType :db.type/string :db/cardinality :db.cardinality/one  :db/unique :db.unique/identity}
   {:db/ident :wb.file/root             :db/valueType :db.type/string :db/cardinality :db.cardinality/one  :db/index true}
   {:db/ident :wb.file/basis            :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.file/lang             :db/valueType :db.type/string :db/cardinality :db.cardinality/one  :db/index true}
   {:db/ident :wb.file/engine           :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.file/sym-count        :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.file/edge-count       :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.file/edges            :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.file/callee-names     :db/valueType :db.type/string :db/cardinality :db.cardinality/many :db/index true}
   {:db/ident :wb.file/imported-modules :db/valueType :db.type/string :db/cardinality :db.cardinality/many :db/index true}
   ;; Live LSP diagnostics
   {:db/ident :code.diag/key      :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :code.diag/file     :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :code.diag/line     :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :code.diag/col      :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :code.diag/severity :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :code.diag/message  :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :code.diag/source   :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   ;; Atomic multi-file change receipts
   {:db/ident :wb.tx/id           :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :wb.tx/label        :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/files        :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/status       :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/diff         :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/verify-cmd   :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/verify-out   :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.tx/at           :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}])

;; ── Store Lifecycle & Auto-Checkpoint ────────────────────────────────────────

(defn open-memory! [dir memory-only?]
  (let [store (when (and (not memory-only?) (string? dir) (> (count dir) 0))
                (ec.io.files/mkdir-p dir)
                (durable/open dir {:layout :paged-ranges}))
        conn (if store (datom/connect-with store) (datom/connect))]
    (datom/install-schema! conn workbench-schema)
    {:conn conn :store store :dir (when store dir) :layout (if store :paged-ranges :memory)}))

(defn maybe-checkpoint!
  "Compact the durable WAL into paged-ranges snapshot when `force?` is true or
   WAL size exceeds `threshold-bytes` (default 2 MB)."
  ([mem] (maybe-checkpoint! mem false 2097152))
  ([mem force?] (maybe-checkpoint! mem force? 2097152))
  ([mem force? threshold-bytes]
   (when-let [store (:store mem)]
     (let [wal-b (or (:wal-bytes (try (durable/stats store) (catch _ nil))) 0)]
       (when (or force? (>= wal-b threshold-bytes))
         (try
           (durable/checkpoint! store)
           {:checkpointed? true :prev_wal_bytes wal-b}
           (catch _ {:checkpointed? false})))))))

(defn close-memory! [mem]
  (when mem
    (when (:store mem)
      (try (durable/checkpoint! (:store mem)) (catch _ nil)))
    (when (:conn mem)
      (datom/close! (:conn mem)))))

;; ── Low-Level Datom Accessors ────────────────────────────────────────────────

(defn expand-edge
  "Expand a compact v4 edge vector `[\"c\"|\"i\" from to line]` into the canonical
   edge map (passing legacy v3 map edges through untouched)."
  [file-path e]
  (if (map? e)
    e
    (let [k (nth e 0)
          kind (if (= k "i") "imports" "calls")
          from (nth e 1)
          to   (nth e 2)
          line (nth e 3)]
      {:code.edge/kind kind
       :code.edge/file file-path
       :code.edge/from (if (= k "i") file-path from)
       :code.edge/to   to
       :code.edge/line line})))

(defn pull-all [db attr]
  (let [eids (mapv first (datom/q [:find '?e :where ['?e attr '_]] db))]
    (if (seq eids) (datom/pull-many db '[*] eids) [])))

(defn edges-for-file [db file]
  (let [rows (datom/q '[:find ?ed :in $ ?p :where [?e :wb.file/path ?p] [?e :wb.file/edges ?ed]] db file)]
    (if-let [raw (ffirst rows)]
      (mapv #(expand-edge file %) raw)
      [])))

(defn all-edges [db]
  (let [rows (datom/q '[:find ?p ?ed :where [?e :wb.file/path ?p] [?e :wb.file/edges ?ed]] db)]
    (vec (mapcat (fn [[p raw]] (map #(expand-edge p %) (or raw []))) rows))))

(defn file-meta-map
  "Return `{file-path {:basis :engine :lang :root}}` via fast AEVT Datalog (zero edge reads)."
  [db]
  (let [rows (datom/q '[:find ?p ?b ?eng ?l ?r
                        :where [?e :wb.file/path ?p]
                               [?e :wb.file/basis ?b]
                               [?e :wb.file/engine ?eng]
                               [?e :wb.file/lang ?l]
                               [?e :wb.file/root ?r]]
                      db)]
    (reduce (fn [m [p b eng l r]]
              (assoc m p {:basis b :engine eng :lang l :root r}))
            {}
            rows)))

(defn- fact-row->map [ent]
  {"id"         (:wb.fact/id ent)
   "entity"     (:wb.fact/entity ent)
   "attr"       (:wb.fact/attr ent)
   "value"      (:wb.fact/value ent)
   "tags"       (vec (or (:wb.fact/tags ent) []))
   "source"     (:wb.fact/source ent)
   "confidence" (:wb.fact/confidence ent)
   "at"         (:wb.fact/at ent)})

;; ── `remember` & `recall` ────────────────────────────────────────────────────

(defn remember-facts! [wb args]
  (let [mem (:memory wb)
        conn (:conn mem)
        raw-facts (cond
                    (vector? (get args "facts")) (get args "facts")
                    (or (get args "entity") (get args "topic") (get args "attr") (get args "key")) [args]
                    :else [])]
    (if (empty? raw-facts)
      {:ok false :error "provide 'facts' array or 'entity'+'attr'+'value'"}
      (try
        (let [now (now-ms)
              vf (parse-valid-time (or (get args "valid_from") (get args "from")))
              vt (parse-valid-time (or (get args "valid_to") (get args "to")))
              ids (atom [])
              fact-tx (vec (map-indexed
                            (fn [idx f]
                              (let [fid (or (get f "id") (gen-id "fact"))
                                    tags (vec (map str (or (get f "tags") [])))
                                    conf (let [c (get f "confidence")] (if (number? c) c 1))]
                                (swap! ids conj fid)
                                {:db/id (- -1 idx)
                                 :wb.fact/id fid
                                 :wb.fact/entity (str (or (get f "entity") (get f "topic") "general"))
                                 :wb.fact/attr (str (or (get f "attr") (get f "key") "note"))
                                 :wb.fact/value (get f "value")
                                 :wb.fact/tags tags
                                 :wb.fact/source (str (or (get f "source") "agent"))
                                 :wb.fact/confidence conf
                                 :wb.fact/at now}))
                            raw-facts))
              tx-data (if (or (some? vf) (some? vt))
                        (conj fact-tx (cond-> {:db/id :db/current-tx}
                                        (some? vf) (assoc :db.valid/from vf)
                                        (some? vt) (assoc :db.valid/to vt)))
                        fact-tx)]
          (datom/transact! conn tx-data)
          (when (:store mem) (durable/sync! (:store mem)))
          (notify-view! wb)
          {:ok true
           :count (count fact-tx)
           :fact_ids @ids
           :step (datom/basis-t (datom/db conn))
           :basis_t (datom/basis-t (datom/db conn))
           :valid_from vf
           :valid_to vt
           :layout (name (:layout mem))})
        (catch e
          {:ok false :error (str e)})))))

(defn transcript-summary [wb]
  (let [txt (if-let [p (:transcript-path wb)]
              (if (ec.io.files/exists? p) (ec.io.files/read p) @(:transcript-buf wb))
              @(:transcript-buf wb))
        doc (book/document txt)]
    {:ok true
     :kind "transcript"
     :path (:transcript-path wb)
     :basis (:basis doc)
     :cells_count (count (:cells doc))
     :cells (mapv (fn [c] {:id (:explicit-id c) :line (inc (:code-from c))
                           :defs (vec (sort (:defs c))) :balanced? (:balanced? c)})
                  (:cells doc))}))

(defn- recall-stats [wb db]
  ;; O(files) AEVT Datalog stats: NEVER pulls :wb.file/edges or cardinality-many indices!
  (let [v4-rows (vec (datom/q '[:find ?e ?r ?l ?s ?ed
                                :where [?e :wb.file/root ?r]
                                       [?e :wb.file/lang ?l]
                                       [?e :wb.file/sym-count ?s]
                                       [?e :wb.file/edge-count ?ed]]
                              db))
        has-v4? (seq v4-rows)
        files-count (if has-v4?
                      (count v4-rows)
                      (count (datom/q '[:find ?e :where [?e :wb.file/path _]] db)))
        syms-count (if has-v4?
                     (reduce + 0 (map #(nth % 3) v4-rows))
                     (count (datom/q '[:find ?e :where [?e :code.sym/key _]] db)))
        edges-count (if has-v4?
                      (reduce + 0 (map #(nth % 4) v4-rows))
                      (count (all-edges db)))
        langs (if has-v4?
                (reduce (fn [acc row]
                          (let [l (nth row 2)
                                n (nth row 3)]
                            (if (pos? n) (update acc l (fnil + 0) n) acc)))
                        {}
                        v4-rows)
                (frequencies (map second (datom/q '[:find ?e ?l :where [?e :code.sym/lang ?l]] db))))
        roots (if has-v4?
                (frequencies (map second v4-rows))
                (if (pos? files-count) {"default" files-count} {}))
        fact-eids (datom/q '[:find ?e :where [?e :wb.fact/id _]] db)
        tx-eids   (datom/q '[:find ?e :where [?e :wb.tx/id _]] db)
        diag-eids (datom/q '[:find ?e :where [?e :code.diag/key _]] db)
        st-stats (when-let [st (:store (:memory wb))]
                   (try (durable/stats st) (catch _ nil)))]
    (cond-> {:ok true :kind "stats" :step (datom/basis-t db)
             :files_count files-count
             :symbols_count syms-count
             :edges_count edges-count
             :facts_count (count fact-eids)
             :changes_count (count tx-eids)
             :diagnostics_count (count diag-eids)
             :languages langs
             :roots roots}
      st-stats (assoc :wal_bytes (:wal-bytes st-stats) :keys (:keys st-stats)))))

(defn recall-memory [wb args]
  (try
    (let [kind (str (or (get args "kind") "facts"))]
      (if (= kind "transcript")
        (transcript-summary wb)
        (let [base-db (datom/db (:conn (:memory wb)))
              as-of-t (or (get args "as_of") (get args "step"))
              valid-t (parse-valid-time (or (get args "on") (get args "valid_at")))
              db1 (if (int? as-of-t) (datom/as-of base-db as-of-t) base-db)
              db (if (some? valid-t) (datom/valid-at db1 valid-t) db1)
              raw-q (or (get args "datalog") (get args "query"))]
          (cond
            (and (string? raw-q) (> (count (str/trim raw-q)) 0))
            (let [rows (vec (datom/q (edn/read-string raw-q) db))]
              {:ok true :mode "datalog" :step (datom/basis-t db) :basis_t (datom/basis-t db)
               :valid_at valid-t :count (count rows) :rows rows})

            (= kind "stats")
            (recall-stats wb db)

            (= kind "symbols")
            (let [q (when-let [s (get args "search")] (str/lower-case (str s)))
                  f-filter (get args "file")
                  r-filter (get args "root")
                  lim (let [l (get args "limit")] (if (and (int? l) (> l 0)) l 200))
                  exact-file? (and (string? f-filter) (seq f-filter) (not (str/ends-with? f-filter "/")))
                  pulled (cond
                           exact-file?
                           (let [eids (vec (datom/eids-by db :code.sym/file f-filter))]
                             (if (seq eids) (datom/pull-many db '[*] eids) []))
                           (and (string? r-filter) (seq r-filter))
                           (let [f-eids (vec (datom/eids-by db :wb.file/root r-filter))
                                 f-ents (if (seq f-eids) (datom/pull-many db '[:wb.file/path] f-eids) [])
                                 s-eids (vec (mapcat #(datom/eids-by db :code.sym/file (:wb.file/path %)) f-ents))]
                             (if (seq s-eids) (datom/pull-many db '[*] s-eids) []))
                           :else
                           (pull-all db :code.sym/key))
                  rows (->> pulled
                            (filter (fn [r]
                                      (and (cond
                                             (not (and (string? f-filter) (seq f-filter))) true
                                             exact-file? (= f-filter (:code.sym/file r))
                                             :else (str/starts-with? (str (:code.sym/file r)) f-filter))
                                           (if (seq q)
                                             (str/includes? (str/lower-case (str (:code.sym/file r) " " (:code.sym/name r) " " (:code.sym/kind r))) q)
                                             true))))
                            (sort-by (fn [r] [(:code.sym/file r) (or (:code.sym/line r) 0)]))
                            vec)
                  total (count rows)
                  page (vec (take lim rows))
                  ;; Join per-file basis/source/lang via targeted AEVT query for returned page only!
                  page-files (vec (distinct (map :code.sym/file page)))
                  fmeta (if (seq page-files)
                          (reduce (fn [m [p b eng l]]
                                    (assoc m p {:basis b :engine eng :lang l}))
                                  {}
                                  (datom/q '[:find ?p ?b ?eng ?l
                                             :in $ [?p ...]
                                             :where [?e :wb.file/path ?p]
                                                    [?e :wb.file/basis ?b]
                                                    [?e :wb.file/engine ?eng]
                                                    [?e :wb.file/lang ?l]]
                                           db page-files))
                          {})]
              {:ok true :kind "symbols" :step (datom/basis-t db)
               :count (count page) :total total :truncated? (> total (count page))
               :symbols (mapv (fn [r]
                                (let [fe (get fmeta (:code.sym/file r))]
                                  {"file" (:code.sym/file r)
                                   "name" (:code.sym/name r)
                                   "kind" (:code.sym/kind r)
                                   "lang" (or (:code.sym/lang r) (:lang fe))
                                   "line" (:code.sym/line r)
                                   "source" (or (:code.sym/source r) (:engine fe))
                                   "basis" (or (:code.sym/basis r) (:basis fe))}))
                              page)})

            (= kind "diagnostics")
            (let [rows (vec (sort-by (fn [r] [(:code.diag/file r) (or (:code.diag/line r) 0)])
                                     (pull-all db :code.diag/key)))]
              {:ok true :kind "diagnostics" :step (datom/basis-t db) :count (count rows)
               :diagnostics (mapv (fn [r] {"file" (:code.diag/file r) "line" (:code.diag/line r)
                                           "severity" (:code.diag/severity r) "message" (:code.diag/message r)
                                           "source" (:code.diag/source r)})
                                  rows)})

            (= kind "changes")
            (let [rows (vec (reverse (sort-by #(or (:wb.tx/at %) 0) (pull-all db :wb.tx/id))))]
              {:ok true :kind "changes" :step (datom/basis-t db) :count (count rows)
               :changes (mapv (fn [r] {"id" (:wb.tx/id r) "label" (:wb.tx/label r)
                                       "status" (:wb.tx/status r) "files" (vec (or (:wb.tx/files r) []))
                                       "verify_cmd" (:wb.tx/verify-cmd r) "verify_out" (:wb.tx/verify-out r)})
                              rows)})

            :else
            (let [ent-f (or (get args "entity") (get args "topic"))
                  attr-f (or (get args "attr") (get args "key"))
                  tag-f (get args "tag")
                  search-f (when-let [s (get args "search")] (str/lower-case (str s)))
                  lim (or (get args "limit") 100)
                  eids (cond
                         (and (string? ent-f) (seq ent-f)) (vec (datom/eids-by db :wb.fact/entity ent-f))
                         (and (string? attr-f) (seq attr-f)) (vec (datom/eids-by db :wb.fact/attr attr-f))
                         :else (mapv first (datom/q '[:find ?e :where [?e :wb.fact/id _]] db)))
                  pulled (if (seq eids) (datom/pull-many db '[*] eids) [])
                  filtered
                  (->> pulled
                       (filter (fn [r]
                                 (and (if (and (string? ent-f) (seq ent-f)) (= ent-f (:wb.fact/entity r)) true)
                                      (if (and (string? attr-f) (seq attr-f)) (= attr-f (:wb.fact/attr r)) true)
                                      (if (and (string? tag-f) (seq tag-f))
                                        (boolean (some #(= tag-f %) (or (:wb.fact/tags r) [])))
                                        true)
                                      (if (and search-f (seq search-f))
                                        (str/includes?
                                         (str/lower-case
                                          (str (:wb.fact/entity r) " " (:wb.fact/attr r) " "
                                               (pr-str (:wb.fact/value r)) " " (:wb.fact/source r)))
                                         search-f)
                                        true))))
                       (sort-by #(or (:wb.fact/at %) 0))
                       vec)
                  trimmed (if (and (int? lim) (> lim 0) (> (count filtered) lim))
                            (subvec filtered (- (count filtered) lim))
                            filtered)]
              {:ok true :kind "facts" :mode "filter" :step (datom/basis-t db) :basis_t (datom/basis-t db)
               :valid_at valid-t :count (count trimmed)
               :facts (mapv fact-row->map trimmed)})))))
    (catch e
      {:ok false :error (str e)})))

;; ── Institutional Whispers ───────────────────────────────────────────────────

(defn whispers-for
  "Retrieve durable institutional memory (human pins, auto-lessons from
   blocked edits, and facts) attached to `file` and/or `sym-name`."
  [wb file sym-name]
  (let [db (datom/db (:conn (:memory wb)))
        all-facts (pull-all db :wb.fact/id)]
    (if (empty? all-facts)
      []
      (let [f-low (when (seq file) (str/lower-case (str file)))
            s-low (when (seq sym-name) (str/lower-case (str sym-name)))
            short-s (when (and s-low (str/includes? s-low "."))
                      (last (str/split s-low #"\.")))
            hits (filterv (fn [f]
                            (let [ent (str/lower-case (str (or (:wb.fact/entity f) "")))
                                  src (str/lower-case (str (or (:wb.fact/source f) "")))
                                  val (str/lower-case (pr-str (:wb.fact/value f)))]
                              (or (and f-low (or (= ent f-low) (str/includes? ent f-low) (str/includes? src f-low)))
                                  (and s-low (or (= ent s-low) (str/includes? ent s-low)
                                                 (and short-s (str/includes? ent short-s))
                                                 (str/includes? val s-low))))))
                          all-facts)
            ranked (sort-by (fn [f]
                              (let [tags (set (or (:wb.fact/tags f) []))]
                                [(cond (contains? tags "human-pin") 0
                                       (contains? tags "auto-lesson") 1
                                       :else 2)
                                 (- (or (:wb.fact/at f) 0))]))
                            hits)
            deduped (loop [xs ranked seen #{} acc []]
                      (if (or (empty? xs) (>= (count acc) 8))
                        acc
                        (let [f (first xs)
                              k [(:wb.fact/attr f) (:wb.fact/value f)]]
                          (if (contains? seen k)
                            (recur (rest xs) seen acc)
                            (recur (rest xs) (conj seen k) (conj acc f))))))]
        (mapv (fn [f]
                {"id" (:wb.fact/id f)
                 "entity" (:wb.fact/entity f)
                 "attr" (:wb.fact/attr f)
                 "value" (:wb.fact/value f)
                 "tags" (vec (or (:wb.fact/tags f) []))
                 "source" (:wb.fact/source f)})
              deduped)))))

;; ── Append-Only Living `.ec.org` Audit Notebook ──────────────────────────────

(defn- format-org-result [cid res]
  (let [out (str (or (:out res) ""))
        body (cond
               (not (:ok res)) (str out ";; error: " (or (:error res) (:status res)))
               (str/blank? out) (str (:value res))
               :else (str out (:value res)))
        clipped (clip-text body 4000)
        lines (str/split-lines clipped)]
    (str "#+RESULTS: " cid "\n"
         (str/join "\n" (map #(str ": " %) lines))
         "\n\n")))

(defn record-eval-cell!
  "Append one scratchpad evaluation cell + `#+RESULTS:` block to the living `.ec.org` transcript."
  [wb code res]
  (when (and wb (string? code) (not (str/blank? code)))
    (let [n (swap! (:cell-seq wb) inc)
          cid (str "c" n)
          block (str "#+begin_src enchant :id " cid "\n"
                     (str/trim-newline code)
                     "\n#+end_src\n\n"
                     (format-org-result cid res))]
      (swap! (:transcript-buf wb) str block)
      (when-let [p (:transcript-path wb)]
        (try (ec.io.files/append p block) (catch _ nil)))
      (notify-view! wb)
      cid)))
