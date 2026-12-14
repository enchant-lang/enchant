(ns example.atomic-write
  (:require [datom.store :as store] [datom.store.durable :as disk]
            [datom.index :as index] [datom.codec.key :as format] [datom.schema :as schema]))

;; Low-level storage example in a disposable private directory. Use
;; datom/transact! for application writes with schema and identity checks.
(def path (store/fresh-path ".atomic"))
(def layout (schema/empty-schema))
(def fact [41 :db/doc "scheduled" 1000000 true])
(def counter ["example-sequence" nil 1])
(def projection [:put "example-current" "scheduled"])
(defn open [] (disk/open path {:layout :paged-ranges}))
(defn attempt [f] (try (f) :accepted (catch e (:kind (ex-data e)))))

(try
  (let [s (open)
        alias (ec.data.bytes/part format/KEY 0 2)]
    (try
      (assert (zero? (ec.data.bytes/compare alias format/KEY)))
      (let [result (attempt #(index/write-datoms s layout [fact] [projection [:delete alias]] counter))]
        (assert (= :reserved-index-format-key result))
        (assert (empty? (store/-range s nil nil)))
        (println "Invalid side operation. No index, projection or counter was published."))
      (index/write-datoms s layout [fact] [projection] counter)
      (assert (= :counter-changed
                 (attempt #(index/write-datoms s layout [fact] [projection] counter))))
      (println "One batch committed. A stale retry could not advance its counter.")
      (finally (disk/close! s))))
  (let [s (open)]
    (try
      (doseq [[_ k _] (index/put-ops layout fact)]
        (assert (= fact (store/-get s k))))
      (assert (= format/CURRENT (store/-get s format/KEY)))
      (assert (= "scheduled" (store/-get s "example-current")))
      (assert (= 1 (store/-get s "example-sequence")))
      (println "Reopened and verified both index entries, projection, format and counter.")
      (finally (disk/close! s))))
  (finally
    (doseq [suffix ["" ".blobs"]] (ec.io.files/rm-rf (str path suffix)))))
