(ns ^:native ec.dev.check.verify.rules)

;; ============================================================================
;; ec.dev.check.verify.rules — User-Extensible Domain Rules & Kernel-Certified Pipelines
;;
;; Lets Enchant application teams add custom static guarantees (purity budgets,
;; AARA heap ceilings, naming/boundary policies) in plain `.ec` without
;; modifying or recompiling a single line of Rust!
;; ============================================================================

(defn check-source-with-rules
  "Evaluate a vector of custom rule functions `(fn [inspect-map] [findings...])`
   against `src` parsed via the zero-copy `ec.anf/inspect` bridge."
  [src rules]
  (let [info     (ec.anf/inspect src)
        findings (reduce (fn [acc rule-fn]
                           (let [res (rule-fn info)]
                             (if (vector? res)
                               (reduce conj acc res)
                               acc)))
                         []
                         rules)]
    {:ok       (empty? findings)
     :findings findings
     :info     info}))

(defn require-pure-prefix
  "Built-in rule constructor: enforce that every `defn` whose name starts with
   `prefix` is proven `pure=true` by FactTable."
  [prefix]
  (fn [info]
    (reduce (fn [acc sm]
              (if (and (ec.str/starts-with? (:name sm) prefix)
                       (not (:pure sm)))
                (conj acc {:rule :REQUIRE_PURE_PREFIX
                           :fn   (:name sm)
                           :msg  (str "function `" (:name sm) "` matches pure prefix `" prefix "` but is impure")})
                acc))
            []
            (:summaries info))))

(defn require-max-heap-bytes
  "Built-in rule constructor: enforce that every function with an AARA heap
   certificate stays within `budget-bytes`, independently re-checked via
   `ec.kernel/check-aara`."
  [budget-bytes]
  (fn [info]
    (reduce (fn [acc ac]
              (let [k (ec.kernel/check-aara
                        {:fn           (:fn ac)
                         :alloc-sites  (:alloc-sites ac)
                         :max-iters    (:max-iters ac)
                         :bytes-per-obj 64
                         :max-bytes    budget-bytes})]
                (if (:proved k)
                  acc
                  (conj acc {:rule   :AARA_BUDGET_EXCEEDED
                             :fn     (:fn ac)
                             :budget budget-bytes
                             :actual (:max-bytes ac)
                             :reason (:reason k)}))))
            []
            (:aara (:deep info)))))

(defn require-zero-witnesses
  "Built-in rule: reject any source file with a concolic counterexample witness."
  []
  (fn [info]
    (mapv (fn [w]
            {:rule    :CONCOLIC_WITNESS
             :fn      (:fn w)
             :hazard  (:hazard w)
             :witness (:witness w)})
          (:witnesses (:deep info)))))
