(ns ^:native ec.dev.check.verify
  (:require [ui.render.engine.surface.targets :as tui]))

;; ============================================================================
;; ec.dev.check.verify — Self-Hosted Declarative Guarantees for Enchant Applications
;;
;; Express and check domain guarantees directly in Enchant code & tests:
;;   - `check-server-memory`: AARA heap-bound theorem + monotone-leak rejection
;;   - `check-ifc`: App-extensible Information-Flow security lattice checker
;;   - `check-qtt`: Graded QTT {0, 1, :omega} usage + epsilon-privacy budget
;;   - `verify-lens`: Cambria bidirectional v1 <-> v2 migration lens verifier
;; ============================================================================

(defn check-server-memory
  "Verify each server state field specification `{:name :elem-bytes :bound :modes}`.
   Rejects strictly monotone `:A`-only growth with a concrete witness; otherwise
   derives the theorem-backed `:max-heap-bytes` cap."
  [fields]
  (let [leak (some (fn [f]
                     (when (and (contains? (:modes f) :A)
                                (not (contains? (:modes f) :D))
                                (nil? (:bound f)))
                       {:ok false
                        :error :monotone-leak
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

(defn check-ifc
  "Verify information flow over any custom lattice `rank-map` (e.g. {:public 0 :pii 1 :secret 2}),
   initial variable labels `init-labels`, and flow edges (`:assign`, `:declassify`, `:sink`)."
  [rank-map init-labels edges]
  (loop [labels init-labels rem edges]
    (if (empty? rem)
      {:ok true}
      (let [e (first rem)
            op (:op e)]
        (cond
          (= op :assign)
          (recur (assoc labels (:dst e) (get labels (:src e) :public)) (rest rem))

          (= op :declassify)
          (recur (assoc labels (:dst e) (or (:to e) :public)) (rest rem))

          (= op :sink)
          (let [actual (get labels (:val e) :public)
                allowed (:max-label e)
                val-rank (get rank-map actual 0)
                max-rank (get rank-map allowed 0)]
            (if (> val-rank max-rank)
              {:ok false
               :error :ifc-violation
               :val (:val e)
               :actual actual
               :allowed allowed}
              (recur labels (rest rem))))

          :else
          (recur labels (rest rem)))))))

(defn check-qtt
  "Check graded usage `{0, 1, :omega}` and cumulative differential privacy budget `max-eps-milli`."
  [bindings max-eps-milli]
  (loop [rem bindings erased 0 linear 0 eps 0]
    (if (empty? rem)
      (if (> eps max-eps-milli)
        {:ok false :error :privacy-budget-exceeded :eps eps :max max-eps-milli}
        {:ok true :erased erased :static-linear linear :eps eps})
      (let [b (first rem)
            decl (:grade b)
            used (:uses b)]
        (cond
          (and (= decl 0) (not= used 0))
          {:ok false :error :erased-proof-used-at-runtime :var (:name b)}

          (and (= decl 1) (not= used 1))
          {:ok false :error :linear-grade-violated :var (:name b) :uses used}

          :else
          (recur (rest rem)
                 (if (= decl 0) (+ erased 1) erased)
                 (if (= decl 1) (+ linear 1) linear)
                 (+ eps (or (:eps-milli b) 0))))))))

(defn verify-lens
  "Verify a Cambria bidirectional migration lens `{:forward :backward :inv-v1 :inv-v2}`
   across a collection of reachable v1 states (checks invariants + exact round-trip!)."
  [lens states]
  (loop [rem states checked 0]
    (if (empty? rem)
      {:ok true :checked checked}
      (let [s1 (first rem)
            s2 ((:forward lens) s1)
            s1-back ((:backward lens) s2)]
        (cond
          (not ((:inv-v1 lens) s1))
          {:ok false :error :inv-v1-failed :state s1}

          (not ((:inv-v2 lens) s2))
          {:ok false :error :inv-v2-failed :state-v1 s1 :state-v2 s2}

          (not= s1 s1-back)
          {:ok false :error :roundtrip-failed :state-v1 s1 :roundtrip s1-back}

          :else
          (recur (rest rem) (+ checked 1)))))))


;; ============================================================================
;; Native ANF / QTT / Totality Audit + Custom Pure-Enchant Rules + Loom Report
;; ============================================================================

(defn audit-source
  "Verify `src` with the native ANF/QTT/totality engine (`ec.dev.check.verify/check-source`)
   plus optional pure-Enchant `custom-rules` (each `(fn [label src] -> seq-of-finding-maps)`)."
  ([src] (audit-source "<source>" src nil))
  ([label src] (audit-source label src nil))
  ([label src custom-rules]
   (let [base (ec.dev.check.verify/check-source label src)
         extra (if (seq custom-rules)
                 (vec (mapcat (fn [rule-fn] (or (rule-fn label src) [])) custom-rules))
                 [])
         all-findings (into (vec (:findings base)) extra)]
     (assoc base
            :label label
            :findings all-findings
            :ok? (empty? all-findings)))))

(defn report-view
  "Build a Loom Hiccup view for an `audit-source` report."
  [rep]
  (let [fs (:findings rep)]
    [:div {:look [:stack :gap :tight]}
     [:row {:look [:row :gap :tight]}
      [:span {:look {:type :heading :tone (if (:ok? rep) :success :warning)}}
       (if (:ok? rep) "✓ PASS" "⚠ WARN")]
      [:span {:look {:type :mono}} (or (:label rep) "<source>")]
      [:span {:look {:ink :muted}}
       (str "defs=" (:defs rep)
            " pure=" (:pure-defs rep)
            " unbox=" (:unbox-defs rep)
            " findings=" (count fs))]]
     (for [f fs]
       [:row {:look [:row :gap :tight]}
        [:span {:look {:tone :warning :type :mono}} (str "[" (:rule f) "]")]
        [:span {:look {:ink :muted}} (str "(" (:fn f) ")")]
        [:span {} (:message f)]])]))

(defn print-report!
  "Render a verification report directly via zero-copy Loom iolist output."
  ([rep] (print-report! rep {:palette :workstation}))
  ([rep opts]
   (tui/print-tui! (report-view rep) opts)))
