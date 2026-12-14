(ns example.paths (:require [datom :as d] [datom.query.live :as live] [datom.change.dbsp.reach :as reach]))
(def c (d/connect [{:db/ident :needs :db/valueType :db.type/ref :db/cardinality :db.cardinality/many}]))
(def rules '[[(depends ?a ?b) [?a :needs ?b]]
             [(depends ?a ?b) [?a :needs ?x] (depends ?x ?b)]])
(defn check [state]
  (assert (= (:rows state) (d/q '[:find ?a ?b :in $ % :where (depends ?a ?b)] (d/db c) rules)))
  (println "Changed paths" (select-keys state [:added :removed :visited])))
(try
  (d/transact! c [[:db/add 1 :needs 2] [:db/add 2 :needs 3]
                  [:db/add 1 :needs 3] [:db/add 8 :needs 9]])
  (let [edges (live/materialize (d/db c) '[:find ?a ?b :where [?a :needs ?b]])]
    (loop [v edges r (reach/advance nil edges)
           ops [[:db/retract 1 :needs 3] [:db/add 3 :needs 1] [:db/retract 2 :needs 3]]]
      (check r)
      (when (seq ops)
        (let [next-v (live/advance v (d/transact! c [(first ops)]))]
          (recur next-v (reach/advance r next-v) (rest ops))))))
  (finally (d/close! c)))
