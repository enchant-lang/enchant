(ns api.standby-test
  (:require [examples.datom-live.desk :as desk] [gateway.client :as api]
            [integrations.preview :as access] [integrations.sync.planner :as rel]
            [integrations.sync.disclosure :as public] [integrations.sync.connected :as cc] [datom :as d]))

(defn refused? [f] (try (f) false (catch e true)))
(defn deliver [box] ((:deliver! box) (:ticket box) nil))
(defn cleared? [box]
  (let [r (deliver box)]
    (and (= ["clear" [] 0] [(:kind r) (:edits r) (:until r)]) (nil? (deliver box)))))

(with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)})
              api/call desk/reply]
  (let [ledger (access/open-ledger)
        host (desk/bind-host ledger)
        graph (rel/graph host desk/people desk/stages)
        authority (atom nil) grants (atom 0) projects (atom 0)
        resolve (fn [] (swap! grants inc) @authority)
        input (atom {:cut 1 :links {"job" "Ada"}})
        project (fn [_ _] (swap! projects inc) {:counts {"free" 1 "busy" 0}})
        prepare #(public/warm-workload! ledger host graph resolve last project
                   {"free" 1 "busy" 2} 60000 (fn [] @input) 4 {})]
    (try
      (reset! desk/calls 0)
      (assert (refused? prepare))
      (assert (= 0 @projects @desk/calls))
      (desk/approve! ledger host)
      (let [start (prepare)]
        (assert (= 0 @grants))
        (assert (refused? start))
        (reset! authority "west")
        (assert (refused? start)))
      (let [start (prepare) box (start) frame (deliver box)]
        (assert (= ["snapshot" [[2 0] [1 1]] 1] [(:kind frame) (:edits frame) (:position frame)]))
        (assert (= 2 @projects))
        (assert (nil? (deliver box)))
        (assert (refused? start))
        (let [ticket ((:stage! box) 4 {})]
          (assert (= 2 (:position ((:deliver! box) ticket nil))))))
      (let [box ((prepare))]
        (reset! authority "other")
        (assert (cleared? box))
        (reset! authority "west")
        (assert (= "clear" (:kind ((:deliver! box) ((:stage! box) 4 {}) nil)))))
      (let [start (prepare)]
        (swap! input assoc :cut 2)
        (assert (cleared? (start))))
      (let [box ((prepare))
            future-ms (+ 60001 (cc/now))]
        (with-redefs [cc/now (fn [] future-ms)]
          (assert (cleared? box))))
      (let [box ((prepare))
            ticket ((:stage! box) 4 {})]
        (assert (nil? (deliver box)))
        (assert (= "snapshot" (:kind ((:deliver! box) ticket nil)))))
      ;; A grant can change inside the last dependency check. Delivery
      ;; must observe it even when the initial ownership check passed.
      (let [box ((prepare)) run rel/run-graph!]
        (with-redefs [rel/run-graph! (fn [& args]
                                       (let [tick (apply run args)]
                                         (reset! authority nil)
                                         tick))]
          (assert (cleared? box)))
        (reset! authority "west"))
      (let [start (prepare)
            activate (fn [] (try (start) (catch _ nil)))
            jobs (mapv (fn [_] (Task/async activate)) [1 2])
            winners (into [] (keep #(Task/await % 10000)) jobs)]
        (assert (= 1 (count winners)))
        (assert (= "snapshot" (:kind (deliver (first winners))))))
      (let [start (prepare)]
        (assert (= :revoked (:status (desk/decide! ledger host desk/calendar :revoke))))
        (assert (cleared? (start))))
      (assert (= 4 @desk/calls))
      (finally (d/close! ledger)))))
