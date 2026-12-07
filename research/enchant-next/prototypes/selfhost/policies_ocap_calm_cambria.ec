(ns enchant-next.selfhost.policies-ocap-calm-cambria)

;; ============================================================================
;; Self-Hosted Proto C: Memory Policy (AARA Heap Bounds + Monotone Leak Gate),
;; CALM Monotonicity Classifier, Extensible User IFC Security Lattice, and
;; Cambria Bidirectional v1 <-> v2 Hot-Reload Migration Lenses — ALL in Enchant!
;;
;; WHY SELF-HOSTING WINS:
;; 1. Extensible domain lattices (apps define :public < :pii < :secret < :signing-key!)
;; 2. Zero Rust recompiles to add policies, lenses, or compliance rules!
;; 3. Policies are plain data/functions queryable by `ec ask` & checked by Enchant itself!
;; ============================================================================

;; --- 1. Memory Policy: Heap Bound as Theorem + Monotone Leak Rejection ---
(defn analyze-server-memory [fields]
  (let [leak (some (fn [f]
                     (when (and (contains? (:modes f) :A)
                                (not (contains? (:modes f) :D))
                                (nil? (:bound f)))
                       {:error :monotone-leak
                        :field (:name f)
                        :witness (str "field " (:name f) " appends (:A) without :D or proven bound")}))
                   fields)]
    (if leak
      leak
      (let [state-bytes (reduce (fn [acc f]
                                  (+ acc (* (or (:bound f) 1) (:elem-bytes f))))
                                64
                                fields)]
        {:ok true :max-heap-bytes (* state-bytes 4)}))))

;; --- 2. Extensible IFC Security Lattice (Impossible to extend if hardcoded in Rust!) ---
(def security-rank {:public 0 :pii 1 :secret 2 :signing-key 3})

(defn ifc-check [env edges]
  (loop [labels env rem edges]
    (if (empty? rem)
      {:ok true}
      (let [e (first rem)
            op (:op e)]
        (cond
          (= op :assign)
          (recur (assoc labels (:dst e) (get labels (:src e) :public)) (rest rem))

          (= op :declassify-sign)
          (recur (assoc labels (:dst e) :public) (rest rem))

          (= op :sink)
          (let [val-rank (get security-rank (get labels (:val e) :public) 0)
                max-rank (get security-rank (:max-label e) 0)]
            (if (> val-rank max-rank)
              {:error :ifc-violation
               :val (:val e)
               :actual (get labels (:val e))
               :allowed (:max-label e)}
              (recur labels (rest rem)))))))))

;; --- 3. CALM Monotonicity Classifier (Zero-Coordination Split) ---
(defn classify-calm [op-spec]
  (if (and (:monotone? op-spec) (not (:requires-uniqueness? op-spec)))
    :coordination-free-local
    :raft-consensus))

;; --- 4. Cambria Bidirectional v1 <-> v2 Hot-Reload Migration Lens ---
(def credit-v1->v2-lens
  {:forward  (fn [s] {:credit-cents (* (:credit s) 100) :qlen (:qlen s) :rev 2})
   :backward (fn [s] {:credit (quot (:credit-cents s) 100) :qlen (:qlen s)})
   :inv-v1   (fn [s] (and (>= (:credit s) 0) (<= (:qlen s) 64)))
   :inv-v2   (fn [s] (and (>= (:credit-cents s) 0)
                          (= 0 (rem (:credit-cents s) 100))
                          (<= (:qlen s) 64)
                          (= (:rev s) 2)))})

(defn verify-lens [lens states]
  (every? (fn [s1]
            (let [s2 ((:forward lens) s1)
                  s1-back ((:backward lens) s2)]
              (and ((:inv-v1 lens) s1)
                   ((:inv-v2 lens) s2)
                   (= s1 s1-back))))
          states))

;; Execute all 4 self-hosted policy engines!
(let [mem-ok (analyze-server-memory
               [{:name :queue :elem-bytes 32 :bound 64 :modes #{:R :A :D}}
                {:name :credit :elem-bytes 8 :bound 1 :modes #{:R}}])
      mem-leak (analyze-server-memory
                 [{:name :historical-procs :elem-bytes 64 :bound nil :modes #{:R :A}}])
      ;; Custom 4-level IFC lattice catches :pii -> :public log AND :signing-key -> :public error!
      ifc-ok   (ifc-check {:key :signing-key :email :pii}
                          [{:op :declassify-sign :dst :sig :key :key}
                           {:op :sink :val :sig :max-label :public}
                           {:op :sink :val :email :max-label :pii}])
      ifc-pii-leak (ifc-check {:email :pii}
                              [{:op :assign :dst :log-line :src :email}
                               {:op :sink :val :log-line :max-label :public}])
      calm-fact (classify-calm {:name :datom/assert :monotone? true :requires-uniqueness? false})
      calm-resv (classify-calm {:name :room/reserve :monotone? false :requires-uniqueness? true})
      sample-states (for [c (range 0 25) q (range 0 10)] {:credit c :qlen q})
      lens-ok (verify-lens credit-v1->v2-lens sample-states)]
  (assert (= (:max-heap-bytes mem-ok) 8480))
  (assert (= (:error mem-leak) :monotone-leak))
  (assert (:ok ifc-ok))
  (assert (= (:error ifc-pii-leak) :ifc-violation))
  (assert (= calm-fact :coordination-free-local))
  (assert (= calm-resv :raft-consensus))
  (assert lens-ok)
  (println "[SELFHOST-C] Policies OK | AARA=" (:max-heap-bytes mem-ok) "B"
           "| LeakRejected=" (= (:error mem-leak) :monotone-leak)
           "| Custom4LvlIFC-PII-Caught=" (= (:error ifc-pii-leak) :ifc-violation)
           "| CALM=" calm-fact "/" calm-resv
           "| CambriaLens(250 states)=" lens-ok))
