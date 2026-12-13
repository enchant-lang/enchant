(ns ec.runtime.concurrent.choreography)

;; ============================================================================
;; ec.runtime.concurrent.choreography — Choreographic Programming & Endpoint Projection (EPP)
;;
;; Write a multi-actor / multi-node protocol ONCE as a global choreography;
;; `project-role` compiles it into independent per-actor local state machines
;; guaranteed deadlock-free and tag-consistent by construction.
;; ============================================================================

(defn project-role [choreography role all-roles]
  (reduce
    (fn [acc stmt]
      (let [op (:op stmt)]
        (cond
          (= op :comm)
          (cond
            (= (:from stmt) role) (conj acc {:local :send :to (:to stmt) :tag (:tag stmt)})
            (= (:to stmt) role)   (conj acc {:local :recv :from (:from stmt) :tag (:tag stmt)})
            :else acc)

          (= op :select)
          (let [ok-ops   (project-role (:ok stmt) role all-roles)
                deny-ops (project-role (:deny stmt) role all-roles)]
            (if (= (:decider stmt) role)
              (conj acc {:local :decide
                         :peers (vec (filter (fn [r] (not= r role)) all-roles))
                         :ok-tag (:ok-tag stmt)
                         :deny-tag (:deny-tag stmt)
                         :ok ok-ops
                         :deny deny-ops})
              (conj acc {:local :offer
                         :from (:decider stmt)
                         :ok-tag (:ok-tag stmt)
                         :deny-tag (:deny-tag stmt)
                         :ok ok-ops
                         :deny deny-ops})))

          :else acc)))
    []
    choreography))

(defn project-all [choreography roles]
  (reduce (fn [m r] (assoc m r (project-role choreography r roles))) {} roles))
