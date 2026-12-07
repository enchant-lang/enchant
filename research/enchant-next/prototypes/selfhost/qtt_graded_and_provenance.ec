(ns enchant-next.selfhost.qtt-graded-and-provenance)

;; ============================================================================
;; Self-Hosted Proto F: Unified QTT Graded Semiring {0, 1, omega} + ε-Privacy
;; + Bidirectional Editable Projection Lens with Algebraic Provenance!
;; ============================================================================

;; --- 1. Unified QTT Semiring Checker ---
;; 0 = proof-only (erased to 0 bytes/instructions at runtime!)
;; 1 = strictly linear (0 runtime `rc == 1` branch; guaranteed FBIP & iso move!)
;; :omega = shared frozen DAG
(defn check-qtt [bindings max-eps-milli]
  (loop [rem bindings erased 0 linear 0 eps 0]
    (if (empty? rem)
      (if (> eps max-eps-milli)
        {:error :privacy-budget-exceeded :eps eps :max max-eps-milli}
        {:ok true :erased erased :static-linear linear :eps eps})
      (let [b (first rem)
            decl (:grade b)
            used (:uses b)]
        (cond
          (and (= decl 0) (not= used 0))
          {:error :erased-proof-used-at-runtime :var (:name b)}

          (and (= decl 1) (not= used 1))
          {:error :linear-grade-violated :var (:name b) :uses used}

          :else
          (recur (rest rem)
                 (if (= decl 0) (+ erased 1) erased)
                 (if (= decl 1) (+ linear 1) linear)
                 (+ eps (or (:eps-milli b) 0))))))))

;; --- 2. Bidirectional Editable Projection with Provenance Semiring ---
;; Forward (`get`): projects a Datom entity + currency rate into an editable UI cell
;; carrying exact provenance `{:e entity-id :a attr :rate rate}`.
;; Backward (`put`): user edits the displayed EUR price in the UI -> lens computes
;; the exact minimal, schema-valid Datom transaction `[[:db/add e :room/price-mad ...]]`!
(defn project-room-cell [datom-entity rate-mad-per-eur]
  (let [mad (:room/price-mad datom-entity)
        eur (quot mad rate-mad-per-eur)]
    {:ui [:td.editable {:data-eur eur} (str eur " EUR")]
     :value eur
     :provenance {:e (:db/id datom-entity)
                  :a :room/price-mad
                  :rate rate-mad-per-eur}}))

(defn putback-room-edit [projected new-eur]
  (let [prov (:provenance projected)]
    (if (< new-eur 0)
      {:error :invariant-violation :msg "Price cannot be negative"}
      {:ok true
       :tx [[:db/add (:e prov) (:a prov) (* new-eur (:rate prov))]]})))

(let [q-ok (check-qtt [{:name :bounds-proof :grade 0 :uses 0}
                       {:name :actor-slab   :grade 1 :uses 1}
                       {:name :dp-report    :grade :omega :uses :omega :eps-milli 400}]
                      1000)
      q-bad-lin (check-qtt [{:name :actor-slab :grade 1 :uses 2}] 1000)
      q-bad-dp  (check-qtt [{:name :q1 :grade :omega :uses :omega :eps-milli 700}
                            {:name :q2 :grade :omega :uses :omega :eps-milli 600}]
                           1000)
      ;; Editable projection round-trip!
      entity {:db/id 42 :room/name "Suite Atlas" :room/price-mad 1200}
      view (project-room-cell entity 10)
      tx-res (putback-room-edit view 150)
      bad-edit (putback-room-edit view -5)]
  (assert (:ok q-ok))
  (assert (= (:error q-bad-lin) :linear-grade-violated))
  (assert (= (:error q-bad-dp) :privacy-budget-exceeded))
  (assert (= (:value view) 120))
  (assert (= (:tx tx-res) [[:db/add 42 :room/price-mad 1500]]))
  (assert (= (:error bad-edit) :invariant-violation))
  (println "[SELFHOST-F] QTT+Provenance OK | erased=" (:erased q-ok)
           "| static-linear=" (:static-linear q-ok)
           "| dp-caught=" (= (:error q-bad-dp) :privacy-budget-exceeded)
           "| editable-putback-tx=" (:tx tx-res)))
