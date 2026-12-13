(ns durable.consent
  (:require [datom.dbsp.replica :as replica] [datom.replica.apply :as log]
            [connector.connected :as cc] [ec.io.api :as api]
            [ec.io.api.access :as a] [enchant.broker.demo :as demo]
            [datom :as d] [datom.store-durable :as durable] [datom.store-ec :as disk]))

(defn wait-for-kill [root]
  (ec.io.fs/write (str root "/sent") "waiting")
  (ec.runtime.process/sleep 60000))

(defn interrupted-refresh [ledger root dispatch?]
  (let [session (cc/session ledger :test "desk" 1 600000)
        op {:id :test/get :revision 1
            :request (fn [_] {:method :get :path "/item"})
            :project (fn [_ body] body)}
        read (fn [mode] (cc/read! session op "a" mode))]
    (with-redefs [api/read-scope (fn [& _] {:scope "fixture"})
                  api/call (fn [& _] {:status 200 :body "complete"})]
      (if dispatch?
        (do
          (assert (= "complete" (:value (read :prefer-cache))))
          (assert (= :cache (:source (read :cache-only))))
          (with-redefs [api/call (fn [& _] (wait-for-kill root))]
            (read :refresh)))
        (do
          (assert (= :miss (:source (read :cache-only))))
          (assert (= :provider (:source (read :prefer-cache))))
          (assert (= "complete" (:value (read :cache-only)))))))))

(defn lost-ack [ledger root dispatch?]
  (log/install! ledger)
  (let [stream "calendar.1"
        first-patch {:lineage stream :position 1
                     :left {"c" {:id "c" :target "am"}}
                     :right {"am" {:id "am" :value :busy}}}]
    (if dispatch?
      (do (assert (= 1 (replica/commit! ledger stream first-patch)))
          (wait-for-kill root))
      (let [before (d/basis-t (d/db ledger))]
        (assert (= :busy (get-in (replica/recover ledger stream 1) [:state :joined "c" 1 :value])))
        (assert (= 1 (replica/commit! ledger stream first-patch)))
        (assert (= before (d/basis-t (d/db ledger))))
        (assert (= 2 (replica/commit! ledger stream
                       {:lineage stream :position 2 :left {} :right {"am" nil}})))
        (assert (empty? (get-in (replica/recover ledger stream 2) [:state :joined])))))))

(let [root (ec.sys/env "STORE_DIR")
      open (case (ec.sys/env "STORE_KIND")
             "ec" disk/open
             "paged-ranges" (fn [path] (durable/open path {:layout :paged-ranges}))
             "ranges" (fn [path] (durable/open path {:layout :ranges}))
             durable/open)
      ledger (a/open-ledger (open (str root "/store")))
      fixture (demo/fixture :personal (first demo/examples))
      host (:host fixture) req (:request fixture)
      p (a/prepare host req)
      ticket (fn [] (:expected (a/view (d/db ledger) p)))]
  (try
    (case (ec.sys/env "SCENARIO")
      "replica" (lost-ack ledger root (= "dispatch" (ec.sys/env "PHASE")))
      "refresh" (interrupted-refresh ledger root (= "dispatch" (ec.sys/env "PHASE")))
      (if (= "dispatch" (ec.sys/env "PHASE"))
        (do
          (assert (= :once (:status (a/apply! ledger p (ticket) :owner :once))))
          (a/run! ledger host req (ticket)
                  (fn [_] (wait-for-kill root)) 100))
        (do
          (assert (= {:status :spent :revision 2} (a/current (d/db ledger) p)))
          (doseq [expected [[(:scope p) 1] (ticket)]]
            (let [calls (atom 0)
                  res (a/run! ledger host req expected (fn [_] (swap! calls inc)) 101)]
              (assert (:error res))
              (assert (zero? @calls)))))))
    (finally (d/close! ledger))))
