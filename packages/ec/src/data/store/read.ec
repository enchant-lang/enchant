(ns ec.data.store.read
  "Shared read semantics. Engines supply snapshot access, cursor bounds and scans."
  (:require [ec.data.sorted]))

;; Preserve invalid UTF-8 as bytes and return caller defaults unchanged.
(defn out-bytes [b]
  (if (ec.data.bytes/valid-utf8? b) (ec.data.bytes/to-string b) b))

(defn raw-get [st k tomb snap-get]
  (let [dv (ec.data.sorted/lookup (:delta st) k)]
    (cond (= dv tomb) nil (some? dv) dv :else (snap-get (:snap st) k))))

(defn value-or [v default]
  (if (some? v) (out-bytes v) default))

(defn range-entries [scan h lo hi limit]
  (mapv (fn [e] [(out-bytes (nth e 0)) (out-bytes (nth e 1))])
        (:entries (scan h {:lo (when (some? lo) [lo true])
                           :hi (when (some? hi) [hi false]) :limit limit}))))

(defn page [scan h bounds limit rev? max-bytes strict?]
  (let [r (scan h {:lo (nth bounds 0) :hi (nth bounds 1) :reverse? rev?
                   :limit limit :max-bytes max-bytes :strict-bytes? strict?})]
    (if strict? r
      {:entries (:entries r) :last (:last r) :done? (not (:more? r))
       :byte-limited? (:byte-limited? r) :bytes (:bytes r)})))

(defn stats [st live-count dir]
  {:keys (live-count st) :wal-records (:wal-records st)
   :wal-bytes (:wal-bytes st) :dir dir})
