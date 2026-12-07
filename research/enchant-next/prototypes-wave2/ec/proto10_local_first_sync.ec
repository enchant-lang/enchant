(ns research.prototypes-wave2.proto10-local-first-sync
  (:require [ec.dbsp-graph :as dg]
            [ec.image :as img]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 10 Prototype (100% Pure Enchant):
;;   Local-First Isomorphic Edge/Browser WASM <-> Native Server Sync
;;     - Edge & Server run the EXACT SAME `ec.image` + `ec.dbsp-graph` +
;;       `ec.image/putback` lens code!
;;     - Offline 0 ms local edits + local lens validation + local DBSP patches
;;     - Concurrent server mutations while Edge is offline
;;     - Minimal binary `term-encode` bitemporal datom delta sync over live HTTP
;;     - Exact convergence of BOTH bitemporal worlds AND materialized DBSP views!
;; ============================================================================

(def sales-plan
  [{:op :filter    :pred (fn [r] (> (:amt r) 0))}
   {:op :group-sum :group-fn :region :val-fn :amt}])

(defn make-replica []
  {:image (img/new-image)
   :view  (dg/compile-view sales-plan)
   :log   []})

(defn apply-datom-batch
  "Apply a vector of [:add eid :row row-map] datoms to both bitemporal `ec.image`
   and fused `ec.dbsp-graph` view in lockstep."
  [rep datoms]
  (let [txr (img/transact (:image rep) datoms)
        v2  (reduce (fn [v d]
                      (let [op (first d)
                            attr (nth d 2)
                            val  (nth d 3)]
                        (if (= attr :row)
                          (first (dg/step-delta v val (if (= op :add) 1 -1)))
                          v)))
                    (:view rep)
                    datoms)]
    {:image (:image txr)
     :view  v2
     :log   (conj (:log rep) {:tx (:tx-id txr) :datoms datoms})}))

(let [t0 (ec.time/monotonic :nanosecond)
      ;; Initial shared seed datom (tx 1) on BOTH Server and Edge
      seed-datoms [[:add :ord/1 :row {:id :ord/1 :region :eu :amt 100}]
                   [:add :cfg/tax :bps 500]]
      server-st   (atom (apply-datom-batch (make-replica) seed-datoms))
      edge-st     (atom (apply-datom-batch (make-replica) seed-datoms))
      last-sync   (atom 1)

      ;; Start Native Server `/sync` endpoint accepting binary `term-encode` deltas
      srv (ec.http/serve!
            "127.0.0.1" 0
            (fn [conn]
              (if (and (= (:method conn) "POST") (= (:path conn) "/sync"))
                (let [req          (ec.bytes/term-decode (ec.crypto/b64-decode (:body conn)))
                      client-since (:since-tx req)
                      client-ops   (:datoms req)
                      ;; Collect server datoms the client hasn't seen yet BEFORE applying client ops
                      srv-missing  (vec (mapcat :datoms
                                                (filter (fn [e] (> (:tx e) client-since))
                                                        (:log @server-st))))
                      ;; Apply client's offline datoms onto Server
                      _            (when (not (empty? client-ops))
                                     (swap! server-st apply-datom-batch client-ops))
                      new-tx       (- (:next-tx (:image @server-st)) 1)
                      resp-bin     (ec.crypto/b64-encode
                                     (ec.bytes/term-encode {:server-tx new-tx
                                                            :missing   srv-missing}))]
                  {:status 200 :resp-body resp-bin})
                {:status 404 :resp-body "not found"})))
      base (str "http://127.0.0.1:" (:port srv))]

  (try
    ;; ── 1. Edge goes OFFLINE: 0 ms local edits + identical `ec.image/putback` validation ──
    (let [t-off0 (ec.time/monotonic :nanosecond)
          bad-pb (img/putback
                   (img/project-editable
                     {:db/id :cfg/tax :bps 500}
                     :bps identity identity
                     (fn [v] (and (int? v) (>= v 0) (<= v 5000))))
                   99999)
          ok-pb  (img/putback
                   (img/project-editable
                     {:db/id :cfg/tax :bps 500}
                     :bps identity identity
                     (fn [v] (and (int? v) (>= v 0) (<= v 5000))))
                   750)
          offline-datoms (conj (:tx ok-pb)
                               [:add :ord/2 :row {:id :ord/2 :region :eu :amt 250}])
          _      (swap! edge-st apply-datom-batch offline-datoms)
          off-us (/ (- (ec.time/monotonic :nanosecond) t-off0) 1000.0)]

      (wb/assert-eq! "offline edge rejected invalid putback locally" (:ok bad-pb) false)
      (wb/assert-eq! "offline edge local DBSP updated immediately to 350"
                     (get (:group-totals (:view @edge-st)) :eu) 350)

      ;; ── 2. Meanwhile Server accepts concurrent tx from another user! ────────
      (swap! server-st apply-datom-batch
             [[:add :ord/3 :row {:id :ord/3 :region :us :amt 400}]
              [:add :ord/4 :row {:id :ord/4 :region :eu :amt 50}]])

      ;; ── 3. Edge reconnects: stream ONLY O(|delta|) bitemporal datoms over HTTP! ──
      (let [wire-req (ec.crypto/b64-encode
                       (ec.bytes/term-encode {:since-tx @last-sync
                                              :datoms   offline-datoms}))
            resp     (ec.http/request {:method "POST" :url (str base "/sync") :body wire-req})
            decoded  (ec.bytes/term-decode (ec.crypto/b64-decode (:body resp)))
            _        (when (not (empty? (:missing decoded)))
                       (swap! edge-st apply-datom-batch (:missing decoded)))
            _        (reset! last-sync (:server-tx decoded))
            edge-w   (img/as-of (:image @edge-st) (:next-tx (:image @edge-st)))
            srv-w    (img/as-of (:image @server-st) (:next-tx (:image @server-st)))
            dt-ms    (/ (- (ec.time/monotonic :nanosecond) t0) 1000000.0)]

        (wb/assert-eq! "sync HTTP 200" (:status resp) 200)
        (wb/assert-eq! "Edge & Server converged to bit-identical bitemporal worlds!" edge-w srv-w)
        (wb/assert-eq! "Edge & Server converged to bit-identical DBSP materialized views!"
                       (:group-totals (:view @edge-st))
                       (:group-totals (:view @server-st)))
        (wb/assert-eq! "EU total == 100 + 250 + 50 == 400"
                       (get (:group-totals (:view @edge-st)) :eu) 400)
        (wb/assert-eq! "US total == 400"
                       (get (:group-totals (:view @edge-st)) :us) 400)
        (println (str "[proto10_local_first_sync] PASS | offline local putback+DBSP=" off-us
                      " us | binary delta payload=" (count wire-req) " B | full Edge<->Server convergence in "
                      dt-ms " ms!"))))
    (finally
      (ec.http/stop! (:id srv)))))
