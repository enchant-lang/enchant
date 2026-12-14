(ns datom.commit-metadata-test
  (:require [datom :as d] [datom.index.text :as text] [datom.schema.basis :as marks]
            [datom.index.coverage :as coverage] [datom.store.durable :as disk]))

(def schema [{:db/ident :note/body :db/valueType :db.type/string :db/fulltext true}
             {:db/ident :note/id :db/valueType :db.type/long :db/index true}
             {:db/ident :note/score :db/valueType :db.type/long}
             {:db/ident :note/order :db/valueType :db.type/tuple
              :db/tupleAttrs [:note/id :note/score] :db/index true}])
(def path (str (ec.sys/tmp-dir) "/marks-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [] (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(defn hits [db word]
  (let [out (text/candidates db :note/body word {})]
    (assert (= :exact (:status out)))
    (:eids out)))
(try
  (let [c (open) store (:store c)]
    (try
      (let [a (d/load-facts! c [{:db/id 42 :note/body "green" :note/id 8}])
            old (:db-after a)
            b (d/transact! c [{:db/id 42 :note/body "orange"}])
            now (:db-after b)
            committed (marks/committed-marks store)]
        (assert (= #{42} (hits old "green")))
        (assert (empty? (hits now "green")))
        (assert (= #{42} (hits now "orange")))
        (assert (= (:tx a) (:note/id committed)))
        (assert (= (:tx b) (:note/body committed)))
        (assert (not (contains? committed :db/txInstant)))
        (assert (seq (d/datoms now :eavt (:tx b) :db/txInstant)))
        (assert (coverage/complete? store (d/schema c) :note/id (:tx b)))
        (assert (nil? (coverage/certificate store :note/order))))
      (with-redefs [text/posting-facts (fn [_ _] (throw (ex-info "unexpected posting pass" {})))]
        (d/load-facts! c [{:db/id 43 :note/id 9}]))
      (finally (d/close! c))))
  (let [c (open)]
    (try
      (assert (= #{42} (hits (d/db c) "orange")))
      (assert (empty? (hits (d/db c) "green")))
      (assert (= 9 (:note/id (d/entity (d/db c) 43))))
      (finally (d/close! c))))
  (finally
    (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))
