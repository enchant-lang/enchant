(ns durable.consent
  (:require [datom.change.dbsp.replica :as replica] [datom.replica.apply :as log]
            [integrations.sync.connected :as cc] [gateway.client :as api]
            [integrations.preview :as a] [dev.connections.demo :as demo]
            [datom :as d] [datom.store.durable :as durable] [datom.store.ec :as disk]))

(defn wait-for-kill [root]
  (ec.io.files/write (str root "/sent") "waiting")
  (ec.system.process/sleep 60000))

(defn interrupted-refresh [ledger root dispatch?]
  (let [session (cc/session ledger :test "desk" 1 600000)
        op {:id :tests/get :revision 1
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

(defn lost-handoff [ledger root dispatch?]
  (log/install! ledger)
  (let [stream "calendar.transfer"
        a {:stream stream :owner "a" :epoch 1 :start 0}
        b {:stream stream :owner "b" :epoch 2 :start 1}
        batch {:lineage stream :position 1 :left {} :right {}}
        tick {:partition ["desk"] :basis 10 :state {:l-map {} :r-by-k {}}}]
    (if dispatch?
      (do
        (assert (= a (log/handoff! ledger stream 0 nil "a")))
        (assert (= 1 (replica/publish! ledger stream 1 a tick)))
        ;; Recover the former publisher from a snapshot and its successor
        ;; from the WAL. Losing the WAL would resurrect the former publisher.
        (when (= "paged-ranges" (ec.sys/env "STORE_KIND"))
          (durable/checkpoint! (:store ledger)))
        (assert (= b (log/handoff! ledger stream 1 a "b")))
        (wait-for-kill root))
      (let [basis (d/basis-t (d/db ledger))
            next (assoc batch :position 2)]
        (doseq [token [nil a]]
          (assert (= :writer-fenced
                     (try (replica/commit! ledger stream next token) nil
                          (catch e (:kind (ex-data e)))))))
        (assert (= b (log/handoff! ledger stream 1 a "b")))
        (assert (= basis (d/basis-t (d/db ledger))))
        (assert (= :writer-fenced
                   (try (replica/publish! ledger stream 2 a tick) nil
                        (catch e (:kind (ex-data e))))))
        (assert (= 2 (replica/publish! ledger stream 2 b tick)))
        (assert (= [batch next] (:patches (replica/committed-page! ledger stream 0 2))))))))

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
      "handoff" (lost-handoff ledger root (= "dispatch" (ec.sys/env "PHASE")))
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

(when (= "recover" (ec.sys/env "PHASE"))
  (ec.io.files/write (str (ec.sys/env "STORE_DIR") "/verified") (ec.sys/env "SCENARIO")))
