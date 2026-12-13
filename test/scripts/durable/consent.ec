(ns durable.consent
  (:require [connector.connected :as cc] [ec.io.api :as api]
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

(let [root (ec.sys/env "STORE_DIR")
      open (case (ec.sys/env "STORE_KIND")
             "ec" disk/open
             "ranges" (fn [path] (durable/open path {:layout :ranges}))
             durable/open)
      ledger (a/open-ledger (open (str root "/store")))
      fixture (demo/fixture :personal (first demo/examples))
      host (:host fixture) req (:request fixture)
      p (a/prepare host req)
      ticket (fn [] (:expected (a/view (d/db ledger) p)))]
  (try
    (if (= "refresh" (ec.sys/env "SCENARIO"))
      (interrupted-refresh ledger root (= "dispatch" (ec.sys/env "PHASE")))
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
