(ns dev.review.internal
  "The decision relation is shared by replay, admissible answers and exploration."
  (:require [logic :as logic]))

(def transitions
  [[:prepare :prepared :check] [:check :passed :verify]
   [:prepare :object :objection] [:check :object :objection] [:verify :object :objection]
   [:verify :verified :awaiting-approval]
   [:objection :revise :prepare] [:objection :abandon :rejected]
   [:awaiting-approval :revise :prepare] [:awaiting-approval :abandon :rejected]
   [:awaiting-approval :approve :publish] [:publish :unknown :reconciling]
   [:reconciling :unknown :reconciling] [:reconciling :absent :publish]
   [:reconciling :confirmed :published] [:publish :confirmed :published]])

(defn routes [s event]
  (let [edges (if (>= (:round s 1) (:max-rounds s 3))
                (remove #(= :revise (second %)) transitions) transitions)]
    (vec (logic/run* (count transitions)
           (fn [q] (logic/fresh1
                     (fn [next]
                       (let [pattern (if event [(:status s) event q] [(:status s) q next])]
                         (logic/disj* (map #(logic/=== pattern %) edges))))))))))

(defn advance [s {:keys [event facts t after]}]
  (when-not (= after (:basis s)) (throw "Discontinuous review history"))
  (let [phase (case event :failed :failed :halt :halted
                (or (first (routes s event)) (throw "Invalid review transition")))
        base (if (= event :revise)
               (-> s (update :round inc) (dissoc :digest :candidate :report :verdict :objection))
               s)]
    (assoc (merge base facts) :status phase :basis t)))

(defn passed? [digest r]
  (and (= digest (get r :digest digest))
       (true? (:ok r)) (not (:error r)) (not (:skipped r))
       (not (contains? #{:skipped :failed :unconfigured} (:status r)))))

(defn confirmed? [digest r]
  (and (some? digest) (passed? digest r) (not= :absent (:outcome r))
       (if (some? (:released r)) (= digest (:released r)) (boolean (:receipt r)))))
