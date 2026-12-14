(ns example.live-query (:require [datom :as d] [datom.query.live :as live]))

;; Which teams have open work, and how much? Two equal amounts count twice.
(def q '[:find ?team (sum ?amount) :with ?job
         :where [?job :job/amount ?amount] [?job :job/owner ?person]
                [?person :person/team ?team] [:not [?job :job/done true]]])
(def conn (d/connect [{:db/ident :job/amount :db/valueType :db.type/long}
                      {:db/ident :job/owner :db/valueType :db.type/ref}
                      {:db/ident :person/team :db/valueType :db.type/string}
                      {:db/ident :job/done :db/valueType :db.type/boolean}]))
(try
  (d/transact! conn [{:db/id 20 :person/team "North"}
                     {:db/id 21 :job/owner 20 :job/amount 5}
                     {:db/id 22 :job/owner 20 :job/amount 5}])
  (let [v (live/subscribe! conn q)]
    (println "Plan" (select-keys (:plan v) [:order :indexes :samples]))
    (println "Before" (:rows v))
    (d/transact! conn [{:db/id 22 :job/done true}])
    (let [w (live/next! conn v 500)]
      (assert (live/verify! w (d/db conn)))
      (assert (= #{["North" 5]} (:rows w)))
      (println "One job completed" (select-keys w [:removed :added :visited]))
      (let [x (live/advance w (d/transact! conn [{:db/id 20 :person/team "South"}]))]
        (assert (live/verify! x (d/db conn)))
        (println "Owner moved" (:rows x)))))
  (finally (d/unlisten! conn) (d/close! conn)))
