(ns datom.disclosure-test
  (:require [ec.dev.check.verify.model :as model] [ec.io.api.disclosure :as public]
            [ec.io.api.relationship :as rel] [datom :as d] [connector.connected :as cc]))
(def query {:roots ["visible"] :stages []})
(defn run [permission private-value]
  (let [scope (atom "user1")
        tick {:proof {:private private-value} :rows {"visible" [private-value :free]}
              :reads 1 :graph query :basis 2 :at 10 :valid-until 20}]
    (with-redefs [rel/graph (fn [& _] query)
                  rel/run-graph! (fn [& _] tick)
                  d/db identity d/basis-t (fn [_] 2) cc/now (fn [] 12)]
      (let [next (public/subscribe {} {} query (fn [] @scope)
                   (fn [row] (reset! scope permission) (= :free (last row))) 5)]
        (next 1 {})))))
(assert (= #{"visible"} (:rows (run "user1" "secret"))))
(doseq [permission [nil "user2" "user1.v2"]]
  (assert (= {:rows #{} :added #{} :removed #{} :position 1 :until 0} (run permission "secret"))))
(let [check (fn [f] (model/check-non-interference
                       {:public-gen (model/gen-elements ["user1" "user2"])
                        :secret-gen (model/gen-elements ["A" "B"])
                        :system-fn f :observe-fn identity} {}))]
  (assert (= :proven-bounded (:modality (check run))))
  (assert (= :refuted (:modality (check (fn [p s] (assoc (run p s) :debug s)))))))
