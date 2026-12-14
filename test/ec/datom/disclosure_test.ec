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

;; The public clock and slot names are independent of the private feed.
(defn count-frames [failure secret]
  (let [scope (atom "user1")
        stage (atom :ok)
        data {:proof {:private secret} :rows {"visible" [secret "free"]}
              :reads 1 :graph query :basis 2 :at 10 :valid-until 20}]
    (with-redefs [rel/graph (fn [& _] query)
                  rel/run-graph! (fn [& _] (if (= @stage :deferred) {:deferred "calendar"} data))
                  d/db identity d/basis-t (fn [_] 2) cc/now (fn [] 12)]
      (let [project (fn [_]
                      (when (= @stage :revoke) (reset! scope nil))
                      {:cursor {:private secret} :counts {"free" (if (= @stage :stale) 0 1)}})
            next (public/count-channel {} {} query (fn [] @scope) last project {"free" 42} 5)
            initial (next 1 {} nil)
            delta (next 1 {} 1)]
        (reset! stage failure)
        [initial delta (next 1 {} 2)]))))

(let [proof (model/check-non-interference
              {:public-gen (model/gen-elements [:revoke :stale :deferred])
               :secret-gen (model/gen-elements ["A" "B"])
               :system-fn count-frames :observe-fn identity} {})]
  (assert (= :proven-bounded (:modality proof))))
(doseq [failure [:revoke :stale :deferred]]
  (assert (= [{:op "counts" :kind "snapshot" :position 1 :until 17 :edits [[42 1]]}
              {:op "counts" :kind "delta" :position 2 :until 17 :edits [[42 0]]}
              {:op "counts" :kind "clear" :position 3 :until 0 :edits []}]
             (count-frames failure "private"))))
