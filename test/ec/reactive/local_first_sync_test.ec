(ns test.ec.reactive.local-first-sync-test
  (:require [ec.data.history :as img]
            [ec.concurrent.cluster.sync :as sync]))

;; ============================================================================
;; Frontier 10 Production Test (100% Pure Enchant):
;;   `ec.concurrent.cluster.sync` — Local-First Isomorphic Edge <-> Native Server Sync
;;     1) Identical `ec.data.history` + `ec.data.views` + `ec.data.history/putback` on Edge & Server
;;     2) Offline 0 ms local edits + local lens rejection/acceptance
;;     3) Concurrent server mutations while Edge is offline
;;     4) O(|Delta|) binary `term-encode` sync -> bit-identical worlds & DBSP views!
;; ============================================================================

(let [plan [{:op :filter    :pred (fn [r] (> (:amt r) 0))}
            {:op :group-sum :group-fn :region :val-fn :amt}]
      srv-rep  (sync/make-replica plan)
      edge-rep (sync/make-replica plan)
      seed     [[:add :ord/1 :row {:id :ord/1 :region :eu :amt 100}]
                [:add :cfg/tax :bps 500]]
      _        (sync/apply-local! srv-rep seed)
      srv      (sync/mount-sync-server! srv-rep)]
  (try
    (assert (:ok (sync/sync-now! edge-rep (:url srv))))
    ;; 1. Edge goes OFFLINE: local putback validation rejects 99999 and accepts 750
    (let [lens (img/project-editable {:db/id :cfg/tax :bps 500}
                                     :bps identity identity
                                     (fn [v] (and (int? v) (>= v 0) (<= v 5000))))
          bad  (sync/apply-putback-local! edge-rep lens 99999)
          ok   (sync/apply-putback-local! edge-rep lens 750)
          _    (sync/apply-local! edge-rep [[:add :ord/2 :row {:id :ord/2 :region :eu :amt 250}]])]
      (assert (= (:ok bad) false) "offline edge must reject invalid putback locally")
      (assert (= (:ok ok) true))
      (assert (= (get (:totals (sync/snapshot edge-rep)) :eu) 350)))

    ;; 2. Meanwhile Server receives concurrent transactions from another client!
    (sync/apply-local! srv-rep [[:add :ord/3 :row {:id :ord/3 :region :us :amt 400}]
                                [:add :ord/4 :row {:id :ord/4 :region :eu :amt 50}]])

    ;; 3. Edge reconnects and syncs ONLY O(|Delta|) binary datoms!
    (let [res (sync/sync-now! edge-rep (:url srv))
          es  (sync/snapshot edge-rep)
          ss  (sync/snapshot srv-rep)]
      (assert (= (:ok res) true))
      (assert (= (:sent-datoms res) 2))
      (assert (= (:recv-datoms res) 2))
      (assert (= (:world es) (:world ss)) "Edge and Server bitemporal worlds must converge bit-identically")
      (assert (= (:totals es) (:totals ss)) "Edge and Server DBSP views must converge bit-identically")
      (assert (= (get (:totals es) :eu) 400))
      (assert (= (get (:totals es) :us) 400))
      (println "ALL local_first_sync_test checks passed!"
               {:wire-bytes (:wire-bytes res) :reactor (:reactor srv)}))
    (finally
      (sync/stop-sync-server! srv))))

(let [server (sync/make-replica [])
      edge (sync/make-replica [])
      srv (sync/mount-sync-server! server)]
  (try
    (doseq [n [1 2 3]] (sync/apply-local! server [[:add :code :version n]]))
    (assert (:ok (sync/sync-now! edge (:url srv))))
    (let [im (:image @(:state edge))]
      (assert (= [1 2 3] (mapv (fn [basis] (get-in (img/as-of im basis) [:code :version])) [1 2 3]))))
    (sync/apply-local! edge [[:add :code :version 4]])
    (sync/apply-local! server [[:add :code :version 5]])
    (assert (= :write-conflict (:error (sync/sync-now! edge (:url srv)))))
    (assert (= 4 (get-in (sync/snapshot edge) [:world :code :version])))
    (assert (= 5 (get-in (sync/snapshot server) [:world :code :version])))
    (let [review (sync/review-conflict edge (:url srv))]
      (assert (= 5 (get-in review [:world :code :version])))
      (sync/apply-local! edge [[:add :note :text "draft"]])
      (assert (= :stale-review (:error (sync/resolve-conflict! edge review []))))
      (assert (:ok (sync/resolve-conflict! edge (sync/review-conflict edge (:url srv))
                     [[[:add :note :text "draft"]]])))
      (assert (:ok (sync/sync-now! edge (:url srv))))
      (assert (= (:world (sync/snapshot edge)) (:world (sync/snapshot server)))))
    (finally (sync/stop-sync-server! srv))))
