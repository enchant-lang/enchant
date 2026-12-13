(ns ec.dev.check.verify.admission
  "Check a guarded integer counter transition. No compiler authority.
   The counter is a mathematical integer. Machine overflow is a separate law."
  (:require [ec.dev.check.verify :as verify]
            [ec.dev.check.verify.smt :as smt]
            [ec.dev.check.verify.kernel :as kernel]
            [formal.term :as term] [formal.evaluate :as evaluate]
            [formal.obligation-policy :as policy]))

(defn- admitted-int? [v] (and (int? v) (<= -1000000000 v 1000000000)))

(defn check-counter
  "For every integer n >= 0 satisfying n >= guard, does n + delta stay
   nonnegative? A suggested stronger guard is never silently substituted."
  [{:keys [guard delta bindings]}]
  (if-not (and (admitted-int? guard) (admitted-int? delta) (vector? bindings)
               (every? #(and (int? (:uses %)) (<= 0 (:uses %) 1000000)
                             (admitted-int? (get % :eps-milli 0))) bindings)
               (<= (count bindings) 1024))
    {:modality :unknown :reason :outside-profile}
    (let [lo (max 0 guard)
          interval-min (+ lo delta)
          grades (verify/check-qtt bindings 0)
          ;; One predecessor step is exact for this monotone translation.
          barrier (max 0 (- 0 delta))
          result {:minimum interval-min :sufficient-guard barrier :grades grades
                  :scope :guarded-integer-counter :compiler-proof-authority false}]
      (if-not (:ok grades)
        (assoc result :modality :error :reason :grade)
        (let [premises [(list '>= 'n 0) (list '>= 'n guard)]
              claim (list '>= (list '+ 'n delta) 0)
              candidate (smt/prove premises claim)
              x (term/variable "n" term/Int)
              enabled (term/all [(term/ge x (term/int 0)) (term/ge x (term/int guard))])
              safe (term/ge (term/add x (term/int delta)) (term/int 0))
              point {"n" lo}
              feasible (= true (evaluate/value enabled point))
              violation (and feasible (= false (evaluate/value safe point)))
              proof (:certificate candidate)
              checked (and (= :proven (:modality candidate))
                           (= (:problem proof) (smt/compile-problem (conj premises (list 'not claim)) {}))
                           (:proved (kernel/check-unsat (:problem proof) (:proof proof))))
              verdict (policy/judge :reject
                                    {:status (if checked :checked :unconfirmed)
                                     :kind :conditional-entailment}
                                    {:feasibility (if feasible :witnessed :unknown)})]
          (cond
            (and violation checked) (assoc result :modality :error :reason :conflicting-evidence)
            violation (assoc result :modality :refuted :witness point)
            (and (>= interval-min 0) (= :accepted (:status verdict)))
            (assoc result :modality :proven :certificate proof :judgment verdict)
            :else (assoc result :modality :unknown :judgment verdict)))))))
