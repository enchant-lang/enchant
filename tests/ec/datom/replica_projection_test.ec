(ns datom.replica-projection-test
  (:require [datom :as d] [datom.db :as db] [datom.store.durable :as disk]
            [datom.store :as store] [datom.change.current :as current] [datom.index.derived :as derived]
            [datom.schema.marks :as marks]))

(def schema [{:db/ident :item/key :db/valueType :db.type/string :db/unique :db.unique/identity}
             {:db/ident :item/status :db/valueType :db.type/long}
             {:db/ident :item/label :db/valueType :db.type/string}
             {:db/ident :item/tags :db/valueType :db.type/string :db/cardinality :db.cardinality/many}])
(def path (store/fresh-path ".fields"))
(def ref [:item/key "one"])
(defn read-fields [db] (current/lookup-fields db ref [:item/status :item/label]))
(defn failed [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn open [] (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(try
  (let [c (open)]
    (try
      (let [before (d/db c)
            first-write (d/transact! c [{:db/id -1 :item/key "one" :item/status 1 :item/label "a"}])
            eid (get (:tempids first-write) -1)
            initial {:db/id eid :item/status 1 :item/label "a"}]
        (assert (nil? (read-fields before)))
        (doseq [i (range 2 10)]
          (d/transact! c [[:db/add eid :item/status i]]))
        (let [db (d/db c) now (assoc initial :item/status 9)]
          ;; A current read cannot walk old field versions. A pinned older
          ;; view still reads the old status even when the projection moved.
          (with-redefs [db/attr-value (fn [& _] (throw (ex-info "history scan" {})))]
            (assert (= now (read-fields db))))
          (with-redefs [store/-get-many (fn [_ _] nil)]
            (assert (= now (read-fields db))))
          (with-redefs [store/-get-many (fn [_ _] [])]
            (assert (= :incomplete-batch (failed #(read-fields db)))))
          (assert (= initial (read-fields (:db-after first-write))))
          (assert (= initial (read-fields (d/as-of db (:tx first-write)))))
          (assert (= :invalid-lookup (failed #(read-fields (d/history db)))))
          (assert (= :many-valued (failed #(current/lookup-fields db ref [:item/tags]))))
          (let [tracked (marks/with-tracking #(read-fields db))]
            (assert (= now (:value tracked)))
            (assert (= #{:item/key :item/status :item/label}
                       (get (:reads tracked) (store/identity-of (:store c))))))
          (d/transact! c [[:db/retract eid :item/label "a"]])
          (assert (= now (read-fields db)))
          (assert (= (dissoc now :item/label) (read-fields (d/db c))))
          ;; Simulate a pre-projection pair. The authoritative index remains.
          (store/-delete (:store c) (derived/record-key [:datom.current/pair eid :item/status]))
          (assert (= (dissoc now :item/label) (read-fields (d/db c))))
          (disk/checkpoint! (:store c))))
      (finally (d/close! c))))
  (let [c (open)]
    (try
      (assert (= 9 (:item/status (read-fields (d/db c)))))
      (assert (nil? (:item/label (read-fields (d/db c)))))
      (finally (d/close! c))))
  (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))
