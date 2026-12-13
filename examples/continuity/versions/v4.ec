;; Recovery is a new compatible version derived from CURRENT receipts.
(ns continuity.orders (:require [proc.evolve :as evolve] [continuity.receipts :as receipts]))
(defn finish-job [job] {:id (:demo/id job) :version 4})
(defn job-handler [] finish-job)
(defn accepts [m]
 (and (ec.core.types/map? m)
      (or (ec.core.compare/= :inspect (maps/get :op m nil))
          (and (ec.core.compare/= :order (maps/get :op m nil)) (ec.core.types/binary? (maps/get :id m nil))
               (ec.core.types/integer? (maps/get :cents m nil)) (> (maps/get :cents m nil) 0)))))
(defn check-state [s]
 (and (ec.core.types/map? s) (maps/get :store s nil)
      (ec.core.types/integer? (maps/get :orders s nil)) (ec.core.types/integer? (maps/get :gross-cents s nil))
      (>= (maps/get :gross-cents s nil) 0)))
(defn check-reply [r]
 (and (ec.core.types/map? r) (ec.core.types/integer? (maps/get :orders r nil))
      (ec.core.types/integer? (maps/get :gross-cents r nil))))
(defn migrate-state [s] (receipts/recover-state s))
(defn upcast [m] m)
(defn downcast [r] r)
(defn handler [m s]
 (if (ec.core.compare/= :inspect (maps/get :op m nil))
  {:reply {:orders (maps/get :orders s nil) :gross-cents (maps/get :gross-cents s nil)} :state s}
  (let [t (receipts/record! (maps/get :store s nil) (maps/get :id m nil) (maps/get :cents m nil))
        next (maps/put :orders (:orders t) (maps/put :gross-cents (:cents t) s))]
   {:reply {:orders (:orders t) :gross-cents (:cents t)} :state next})))
(defn definition [digest]
 (evolve/prepare-spec {:version 4 :digest digest :accept? accepts :check-state check-state :check-reply check-reply
                      :migrate-state migrate-state :upcast upcast :downcast downcast :handler handler}))
