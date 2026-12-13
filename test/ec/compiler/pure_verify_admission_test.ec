(ns ec.compiler.pure-verify-admission-test
  (:require [ec.dev.check.verify :as v] [ec.dev.check.verify.admission :as a]
            [ec.dev.check.verify.smt :as smt]))
(def stable {:state-vars ['pos] :init-formula '(= pos 0) :inv-formula '(>= pos 0) :transitions [{:name :tick :guard '(>= pos 0) :step '(= pos_next (+ pos 1))}]})
(defn status [spec] (:modality (v/prove-model spec)))
(assert (= :proven (status stable)))
(assert (= :refuted (status (assoc stable :safety-formula false))))
(assert (= :error (status (assoc stable :state-vars ['other]))))
(assert (= :error (status (assoc stable :state-vars {'pos 'p 'y 'p}))))
(assert (= :error (status (assoc stable :state-vars {'pos 'y 'y 'p}))))
(assert (= :unknown (status (assoc stable :init-formula false))))
(assert (= :unknown (:modality (v/forall (v/gen-int 0 500) (fn [_] false) {:trials 0}))))
(assert (= :unknown (:modality (smt/prove [] '(= (identity 1) 1)))))
(let [report (v/verify-source "try.ec"
               "(ns demo)
                (defn guarded ([x] :when (> x 0) (quot 1 x)) ([y] 0))
                (defn index [] (nth [1] 5))
                (defn heap {:bound {:base 64 :per-elem 0 :max-n 1 :budget 64}} [x] (vec x))
                (defn incomplete ([x] :when (> x 0) (quot 1 x)))")]
  (assert (= [:proven :refuted :unknown :unknown] (mapv :modality (:reports report)))))
(doseq [guard (range -2 4) delta (range -3 4)]
  (let [r (a/check-counter {:guard guard :delta delta :bindings []})]
    (assert (= (if (< (+ (max 0 guard) delta) 0) :refuted :proven) (:modality r)))))
(assert (= :error (:modality (a/check-counter {:guard 2 :delta -2 :bindings [{:grade 1 :uses 2}]}))))
(assert (= :unknown (:modality (a/check-counter {:guard 0.5 :delta -1 :bindings []}))))
