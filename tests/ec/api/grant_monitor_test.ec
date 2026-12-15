(ns ec.api.grant-monitor-test
  (:require [examples.datom-live.desk :as desk]
            [gateway.client :as api] [integrations.preview :as access]
            [integrations.sync.ownership :as gate]
            [datom :as d] [datom.conn :as conn] [datom.store :as store]
            [datom.store.durable :as disk] [datom.replica.ballot :as vote]
            [datom.replica.repair :as repair]))

(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn subscribed [ledger]
  (loop [tries 0]
    (if-let [pid (first (conn/subscribers ledger))]
      pid
      (do (assert (< tries 1000)) (ec.system.process/sleep 5) (recur (inc tries))))))

(def root (store/fresh-path ".grant-monitor"))
(defn open [name] (disk/open (str root name) {:layout :paged-ranges}))
(defn ledger [] (access/open-ledger (open "ledger")))
(def p desk/assignments)

(let [names ["east" "witness" "west"]
      voters (mapv #(d/connect-with (open %) vote/schema) names)
      group (vote/gateway-group "dispatch" names)
      peers (mapv vote/local voters names)
      left (vote/directory group (subvec peers 0 2))
      right (vote/directory group (subvec peers 1 3))
      tasks (d/connect-with (open "tasks") repair/schema)
      c (ledger)
      bind (fn [host requests] (gate/bind-grants! left "feed" p "review" c host requests))
      current? #(access/reads-current? (d/db c) [(:id group) "feed"] [(:version p) "review"])
      other (assoc desk/calendar :resource "pm")
      person {:operation "slot" :account "people" :resource "Ada"}]
  (try
    (doseq [i (range 3)] (vote/enroll! (nth voters i) group (nth names i)))
    (with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)})
                  api/call desk/reply]
      (let [initial (gate/assign-through! left "feed" p "review" nil "east" tasks 1)
            host (desk/bind-host c)
            deps [person desk/calendar]]
        (assert (= :invalid-binding (refused #(gate/watch-grants! left "feed" p "review" c 50))))
        (assert (empty? (conn/subscribers c)))
        (assert (= :not-approved (refused #(bind host deps))))
        (assert (= :invalid-binding (refused #(bind host []))))
        (assert (= :invalid-binding (refused #(bind host (vec (repeat 65 person))))))
        (let [elsewhere (access/open-ledger)]
          (try
            (assert (= :invalid-binding (refused #(bind (desk/bind-host elsewhere) deps))))
            (finally (d/close! elsewhere))))
        (desk/approve! c host)
        (assert (= :bound (bind host deps)))
        (assert (= :bound (bind host [desk/calendar person])))
        (assert (= :binding-changed (refused #(bind host [person]))))
        (assert (= :invalid-binding (refused #(gate/watch-grants! left "feed" p "other" c 20))))
        (assert (current?))
        ;; Running the same read and changing another resource leave
        ;; the approval intact. Stopping the worker never closes the gate.
        (let [job (Task/async #(gate/watch-grants! left "feed" p "review" c 5000))
              pid (subscribed c)
              plan (access/prepare host desk/calendar)]
          (assert (= :allowed (:status (access/apply! c plan (:expected (access/view (d/db c) plan)) :app :run))))
          (desk/decide! c host other :revoke)
          (assert (current?))
          (ec.system.process/send pid :stop)
          (assert (= :stopped (Task/await job 5000)))
          (assert (empty? (conn/subscribers c)))
          (assert (= initial (gate/current! right "feed" p "review"))))
        ;; Use a 60 s poll interval. A 10 s await requires a live
        ;; notification. The former owner's monitor follows the handoff.
        (let [west (gate/assign-through! right "feed" p "review" initial "west" tasks 1)
              parent (ec.system.process/self)
              check access/reads-current?]
          (with-redefs [access/reads-current?
                        (fn [& args]
                          (let [ok (apply check args)]
                            (when ok (ec.system.process/send parent :caught-up))
                            ok))]
            (let [job (Task/async #(gate/watch-grants! left "feed" p "review" c 60000))]
              (assert (receive :caught-up true (after 5000 false)))
              (desk/decide! c host desk/calendar :revoke)
              (let [closed (Task/await job 10000)]
                (assert (= (assoc west :revision 3 :owner nil) closed))
                (assert (= closed (gate/current! right "feed" p "review"))))
              (assert (empty? (conn/subscribers c))))))
        (doseq [action [:review :allow]] (desk/decide! c host desk/calendar action))
        (assert (not (current?)))
        (assert (= :binding-changed
                   (refused #(access/pin-reads! c [(:id group) "feed"] [(:version p) "review"] host deps))))
        ;; Remove the listener after its first good check. Only the
        ;; timeout can find this revocation. Withhold the witness for
        ;; three attempts and verify that partial votes never close it.
        (let [initial (gate/assign-through! left "lost" p "review" nil "east" tasks 1)
              _ (gate/bind-grants! left "lost" p "review" c host [person])
              parent (ec.system.process/self)
              ask (get-in left [:peers 1 :call])
              misses (atom 0) available (atom false)
              route (assoc-in left [:peers 1 :call]
                      (fn [msg]
                        (if @available (ask msg)
                          (do (when (= 3 (swap! misses inc))
                                (ec.system.process/send parent :isolated))
                              nil))))
              check access/reads-current?]
          (with-redefs [access/reads-current?
                        (fn [& args]
                          (let [ok (apply check args)]
                            (when ok
                              (d/unlisten! c)
                              (ec.system.process/send parent :detached))
                            ok))]
            (let [job (Task/async #(gate/watch-grants! route "lost" p "review" c 50))]
              (assert (receive :detached true (after 5000 false)))
              (assert (empty? (conn/subscribers c)))
              (desk/decide! c host person :revoke)
              (assert (receive :isolated true (after 5000 false)))
              (assert (= initial (gate/current! right "lost" p "review")))
              (reset! available true)
              (assert (= (assoc initial :owner nil :revision 2) (Task/await job 10000)))
              (assert (<= 3 @misses)))))
        (d/close! c)
        (let [recovered (ledger)]
          (try
            (assert (= 3 (:revision (gate/watch-grants! right "feed" p "review" recovered 20))))
            (assert (empty? (conn/subscribers recovered)))
            (finally (d/close! recovered))))
        (assert (zero? @desk/calls))))
    (finally
      (doseq [db (into voters [tasks c])] (d/close! db))
      (doseq [name (conj names "tasks" "ledger") ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name ext))))))
