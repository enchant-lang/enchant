(ns datom.live-test (:require [datom :as d] [datom.query.live :as l] [datom.store.durable :as disk]))

(def schema (into l/schema
              [{:db/ident :tag :db/valueType :db.type/long :db/cardinality :db.cardinality/many}
               {:db/ident :color :db/valueType :db.type/long}
               {:db/ident :hidden :db/valueType :db.type/boolean}
               {:db/ident :noise :db/valueType :db.type/long}]))
(def queries
  ['[:find ?i ?j :where [?i :tag ?k] [?j :tag ?k] [:not [?i :hidden true]]]
   '[:find ?k (count ?i) (sum ?v) :with ?i :where [?i :tag ?k] [?i :color ?v]]
   '[:find ?i ?v :where [?i :color ?v] [(>= ?v 2)]]
   '[:find ?k :where [?i :tag ?k] [?i :color _]]])
(def path (str (ec.sys/tmp-dir) "/live-" (ec.sys/unique-id)))
(defn open [] (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(defn step [views report]
  (mapv (fn [v]
          (let [w (l/advance v report)]
            (assert (l/verify! w (:db-after report)))
            (assert (= (:rows w) (into (reduce disj (:rows v) (:removed w)) (:added w))))
            w)) views))
(try
  (let [c (open)]
    (try
      (let [initial (mapv #(l/materialize (d/db c) %) queries)
            cold (step initial (d/transact! c [{:db/id 80 :noise 10}]))]
        (assert (every? #(zero? (:visited %)) cold))
        (loop [i 0 vs cold]
          (if (= i 48)
            (do (l/save! c "test" (first vs))
                (d/transact! c [[:db/retractEntity 100] [:db/add 104 :tag 1]]))
            (let [id (+ 100 (mod (+ 3 (* i 7)) 9)) k (mod (quot i 2) 3)
                  report (d/transact! c [[(if (< (mod i 7) 4) :db/add :db/retract) id :tag k]
                                         [:db/add id :color (mod i 5)]
                                         [:db/add (+ 100 (mod i 9)) :hidden (zero? (mod i 4))]])]
              (recur (inc i) (step vs report))))))
      (finally (d/close! c))))
  (let [c (open)]
    (try
      (let [db (d/db c)]
        (assert (l/verify! (l/restore db "test" (first queries)) db))
        (assert (try (l/restore db "test" (second queries)) false
                     (catch e (= :wrong-query (:reason (ex-data e)))))))
      (finally (d/close! c))))
  (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))

;; Two snapshots are enough, even when the same many-valued entity is
;; touched twice. Mix tracked changes with ordinary :color history.
(defn tracked []
  (d/connect-with (disk/open path {:layout :paged-ranges})
    (mapv #(if (#{:tag :hidden} (:db/ident %)) (assoc % :live/track true) %) schema)))
(def literal '[:find ?i :where [101 :tag ?k] [?i :tag ?k]])
(try
  (let [c (tracked)]
    (try
      (d/transact! c [{:db/id 101 :tag [1 2] :color 5 :hidden false}
                      {:db/id 102 :tag [2 3] :color 6 :hidden false}])
      (let [db (d/db c) vs (mapv #(l/materialize db %) (conj queries literal))]
        (l/save! c "roles" (first vs))
        (d/transact! c [[:db/retract 101 :tag 1] [:db/add 101 :tag 3]
                        [:db/add 102 :hidden true] [:db/add 101 :color 7]])
        (d/transact! c [[:db/retract 101 :tag 2] [:db/add 101 :tag 4]])
        (let [after (d/db c) fresh (mapv #(l/catch-up % after) vs)]
          (assert (= [3 1 0 1 0] (mapv :entity-seeds fresh)))
          (doseq [v fresh] (assert (l/verify! v after)))
          (d/transact! c [[:db/retract 102 :hidden true]])
          (let [v (l/catch-up (first fresh) (d/db c))]
            (assert (= 1 (:entity-seeds v)))
            (assert (l/verify! v (d/db c))))))
      (finally (d/close! c))))
  (let [c (tracked)]
    (try
      (let [v (l/restore (d/db c) "roles" (first queries))]
        (assert (= 3 (:entity-seeds v)))
        (assert (l/verify! v (d/db c))))
      (finally (d/close! c))))
  (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))
