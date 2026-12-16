(ns example.cross-desk
  "Pair every person at desk seven with every person at desk eight."
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.change.dbsp.product :as product] [datom.query.live :as live]))

(def query '[:find (count ?mentor) :with ?learner
             :where [?mentor :person/desk 7] [?learner :person/desk 8]])
(def plan (product/plan "mentoring" [["east" 1] ["west" 1]] query))
(def root (store/fresh-path ".mentoring"))
(defn office [name desk]
  (let [c (d/connect-with (disk/open (str root "/" name) {:layout :paged-ranges})
                          (conj product/schema {:db/ident :person/desk :db/valueType :db.type/long
                                                :db/index true :live/track true}))]
    (d/transact! c [[:db/add 10 :product/origin [name 1]]
                    [:db/add 11 :person/desk desk] [:db/add 12 :person/desk desk]])
    c))

(try
  (let [east (office "east" 7) west (office "west" 8)]
    (try
      (let [e (product/resume (d/db east) plan nil)
            w (product/resume (d/db west) plan nil)
            before (product/combine plan (product/sample! east plan e) (product/sample! west plan w))]
        ;; Neither office can form a pair alone.
        (assert (= #{} (:rows e) (:rows w)))
        (assert (= #{[4]} (product/rows plan before)))
        (println "Pairs across offices" (product/rows plan before))
        (let [move (d/transact! east [[:db/add 11 :person/desk 8]])
              next (live/advance e move)
              recovered (product/resume (d/db east) plan before)
              after (product/combine plan before (product/sample! east plan recovered))]
          (assert (= [1 1] (:factors next) (:factors recovered)))
          (assert (zero? (:pages recovered)))
          (assert (= #{[3]} (product/rows plan after)))
          (assert (= after (product/combine plan after before)))
          (println "After one move and a missed report" (product/rows plan after)
                   "recovery probes" (:probes recovered))))
      (finally (d/close! east) (d/close! west))))
  (finally (ec.io.files/rm-rf root)))
