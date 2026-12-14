(ns integrations.sync.projection
  "Bounded export of an already authorized relationship selection. The
   caller retains the dictionary. Workers get only page-local group numbers."
  (:require [integrations.sync.relationships :as relationships]))

(defn contact-groups [db context ids at]
  (let [ids (vec (take 4097 ids))]
    (when (or (empty? ids) (> (count ids) 4096) (not= (count ids) (count (set ids))))
      (throw (ex-info "Expected 1..4096 distinct opportunity IDs" {})))
    (let [contacts (mapv (fn [id]
                           (or (:contact (relationships/resolve-at db context id at))
                               (throw (ex-info "Incomplete relationship selection" {})))) ids)
          dictionary (vec (sort (distinct contacts)))
          codes (zipmap dictionary (range (count dictionary)))
          column (mapv (fn [k] (get codes k)) contacts)
          bytes (ec.data.bytes/pack
                  (into [:bytes "ECG1" :u32 (count ids) :u32 (count dictionary)]
                        (mapcat (fn [code] [:u32 code])) column))]
      {:contacts dictionary :basis (:basis-t db) :at at
       :digest (ec.io.crypto/hex-encode (ec.io.crypto/sha256 bytes) :lower)
       :bytes bytes})))
