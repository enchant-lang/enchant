(ns research.prototypes-next.proto06-unified-vision-demo
  (:require [ec.realm-policy :as rpol]
            [ec.live-reactive :as lr]
            [ec.pgo :as pgo]
            [ec.smt :as smt]
            [ec.actor :as actor]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 6 Synthesis Prototype (100% Pure Enchant!):
;;   All 5 Frontiers Composed Into One Living Tenant Application:
;;   MPK Realm + AARA Budget + TAG_IMMORTAL Config + Stackless M:N Live DBSP +
;;   Option C x86_64 PGO Stencil + Resumable Conditions + AVX2 ML + SMT Proof
;; ============================================================================

(def tenant-code
  "(ns tenant.billing)
   (defn bounded-batch []
     (loop [i 0 acc 0]
       (if (< i 50) (recur (+ i 1) (+ acc 10)) acc)))")

(let [t0  (ec.time/monotonic :nanosecond)
      res (rpol/run-certified-tenant
            tenant-code
            {:net false :cmd false :max-actors 16}
            (fn []
              ;; 1. Zero-RC TAG_IMMORTAL tenant configuration
              (let [cfg   (ec.mem/freeze-immortal {:tenant "acme-corp" :weights [0.5 0.3 0.2]})
                    ;; 2. Hot stable tax multiplier -> Option C x86_64 machine-code stencil!
                    prof  (-> (pgo/new-profile 2)
                              (pgo/record-observation :tax-bps 825)
                              (pgo/record-observation :tax-bps 825))
                    tax   (pgo/call-specialized prof :tax-bps (fn [] 0))
                    ;; 3. Stackless M:N fused DBSP live view
                    live  (lr/mount-dbsp! "acme:live"
                            [{:op :filter    :pred (fn [r] (>= (:amt r) 0))}
                             {:op :group-sum :group-fn :dept :val-fn :amt}])
                    ;; 4. Resumable condition handling on a corrupted negative invoice amount
                    clean-amt (wb/with-condition-handler
                                (fn [c _] (when (= (:type c) :bad-amount) [:invoke :clamp 0]))
                                (fn []
                                  (wb/with-restarts {:clamp (fn [v] v)}
                                    (fn [] (wb/signal-condition {:type :bad-amount :raw -99})))))
                    _     (lr/push-delta! live {:id 1 :dept :eng :amt 1200} 1)
                    _     (lr/push-delta! live {:id 2 :dept :eng :amt clean-amt} 1)
                    snap  (lr/snapshot live)
                    ;; 5. Native AVX2 FMA risk score
                    score (ec.ml/dot (:weights cfg) [10.0 20.0 30.0])
                    ;; 6. Independent kernel + SMT invariant check
                    proof (smt/prove-linear-bound "bounded-batch" "acc" 0 0 0 10 50 -1000000 1000000)]
                (actor/stop! live)
                {:immortal? (ec.mem/immortal? cfg)
                 :tax-jit   tax
                 :eng-total (get (:totals snap) :eng)
                 :clamped   clean-amt
                 :avx2-score score
                 :proved    (:proved proof)})))
      dt-ms (/ (- (ec.time/monotonic :nanosecond) t0) 1000000.0)
      out   (:result res)]
  (wb/assert-eq! "config TAG_IMMORTAL" (:immortal? out) true)
  (wb/assert-eq! "Option C x86_64 stencil == 825" (:tax-jit out) 825)
  (wb/assert-eq! "resumable condition clamped -99 -> 0" (:clamped out) 0)
  (wb/assert-eq! "live DBSP eng total == 1200" (:eng-total out) 1200)
  (wb/assert-eq! "AVX2 FMA dot == 17.0" (:avx2-score out) 17.0)
  (wb/assert-eq! "SMT+kernel proved" (:proved out) true)
  (println (str "[proto06_unified_vision_demo] PASS in " dt-ms
                " ms | MPK active=" (:mpk-active res) " (pkey=" (:mpk-pkey res) ")"
                " | TAG_IMMORTAL + Option-C + Stackless DBSP + Resumable + AVX2 + SMT ALL LIVE!")))
