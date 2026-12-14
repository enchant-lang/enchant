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

;; A stale authority response cannot revive a subscription after it has
;; observed a different grant. Test each check on the release path.
(defn check-revision [[channel phase revision]]
  (let [sample (atom nil) graphs (atom 0)
        resolve (fn [] (if (and @sample (= phase (swap! sample inc))) revision "one"))
        tick {:proof {} :rows {"visible" ["free"]} :reads 1
              :graph query :basis 2 :at 10 :valid-until 20}]
    (with-redefs [rel/graph (fn [& _] query)
                  rel/run-graph! (fn [& _] (swap! graphs inc) tick)
                  d/db identity d/basis-t (fn [_] 2) cc/now (fn [] 12)]
      (let [send (if (= channel :roots)
                   (let [f (public/subscribe {} {} query resolve (fn [_] true) 5)]
                     (fn [] (seq (:rows (f 1 {})))))
                   (let [f (public/count-channel {} {} query resolve last
                             (fn [_] {:counts {"free" 1}}) {"free" 1} 5)]
                     (fn [] (seq (:edits (f 1 {} nil))))))
            initial (send)
            _ (reset! sample 0)
            withdrawn (send)
            count-before @graphs
            _ (reset! sample nil)
            retry (send)]
        (and (some? initial) (nil? withdrawn)
             (if revision (and (nil? retry) (= count-before @graphs))
               (some? retry)))))))

(let [cases (vec (for [channel [:roots :counts] phase [1 2 3] revision [nil "two"]]
                   [channel phase revision]))
      proof (model/forall (model/gen-elements cases) check-revision {})]
  (assert (= :proven-bounded (:modality proof)))
  (assert (= 12 (:tried proof))))

;; Delayed serialization must withhold the rows even from the transport.
(with-redefs [cc/now (fn [] 20)]
  (let [frame (fn [until] (public/browser-frame {:position 3 :until until :rows #{"task"}} {"task" 7}))]
    (assert (= [[7 "ready"]] (:edits (frame 21))))
    (assert (= {:op "selection" :kind "snapshot" :position 3 :until 0 :edits [[7 nil]]}
               (frame 20) (frame 19)))))
