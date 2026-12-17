(ns datom.store.backup
  "Milestone 21B: Content-Addressed Full & Incremental Backup with
   Point-in-Time Recovery (PITR) for Durable Datom Stores.

   Stores immutable SHA-256 content-addressed chunks under `<backup-dir>/chunks/`
   and atomic manifest snapshots under `<backup-dir>/manifests/`:
     - `backup-full!`        — exports schema + full history through `basis-t`
     - `backup-incremental!` — exports ONLY datoms committed strictly after the
                               last backup's `basis-t`
     - `verify-backup!`      — re-hashes every manifest and content-addressed
                               chunk (fail-closed bitrot detection)
     - `restore-at-tx!`      — cold-restores a fresh durable Datom store at ANY
                               exact historical transaction `target-tx` (PITR!)"
  (:require [datom :as d]
            [datom.codec.safe-edn :as safe-edn]
            [datom.index :as idx]
            [datom.store.durable :as disk]))

(defn- sha256-str [s]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 s) :lower))

(defn- write-chunk! [backup-dir data]
  (let [chunks-dir (str backup-dir "/chunks")
        _ (ec.io.files/mkdir-p chunks-dir)
        body (safe-edn/encode data {:max-depth 64})
        dig (sha256-str body)
        cpath (str chunks-dir "/" dig ".chunk")]
    (when-not (ec.io.files/exists? cpath)
      (let [tmp (str cpath ".tmp." (ec.sys/unique-id))]
        (ec.io.files/write tmp body)
        (ec.io.files/rename tmp cpath)))
    {:sha256 dig :bytes (ec.data.bytes/size body)}))

(defn- read-chunk [backup-dir dig]
  (let [cpath (str backup-dir "/chunks/" dig ".chunk")]
    (when-not (ec.io.files/exists? cpath)
      (throw (ex-info (str "Missing backup chunk: " dig) {:kind :missing-chunk :sha256 dig})))
    (let [body (ec.io.files/read cpath)
          actual (sha256-str body)]
      (when-not (ec.io.crypto/ct-eq actual dig)
        (throw (ex-info (str "Corrupted backup chunk: " dig)
                        {:kind :corrupted-chunk :expected dig :actual actual})))
      (safe-edn/decode body {:max-bytes 67108864 :max-depth 64}))))

(defn- index-path [backup-dir] (str backup-dir "/backup-index.ec"))

(defn- read-index [backup-dir]
  (let [p (index-path backup-dir)]
    (if (ec.io.files/exists? p)
      (safe-edn/decode (ec.io.files/read p) {:max-bytes 16777216 :max-depth 32})
      {:version 1 :entries []})))

(defn- write-index! [backup-dir idx-map]
  (ec.io.files/mkdir-p backup-dir)
  (let [p (index-path backup-dir)
        tmp (str p ".tmp." (ec.sys/unique-id))]
    (ec.io.files/write tmp (safe-edn/encode idx-map {:max-depth 32}))
    (ec.io.files/rename tmp p)))

(defn- user-schema-vec [db]
  (let [sch (d/schema db)]
    (vec (keep (fn [[ident spec]]
                 (when (and (keyword? ident)
                            (not= "db" (namespace ident))
                            (map? spec))
                   (assoc spec :db/ident ident)))
               sch))))

(defn- collect-datoms [db min-tx-exclusive max-tx-inclusive]
  (let [hist (d/history db)
        raw (d/datoms hist :eavt)]
    (->> raw
         (keep (fn [dt]
                 (let [e (idx/-e dt) a (idx/-a dt) v (idx/-v dt) t (idx/-tx dt) op (boolean (idx/-op dt))]
                   (when (and (> t min-tx-exclusive)
                              (<= t max-tx-inclusive)
                              (not= a :db/txInstant)
                              (not= "db" (namespace a)))
                     [e a v t op]))))
         (sort-by (fn [[e a _ t op]] [t e (pr-str a) (if op 1 0)]))
         vec)))

(defn backup-full!
  "Take a content-addressed full backup of immutable `db` into `backup-dir`."
  [db backup-dir]
  (ec.io.files/mkdir-p backup-dir)
  (let [bt (d/basis-t db)
        sch (user-schema-vec db)
        datoms (collect-datoms db 0 bt)
        sch-ch (write-chunk! backup-dir sch)
        dat-ch (write-chunk! backup-dir datoms)
        entry {:kind :full
               :from-tx 0
               :to-tx bt
               :schema-chunk (:sha256 sch-ch)
               :datoms-chunk (:sha256 dat-ch)
               :datom-count (count datoms)
               :bytes (+ (:bytes sch-ch) (:bytes dat-ch))
               :at (ec.core.time/unix-now :millisecond)}
        idx0 (read-index backup-dir)
        idx1 (update idx0 :entries conj entry)]
    (write-index! backup-dir idx1)
    entry))

(defn backup-incremental!
  "Export ONLY datoms committed strictly after the last backup's `:to-tx` into
   `backup-dir`. Falls back to `backup-full!` if no prior backup exists."
  [db backup-dir]
  (let [idx0 (read-index backup-dir)
        entries (:entries idx0)]
    (if (empty? entries)
      (backup-full! db backup-dir)
      (let [prev (peek entries)
            from-tx (:to-tx prev)
            to-tx (d/basis-t db)
            sch (user-schema-vec db)
            datoms (collect-datoms db from-tx to-tx)
            sch-ch (write-chunk! backup-dir sch)
            dat-ch (write-chunk! backup-dir datoms)
            entry {:kind :incremental
                   :from-tx from-tx
                   :to-tx to-tx
                   :schema-chunk (:sha256 sch-ch)
                   :datoms-chunk (:sha256 dat-ch)
                   :datom-count (count datoms)
                   :bytes (+ (:bytes sch-ch) (:bytes dat-ch))
                   :at (ec.core.time/unix-now :millisecond)}]
        (write-index! backup-dir (update idx0 :entries conj entry))
        entry))))

(defn verify-backup!
  "Verify every manifest entry and every content-addressed chunk SHA-256 in
   `backup-dir`. Returns `{:ok? true :entries n :chunks-verified m}` or throws/returns
   `{:ok? false :errors [...]}`."
  [backup-dir]
  (let [idx (read-index backup-dir)
        entries (:entries idx)]
    (reduce
      (fn [acc e]
        (try
          (read-chunk backup-dir (:schema-chunk e))
          (read-chunk backup-dir (:datoms-chunk e))
          (-> acc (update :entries inc) (update :chunks-verified + 2))
          (catch ex
            (-> acc
                (assoc :ok? false)
                (update :errors conj {:entry-to-tx (:to-tx e)
                                      :error (ex-message ex)
                                      :data (ex-data ex)})))))
      {:ok? true :entries 0 :chunks-verified 0 :errors []}
      entries)))

(defn restore-at-tx!
  "Cold Point-in-Time Recovery (PITR): restore a fresh durable Datom store at
   `target-db-dir` matching the exact logical state at `target-tx` (or `:latest`).
   Replays the nearest base full backup + subsequent incrementals strictly up to
   `target-tx`, mapping original entity IDs consistently via tempids."
  ([backup-dir target-db-dir] (restore-at-tx! backup-dir target-db-dir :latest))
  ([backup-dir target-db-dir target-tx]
   (let [idx (read-index backup-dir)
         entries (:entries idx)
         _ (when (empty? entries)
             (throw (ex-info "Backup directory contains no snapshots" {:kind :empty-backup :dir backup-dir})))
         eff-tx (if (= :latest target-tx) (:to-tx (peek entries)) target-tx)
         ;; Select latest :full backup with :to-tx <= eff-tx (or earliest :full if eff-tx < first full)
         fulls (filterv #(= :full (:kind %)) entries)
         base (or (last (filter #(<= (:to-tx %) eff-tx) fulls)) (first fulls))
         chain (vec (cons base (filter #(and (= :incremental (:kind %))
                                             (>= (:from-tx %) (:to-tx base))
                                             (<= (:from-tx %) eff-tx))
                                       entries)))
         schema (read-chunk backup-dir (:schema-chunk (peek chain)))
         all-datoms (->> chain
                         (mapcat #(read-chunk backup-dir (:datoms-chunk %)))
                         (filter #(<= (nth % 3) eff-tx))
                         vec)
         by-tx (reduce (fn [m dt] (update m (nth dt 3) (fnil conj []) dt)) {} all-datoms)
         tx-ids (sort (keys by-tx))
         ref-attrs (set (keep #(when (= :db.type/ref (:db/valueType %)) (:db/ident %)) schema))
         _ (ec.io.files/mkdir-p target-db-dir)
         conn (d/connect-with (disk/open target-db-dir {:layout :paged-ranges}) schema)]
     (try
       (let [eid-map
             (reduce
               (fn [emap tx]
                 (let [dts (get by-tx tx)
                       ;; Assign negative tempids for any newly seen original entity IDs in this tx
                       [emap-local tx-ops]
                       (reduce
                         (fn [[em ops] [orig-e a v _ op]]
                           (let [e-ref (or (get em orig-e) (- -1000 orig-e))
                                 em1 (if (contains? em orig-e) em (assoc em orig-e e-ref))
                                 v-ref (if (and (contains? ref-attrs a) (int? v))
                                         (or (get em1 v) (- -1000 v))
                                         v)
                                 em2 (if (and (contains? ref-attrs a) (int? v) (not (contains? em1 v)))
                                       (assoc em1 v v-ref)
                                       em1)]
                             [em2 (conj ops [(if op :db/add :db/retract) e-ref a v-ref])]))
                         [emap []]
                         dts)
                       rep (d/transact! conn tx-ops)
                       tm (:tempids rep)]
                   (reduce-kv (fn [m orig-e ref-id]
                                (if (and (int? ref-id) (neg? ref-id))
                                  (if-let [real-id (get tm ref-id)]
                                    (assoc m orig-e real-id)
                                    m)
                                  m))
                              emap-local
                              emap-local)))
               {}
               tx-ids)]
         (disk/sync! (:store conn))
         {:restored-dir target-db-dir
          :target-tx eff-tx
          :replayed-txs (count tx-ids)
          :replayed-datoms (count all-datoms)
          :entities-restored (count eid-map)})
       (finally
         (d/close! conn))))))
