(ns enchant-next.selfhost.dbsp-reactive-ui)

;; ============================================================================
;; Self-Hosted Proto D: DBSP Z-Set Incremental Reactive Database -> Live Hiccup
;; DOM Patch Engine — Written 100% in Enchant!
;;
;; Mutating 1 Datom fact propagates a Z-Set delta (+1 / -1) through a bilinear
;; join+aggregate directly into a minimal LiveView DOM patch `[:patch-text ...]`
;; in O(|delta|) time with ZERO full-tree re-render and ZERO virtual-DOM diff!
;; ============================================================================

(defn zset-apply [z k w]
  (let [nv (+ (get z k 0) w)]
    (if (= nv 0) (dissoc z k) (assoc z k nv))))

(defn init-dbsp-ui [orders cust-regions]
  (let [totals (reduce (fn [acc [oid cid amt]]
                         (let [reg (get cust-regions cid)]
                           (assoc acc reg (+ (get acc reg 0) amt))))
                       {}
                       orders)]
    {:cust-regions cust-regions
     :region-totals totals}))

;; O(|delta|) DBSP step: takes a Z-Set order delta {:oid :cid :amt :w}
;; and emits ONLY the exact minimal DOM patch for the single affected region!
(defn dbsp-step-dom-patch [state delta]
  (let [reg (get (:cust-regions state) (:cid delta))
        old-tot (get (:region-totals state) reg 0)
        new-tot (+ old-tot (* (:amt delta) (:w delta)))
        next-state (assoc-in state [:region-totals reg] new-tot)
        ;; Minimal Hiccup/LiveView wire patch — zero virtual-DOM tree diff!
        dom-patch [:patch-node (str "#region-" (name reg))
                   [:span.total (str new-tot " MAD")]]]
    {:state next-state :patch dom-patch}))

(let [custs {1 :marrakech 2 :rabat 3 :marrakech}
      orders [[101 1 500] [102 2 300] [103 3 250]]
      s0 (init-dbsp-ui orders custs)
      ;; Live Datom +1 insert of 1 order for customer 1 (:marrakech)
      r1 (dbsp-step-dom-patch s0 {:oid 104 :cid 1 :amt 150 :w 1})
      ;; Live Datom -1 retraction of order 103 (250) for customer 3 (:marrakech)
      r2 (dbsp-step-dom-patch (:state r1) {:oid 103 :cid 3 :amt 250 :w -1})]
  (assert (= (get-in (:state r1) [:region-totals :marrakech]) 900))
  (assert (= (:patch r1) [:patch-node "#region-marrakech" [:span.total "900 MAD"]]))
  (assert (= (get-in (:state r2) [:region-totals :marrakech]) 650))
  (assert (= (:patch r2) [:patch-node "#region-marrakech" [:span.total "650 MAD"]]))
  ;; :rabat untouched — zero re-render work!
  (assert (= (get-in (:state r2) [:region-totals :rabat]) 300))
  (println "[SELFHOST-D] DBSP Reactive UI OK | insert-patch=" (:patch r1)
           "| retract-patch=" (:patch r2)))
