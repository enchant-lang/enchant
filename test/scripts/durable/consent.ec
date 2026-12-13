(ns durable.consent
  (:require [ec.io.api.access :as a] [enchant.broker.demo :as demo]
            [datom :as d] [datom.store-durable :as durable] [datom.store-ec :as disk]))

(let [root (ec.sys/env "STORE_DIR")
      open (if (= "ec" (ec.sys/env "STORE_KIND")) disk/open durable/open)
      ledger (a/open-ledger (open (str root "/store")))
      fixture (demo/fixture :personal (first demo/examples))
      host (:host fixture) req (:request fixture)
      p (a/prepare host req)
      ticket (fn [] (:expected (a/view (d/db ledger) p)))]
  (try
    (if (= "dispatch" (ec.sys/env "PHASE"))
      (do
        (assert (= :once (:status (a/apply! ledger p (ticket) :owner :once))))
        (a/run! ledger host req (ticket)
                (fn [_]
                  (ec.io.fs/write (str root "/sent") "waiting")
                  (ec.runtime.process/sleep 60000)) 100))
      (do
        (assert (= {:status :spent :revision 2} (a/current (d/db ledger) p)))
        (doseq [expected [[(:scope p) 1] (ticket)]]
          (let [calls (atom 0)
                res (a/run! ledger host req expected (fn [_] (swap! calls inc)) 101)]
            (assert (:error res))
            (assert (zero? @calls))))))
    (finally (d/close! ledger))))
