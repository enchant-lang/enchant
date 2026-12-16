(ns datom.rollup-test
  (:require [datom :as d] [datom.query.live :as live]
            [datom.store :as store] [datom.store.durable :as disk]))

(def q '[:find ?g (sum ?n) :with ?j
         :where [?j :owner ?p] [?p :team ?g] [?j :hours ?n] [:not [?j :done true]]])
(def counts '[:find ?g (count ?j) :where [?p :team ?g] [?j :owner ?p] [:not [?j :done true]]])
(def schema (into live/schema
              (mapv (fn [[a t]] {:db/ident a :db/valueType t :live/track true})
                [[:owner :db.type/ref] [:team :db.type/string]
                 [:hours :db.type/long] [:done :db.type/boolean]])))
(def path (store/fresh-path ".rollup"))
(defn open [] (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(defn check-step [c v edits]
  (let [q (:query v) report (d/transact! c edits)
        db (d/db c) next (live/advance v report) gap (live/catch-up v db)
        fresh (live/materialize db q)]
    (assert (= (:rollup fresh) (:rollup next) (:rollup gap)))
    (assert (= (:rows next) (:rows gap) (:rows fresh) (d/q q db)
               (into (reduce disj (:rows v) (:removed next)) (:added next))))
    (assert (= (:added next) (:added gap)))
    (assert (= (:removed next) (:removed gap)))
    next))
(try
  (let [c (open)]
    (try
      (d/transact! c [{:db/id 20 :team "A"} {:db/id 21 :team "A"}
                      {:db/id 30 :owner 20 :hours 5} {:db/id 31 :owner 20 :hours 5}
                      {:db/id 32 :owner 21 :hours -10}])
      (let [v (live/materialize (d/db c) counts)]
        (assert (= :reference-rollup (get-in v [:plan :strategy])))
        (assert (= #{["A" 3]} (:rows v)))
        (assert (= :indexed-delta (:strategy (live/explain (d/db c)
          '[:find ?g (count ?p) :where [?p :team ?g] [?j :owner ?p]]))))
        (reduce (fn [v edits] (check-step c v edits)) v
          [[[:db/add 33 :owner 21] [:db/add 30 :done true]]
           [[:db/add 33 :owner 20] [:db/retract 20 :team "A"]]
           [[:db/retractEntity 33] [:db/add 20 :team "A"] [:db/retract 30 :done true]]])
        (live/save! c "counts" (live/materialize (d/db c) counts)))
      (let [v (live/materialize (d/db c) q)]
        (assert (= :reference-rollup (get-in v [:plan :strategy])))
        (assert (= #{["A" 0]} (:rows v)))
        (assert (= :indexed-delta (:strategy (live/explain (d/db c)
          '[:find ?g (sum ?n) :where [?j :hours ?n] [?j :owner ?p] [?p :team ?g]]))))
        (live/save! c "jobs" v))
      (d/transact! c [[:db/add 20 :team "B"]])
      (finally (d/close! c))))
  (let [c (open)]
    (try
      (let [v (live/restore (d/db c) "counts" counts)]
        (assert (= [0 #{["B" 2] ["A" 1]}] [(:job-reads v) (:rows v)])))
      (let [v (live/restore (d/db c) "jobs" q)]
        (assert (= [0 0 #{["B" 10] ["A" -10]}] [(:job-reads v) (:pages v) (:rows v)]))
        (let [w (reduce (fn [v edits] (check-step c v edits)) v
                  [[[:db/add 30 :owner 21] [:db/add 31 :hours 9] [:db/add 20 :team "C"]]
                   [[:db/add 31 :done true] [:db/retract 21 :team "A"]]
                   [[:db/add 21 :team "C"] [:db/retract 31 :done true]]
                   [[:db/retractEntity 31] [:db/add 32 :hours 0]]
                   [[:db/retract 30 :owner 21] [:db/retract 32 :hours 0]]])]
          (assert (empty? (:rows w)))
          ;; A large missed transaction must rebuild from the paged source.
          (d/load-facts! c (into [] (mapcat #(vector [:db/add % :owner 21] [:db/add % :hours 2]))
                                 (range 100 144)))
          (let [rebuilt (live/catch-up w (d/db c))]
            (assert (pos? (:pages rebuilt)))
            (assert (= #{["C" 88]} (:rows rebuilt)))
            (assert (live/verify! rebuilt (d/db c)))
            (let [read-view (live/reader c 1)]
              (assert (= :build (:method (read-view q 0))))
              (doseq [i (range 33)]
                (d/transact! c [[:db/add 21 :team (str "T" i)]]))
              (assert (= :regroup (:method (read-view q 0))))
              (assert (= :reuse (:method (read-view q 0))))
              ;; Two edits to the same job and an owner losing its label.
              (d/transact! c [[:db/add 100 :owner 20] [:db/add 100 :hours 7]
                              [:db/retract 20 :team "C"]])
              (let [db (d/db c) v (live/catch-up rebuilt db)]
                (assert (= [true 2 2 0] [(:regrouped? v) (:job-reads v) (:owner-reads v) (:pages v)]))
                (assert (= [#{["C" 88]} #{["T32" 86]}] [(:removed v) (:added v)]))
                (assert (= (:rollup (live/materialize db q)) (:rollup v)))
                (assert (live/verify! v db))
                (assert (= #{["T32" 93]} (:rows (check-step c v [[:db/add 20 :team "T32"]])))))))))
      (finally (d/close! c))))
  (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))
