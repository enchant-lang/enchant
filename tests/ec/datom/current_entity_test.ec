(ns datom.current-entity-test
  (:require [datom :as d] [datom.db :as db] [datom.change.current-read :as cr]
            [datom.store :as store] [datom.store.durable :as disk]
            [datom.index.derived :as derived] [datom.index :as index]
            [datom.schema.marks :as marks] [datom.time :as time]))

(def schema [{:db/ident :item/key :db/valueType :db.type/string :db/unique :db.unique/identity}
             {:db/ident :item/n :db/valueType :db.type/long}
             {:db/ident :item/no :db/valueType :db.type/boolean}
             {:db/ident :item/notes :db/valueType :db.type/string :db/cardinality :db.cardinality/many}])
(def path (store/fresh-path ".current-entity"))
(def id 7001)
(defn reference [snapshot]
  (first (db/entities snapshot [id])))
(defn check-hot [snapshot]
  (let [pages (atom 0) page store/page-datoms scan index/scan
        want (reference snapshot)]
    (with-redefs [store/page-datoms (fn [s lo after hi limit]
                                     (assert (= 1 limit))
                                     (swap! pages inc)
                                     (page s lo after hi limit))
                  index/scan (fn [s idx & args]
                               (assert (not= :eavt idx))
                               (apply scan s idx args))]
      (let [r (marks/with-tracking #(d/entity snapshot [:item/key "A"]))]
        (assert (= :all (get (:reads r) (store/identity-of (:store snapshot)))))
        (assert (= want (d/entity snapshot id)))
        (assert (= false (:item/no want)))
        (assert (= 4 @pages))))))

(let [c (d/connect-with (disk/open path {:layout :paged-ranges}) schema)]
  (try
    (d/transact! c [{:db/id id :item/key "A" :item/no false}])
    (doseq [i (range 20)]
      (d/transact! c [[:db/add id :item/n i] [:db/add 7002 :item/n i]]))
    (d/transact! c [[:db/retract 7002 :item/n 19]])
    (assert (= {:entity nil} (cr/projected-entity (d/db c) 7002)))
    (assert (nil? (d/entity (d/db c) 7002)))
    (let [snapshot (d/db c) read-record derived/get-record]
      (check-hot snapshot)
      (doseq [view [(time/since snapshot (dec (d/basis-t snapshot)))
                    (time/valid-at snapshot 900) (time/valid-between snapshot 100 900)]]
        (assert (nil? (cr/projected-entity view id)))
        (assert (= (reference view) (d/entity view id))))
      (with-redefs [derived/get-record
                    (fn [s k] (when-not (= k [:datom.current/pair id :item/n]) (read-record s k)))]
        (assert (nil? (cr/projected-entity snapshot id)))
        (assert (= (reference snapshot) (d/entity snapshot id))))
      ;; Advance after reading a coverage marker and before fetching its pair.
      (let [once (atom true)]
        (with-redefs [derived/get-record
                      (fn [s k]
                        (when (and @once (= k [:datom.current/pair id :item/n]))
                          (reset! once false)
                          (d/transact! c [[:db/retract id :item/n 19]]))
                        (read-record s k))]
          (assert (= 19 (:item/n (d/entity snapshot [:item/key "A"]))))
          (assert (not @once))))
      (let [later (d/db c)]
        (assert (= {:db/id id :item/key "A" :item/no false} (d/entity later id)))
        (assert (= (reference later) (d/entity later id)))
        (assert (= 19 (:item/n (d/entity snapshot id)))))
      (d/transact! c [[:db/add id :item/notes "z"] [:db/add id :item/notes "a"]])
      (let [many (d/db c)]
        (assert (nil? (cr/projected-entity many id)))
        (assert (= (reference many) (d/entity many id)))))
    (finally (d/close! c) (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs")))))
