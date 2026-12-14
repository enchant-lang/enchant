(ns datom.fresh-admission-test
  (:require [clojure.string :as str] [datom :as d] [datom.conn :as conn] [datom.codec.key :as format]
            [datom.store :as store] [datom.store.durable :as disk]))
(def path (str (ec.sys/tmp-dir) "/fresh-admission-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn attempt [c]
  (try (d/load-facts! c [[:db/add 43 :db/doc "new"]]) nil
       (catch e (ex-data e))))
(try
  (let [s (disk/open path {:layout :paged-ranges}) c (d/connect-with s [])]
    (try
      (let [basis (:tx (d/load-facts! c [[:db/add 42 :db/doc "retained"]]))]
        (store/-put s conn/ENTITY-COUNTER-KEY 1000)
        (doseq [[key old damaged expected]
                [[format/KEY format/CURRENT {:version 999} :incompatible-index-key-format]
                 [conn/TX-COUNTER-KEY basis :absent :invalid-store-counter]
                 [conn/TX-COUNTER-KEY basis (dec basis) :invalid-store-counter]
                 [conn/TX-COUNTER-KEY basis nil :invalid-store-counter]
                 [conn/ENTITY-COUNTER-KEY 1000 "private-counter-payload" :invalid-store-counter]]]
          (try
            (if (= damaged :absent) (store/-delete s key) (store/-put s key damaged))
            (let [before (store/-range s nil nil) err (attempt c)]
              (when (= :invalid-store-counter expected)
                (assert (= (if (= key conn/TX-COUNTER-KEY) :transaction :entity) (:counter err)))
                (assert (not (str/includes? (pr-str err) "private-counter-payload"))))
              (assert (= expected (:kind err)))
              (assert (= before (store/-range s nil nil))))
            (finally (store/-put s key old))))
        (let [calls (atom 0)]
          (conn/guard! c :blocked (fn [_] (swap! calls inc) :blocked))
          (try
            (let [err (attempt c)]
              (assert (= :blocked (:problems err)))
              (assert (= 1 @calls))
              (assert (empty? (d/datoms (d/db c) :eavt 43))))
            (finally (conn/unguard! c :blocked))))
        (assert (= basis (d/basis-t (d/db c))))
        (assert (= "retained" (:db/doc (d/entity (d/db c) 42)))))
      (finally (d/close! c))))
  (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))
