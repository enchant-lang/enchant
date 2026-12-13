(ns ec.reactive.dbsp-and-choreography-test
  (:require [ec.data.views :as dbsp]
            [ec.runtime.concurrent.choreography :as chor]))

;; 1. DBSP Z-Set Incremental Group-Sum + Minimal DOM Patch
(let [k->g {1 :north 2 :south 3 :north}
      s0 (dbsp/init-group-sum [[10 1 500] [11 2 300] [12 3 250]] k->g)
      render (fn [g tot] [:patch (str "#g-" (name g)) tot])
      r1 (dbsp/step-delta s0 {:key 1 :val 150 :weight 1} render)
      r2 (dbsp/step-delta (:state r1) {:key 3 :val 250 :weight -1} render)]
  (assert (= (:total r1) 900))
  (assert (= (:patch r1) [:patch "#g-north" 900]))
  (assert (= (:total r2) 650))
  (assert (= (get-in (:state r2) [:totals :south]) 300)))

;; 2. Choreographic Endpoint Projection (Client / Auth / Datom)
(let [proto [{:op :comm :from :client :to :auth :tag :login}
             {:op :select :decider :auth :ok-tag :ok :deny-tag :deny
              :ok   [{:op :comm :from :auth :to :datom :tag :q}
                     {:op :comm :from :datom :to :client :tag :rows}]
              :deny [{:op :comm :from :auth :to :client :tag :err-403}]}]
      proj (chor/project-all proto [:client :auth :datom])]
  (assert (= (count (:client proj)) 2))
  (assert (= (count (:auth proj)) 2))
  (assert (= (count (:datom proj)) 1))
  (assert (= (count (:deny (first (:datom proj)))) 0))
  (assert (= (count (:ok (first (:datom proj)))) 2)))

:ok
