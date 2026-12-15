(ns example.restart (:require [datom :as d] [datom.query.live :as live] [datom.store.durable :as disk]))
(def path (str (ec.sys/tmp-dir) "/datom-demo-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(def schema (conj live/schema {:db/ident :status :db/valueType :db.type/keyword :db/index true}))
(defn open [] (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(def query '[:find ?id :where [?id :status :open]])
(try
  (let [c (open)]
    (try
      ;; This fixture owns a fresh store and all IDs. Use transact! for user input.
      (d/load-facts! c (mapv (fn [id] {:db/id id :status :open}) (range 10 13)))
      (let [v (live/materialize (d/db c) query)]
        (println "Saved" (:rows v))
        (live/save! c "open" v))
      (d/transact! c [{:db/id 11 :status :closed}])
      (disk/checkpoint! (:store c))
      (finally (d/close! c))))
  (let [c (open)]
    (try
      (let [db (d/db c) view (live/restore db "open" query)]
        (assert (live/verify! view db))
        (assert (= #{[11]} (:removed view)))
        (println "Restored" (:rows view) "Withdrawn" (:removed view)))
      (finally (d/close! c))))
  (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))
