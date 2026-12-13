(ns ^:native ec.dev.check.verify
  (:require [ui.render.engine.surface.targets :as tui]
            [ec.dev.check.verify.kernel :as kernel]
            [ec.dev.check.verify.smt :as smt]
            [ec.dev.check.verify.model :as model]
            [ec.dev.check.verify.contract :as contract]
            [ec.dev.check.verify.workspace :as workspace]
            [ec.dev.check.verify.datom-pack :as datom-pack]))

;; ============================================================================
;; ec.dev.check.verify — Self-Hosted Declarative & Formal Guarantees for Enchant
;; ============================================================================

(defn check-server-memory
  "Verify each server state field specification `{:name :elem-bytes :bound :modes}`.
   Rejects non-set `:modes`, negative sizes/bounds, strictly monotone `:A`-only
   growth, or unbounded dynamic fields; otherwise derives `:max-heap-bytes`."
  [fields]
  (let [bad
        (some (fn [f]
                (let [modes (:modes f)
                      eb    (:elem-bytes f)
                      bd    (:bound f)]
                  (cond
                    (not (set? modes))
                    {:ok false :error :invalid-modes :field (:name f)}

                    (not (and (int? eb) (>= eb 0)))
                    {:ok false :error :invalid-elem-bytes :field (:name f)}

                    (and (some? bd) (not (and (int? bd) (>= bd 0))))
                    {:ok false :error :invalid-bound :field (:name f)}

                    (and (contains? modes :A) (not (contains? modes :D)) (nil? bd))
                    {:ok false
                     :error :monotone-leak
                     :field (:name f)
                     :witness (str "field " (:name f) " appends (:A) without :D or proven bound")}

                    (and (contains? modes :A) (nil? bd))
                    {:ok false
                     :error :unbounded-state
                     :field (:name f)
                     :witness (str "field " (:name f) " has :A without explicit capacity :bound")}

                    :else nil)))
              fields)]
    (if bad
      bad
      (let [state-bytes (reduce (fn [acc f]
                                  (+ acc (* (or (:bound f) 1) (:elem-bytes f))))
                                64
                                fields)]
        {:ok true :max-heap-bytes (* state-bytes 4)}))))

(defn check-ifc
  "Verify information flow over any custom lattice `rank-map`, initial variable
   labels `init-labels`, and flow edges (`:assign`, `:declassify`, `:sink`).
   Fail-closed: rejects unknown labels and unknown edge ops!"
  [rank-map init-labels edges]
  (if-let [bad-init (first (remove #(contains? rank-map (second %)) init-labels))]
    {:ok false :error :unknown-label :var (first bad-init) :label (second bad-init)}
    (loop [labels init-labels rem edges]
      (if (empty? rem)
        {:ok true}
        (let [e (first rem)
              op (:op e)]
          (case op
            :assign
            (let [src-lbl (get labels (:src e))]
              (if-not (contains? rank-map src-lbl)
                {:ok false :error :unknown-label :var (:src e) :label src-lbl}
                (recur (assoc labels (:dst e) src-lbl) (rest rem))))

            :declassify
            (let [to-lbl (:to e)]
              (if-not (contains? rank-map to-lbl)
                {:ok false :error :unknown-label :dst (:dst e) :label to-lbl}
                (recur (assoc labels (:dst e) to-lbl) (rest rem))))

            :sink
            (let [actual  (get labels (:val e))
                  allowed (:max-label e)]
              (cond
                (not (contains? rank-map actual))
                {:ok false :error :unknown-label :val (:val e) :label actual}

                (not (contains? rank-map allowed))
                {:ok false :error :unknown-label :max-label allowed}

                (> (get rank-map actual) (get rank-map allowed))
                {:ok false
                 :error :ifc-violation
                 :val (:val e)
                 :actual actual
                 :allowed allowed}

                :else
                (recur labels (rest rem))))

            {:ok false :error :unknown-ifc-op :op op}))))))

(defn check-qtt
  "Check graded usage `{0, 1, :omega}` and cumulative differential privacy budget `max-eps-milli`.
   Fail-closed: rejects unknown grades and negative epsilon!"
  [bindings max-eps-milli]
  (if-not (and (int? max-eps-milli) (>= max-eps-milli 0))
    {:ok false :error :invalid-privacy-budget :max max-eps-milli}
    (loop [rem bindings erased 0 linear 0 eps 0]
      (if (empty? rem)
        (if (> eps max-eps-milli)
          {:ok false :error :privacy-budget-exceeded :eps eps :max max-eps-milli}
          {:ok true :erased erased :static-linear linear :eps eps})
        (let [b (first rem)
              decl (:grade b)
              used (:uses b)
              e-m  (or (:eps-milli b) 0)]
          (cond
            (not (contains? #{0 1 :omega} decl))
            {:ok false :error :unknown-grade :var (:name b) :grade decl}

            (not (and (int? e-m) (>= e-m 0)))
            {:ok false :error :negative-privacy-cost :var (:name b) :eps-milli e-m}

            (and (= decl 0) (not= used 0))
            {:ok false :error :erased-proof-used-at-runtime :var (:name b)}

            (and (= decl 1) (not= used 1))
            {:ok false :error :linear-grade-violated :var (:name b) :uses used}

            :else
            (recur (rest rem)
                   (if (= decl 0) (+ erased 1) erased)
                   (if (= decl 1) (+ linear 1) linear)
                   (+ eps e-m))))))))

(defn verify-lens
  "Verify a Cambria bidirectional migration lens `{:forward :backward :inv-v1 :inv-v2}`
   across a non-empty collection of reachable v1 states."
  [lens states]
  (if (empty? states)
    {:ok false :error :empty-state-set}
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
            (recur (rest rem) (+ checked 1))))))))

;; ============================================================================
;; Native ANF / QTT / Totality Audit + Custom Pure-Enchant Rules + Loom Report
;; ============================================================================

(defn audit-source
  "Verify `src` with the native ANF/QTT/totality engine (`ec.dev.check.verify/check-source`)
   plus optional pure-Enchant `custom-rules`."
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

;; ============================================================================
;; Pure-Enchant Formal Verification Facade
;; ============================================================================

(def check-certificate kernel/check-unsat)
(def check-induction kernel/check-induction)
(def check-effects kernel/check-effect-confinement)
(def check-aara kernel/check-aara-linear)

(def prove smt/prove)
(def check-sat smt/check-sat)

(def verify-defn contract/verify-defn)
(def verify-source contract/verify-source)
(def verify-fn contract/verify-fn)

(def gen-int model/gen-int)
(def gen-bool model/gen-bool)
(def gen-elements model/gen-elements)
(def gen-const model/gen-const)
(def gen-tuple model/gen-tuple)
(def gen-vec model/gen-vec)
(def gen-map model/gen-map)
(def gen-such-that model/gen-such-that)

(def forall model/forall)
(def check-model model/check-model)
(def prove-model model/prove-model-invariants)
(def replay-history model/replay-history)
(def check-linearizable model/check-linearizable)
(def check-non-interference model/check-non-interference)

(def new-workspace workspace/new-workspace)
(def apply-workspace-delta workspace/apply-delta)
(def verify-in-workspace workspace/verify-in-workspace)
(def check-effect-boundary workspace/check-effect-boundary)
(def check-only-ns-may-effect workspace/check-only-ns-may-effect)
(def check-never-reaches workspace/check-never-reaches)
(def new-ledger workspace/new-ledger)
(def record-verdict! workspace/record-verdict!)
(def stale-verdicts workspace/stale-verdicts)
(def recheck-stale! workspace/recheck-stale!)
(def ledger-summary workspace/ledger-summary)

(def gen-db datom-pack/gen-db)
(def tx-preserves? datom-pack/tx-preserves?)
(def reads-sound? datom-pack/reads-sound?)
(def query-equiv? datom-pack/query-equiv?)

(defn verdict-view
  "Build a Loom Hiccup view for a pure-Enchant modal verification report."
  [rep]
  (let [mod (:modality rep)
        tone (case mod
               :proven :success
               :proven-bounded :success
               :witnessed :info
               :refuted :danger
               :unchecked :muted
               :warning)
        badge (case mod
                :proven "✓ PROVEN"
                :proven-bounded "✓ PROVEN (BOUNDED)"
                :witnessed "◐ WITNESSED"
                :refuted "✗ REFUTED"
                :unchecked "○ UNCHECKED"
                "? UNKNOWN")]
    [:div {:look [:stack :gap :tight]}
     [:row {:look [:row :gap :tight]}
      [:span {:look {:type :heading :tone tone}} badge]
      [:span {:look {:type :mono}} (or (:fn rep) (:file rep) "<verdict>")]
      (when (:engine rep)
        [:span {:look {:ink :muted}} (str "engine=" (name (:engine rep)))])]
     (for [ch (or (:checks rep) [])]
       [:row {:look [:row :gap :tight]}
        [:span {:look {:type :mono}}
         (str "[" (if (:kind ch) (name (:kind ch)) "check") ":"
              (if (:modality ch) (name (:modality ch)) "unknown") "]")]
        (when (:witness ch)
          [:span {:look {:tone :danger :type :mono}} (str "witness=" (pr-str (:witness ch)))])
        (when (:why ch)
          [:span {:look {:ink :muted}} (:why ch)])])]))
