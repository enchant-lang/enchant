(ns datom.entity-cache-test
  (:require [datom :as d] [datom.time :as time] [datom.index :as index]
            [datom.store :as store] [datom.store.durable :as disk]
            [datom.schema.marks :as marks] [data.bounded-cache :as cache]))

(def schema [{:db/ident :item/key :db/valueType :db.type/string :db/unique :db.unique/identity}
             {:db/ident :amount :db/valueType :db.type/long}])
(def path (store/fresh-path ".views"))
(def item [:item/key "A"])
(defn reads [db id]
  (get (:reads (marks/with-tracking #(d/entity db id))) (store/identity-of (:store db))))
(defn cached? [db id]
  (let [n (volatile! 0) scan index/scan]
    (with-redefs [index/scan (fn [& args] (vswap! n inc) (apply scan args))]
      (d/entity db id)
      (zero? @n))))

(let [c (d/connect-with (disk/open path {:layout :paged-ranges}) schema)]
  (try
    (d/transact! c [{:db/id 7001 :item/key "A"}])
    (d/transact! c [{:db/id 7001 :amount 100}
                    {:db/id :db/current-tx :db.valid/from 1000 :db.valid/to 1500}])
    (d/transact! c [{:db/id 7001 :amount 120}
                    {:db/id :db/current-tx :db.valid/from 1500}])
    (let [db (d/db c) absent [:item/key "missing"]]
      (doseq [id [7001 item]]
        (assert (= [nil 100 100 120 120]
                   (mapv (fn [t] (:amount (d/entity (time/valid-at db t) id))) [900 1000 1300 1500 1700])))
        (assert (= 100 (:amount (d/entity (time/valid-between db 1001 1499) id))))
        (assert (= 120 (:amount (d/entity (time/valid-between db 1501 1700) id))))
        (assert (= 120 (:amount (d/entity db id)))))
      (assert (cached? db item))
      (assert (cached? db 7001))
      (assert (= :all (reads db item) (reads db 7001)))
      (assert (= #{:item/key} (reads db absent)))
      (assert (cached? db absent))
      (assert (= #{:item/key} (reads db absent)))
      (assert (= :all (reads db 9999) (reads db 9999)))
      (let [many (assoc-in db [:schema :amount :db/cardinality] :db.cardinality/many)]
        (assert (= [120] (:amount (d/entity many 7001))))
        (assert (= 120 (:amount (d/entity db 7001)))))
      ;; A walk over missing IDs must be bounded too.
      (doseq [id (range 8000 8300)] (assert (nil? (d/entity db id))))
      (assert (cached? db 8299))
      (assert (not (cached? db 7001)))
      (doseq [weight [nil 1048577]]
        (with-redefs [cache/footprint (fn [_] weight)]
          (assert (not (cached? db 9000)))
          (assert (not (cached? db 9000)))))
      (with-redefs [cache/footprint (fn [_] 600000)]
        (d/entity db 9001)
        (d/entity db 9002)
        (assert (cached? db 9002))
        (assert (not (cached? db 9001)))))
    (finally (d/close! c) (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs")))))
