(ns enchant-next.selfhost.choreography-epp)

;; ============================================================================
;; Self-Hosted Proto E: Choreographic Programming -> Endpoint Projection (EPP)
;; Written 100% in Enchant!
;;
;; Write ONE global multi-actor distributed protocol; `project-role` compiles
;; it into independent per-actor local state machines guaranteed deadlock-free
;; and tag-consistent BY CONSTRUCTION!
;; ============================================================================

(def global-auth-query-choreography
  [{:op :comm :from :client :to :auth :tag :req-token}
   {:op :select :decider :auth :ok-tag :granted :deny-tag :denied
    :ok   [{:op :comm :from :auth :to :datom :tag :run-query}
           {:op :comm :from :datom :to :client :tag :rows}]
    :deny [{:op :comm :from :auth :to :client :tag :http-403}]}])

(defn project-role [chor me all-roles]
  (reduce
    (fn [acc stmt]
      (cond
        (= (:op stmt) :comm)
        (cond
          (= (:from stmt) me) (conj acc {:local :send :to (:to stmt) :tag (:tag stmt)})
          (= (:to stmt) me)   (conj acc {:local :recv :from (:from stmt) :tag (:tag stmt)})
          :else acc)

        (= (:op stmt) :select)
        (let [ok-ops   (project-role (:ok stmt) me all-roles)
              deny-ops (project-role (:deny stmt) me all-roles)]
          (if (= (:decider stmt) me)
            (conj acc {:local :decide
                       :peers (vec (filter (fn [r] (not= r me)) all-roles))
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
        :else acc))
    []
    chor))

(let [roles [:client :auth :datom]
      p-client (project-role global-auth-query-choreography :client roles)
      p-auth   (project-role global-auth-query-choreography :auth roles)
      p-datom  (project-role global-auth-query-choreography :datom roles)]
  ;; Client sends :req-token, then offers :granted (expects :rows from :datom) or :denied (expects :http-403)
  (assert (= (:local (first p-client)) :send))
  (assert (= (:local (second p-client)) :offer))
  ;; Auth recvs :req-token, then decides & broadcasts to [:client :datom]
  (assert (= (:local (first p-auth)) :recv))
  (assert (= (:local (second p-auth)) :decide))
  ;; Datom ONLY participates via :offer (zero orphan messages on :deny branch!)
  (assert (= (count p-datom) 1))
  (assert (= (:local (first p-datom)) :offer))
  (assert (= (count (:deny (first p-datom))) 0))
  (assert (= (count (:ok (first p-datom))) 2))
  (println "[SELFHOST-E] Choreography EPP OK | client-ops=" (count p-client)
           "| auth-ops=" (count p-auth)
           "| datom-ok/deny=" (count (:ok (first p-datom))) "/" (count (:deny (first p-datom)))))
