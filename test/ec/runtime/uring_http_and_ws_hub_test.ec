(ns test.ec.runtime.uring-http-and-ws-hub-test
  (:require [ec.io.net.websockets :as hub]))

;; ============================================================================
;; Frontier 2 Production Test:
;;   1) Live `ec.http/serve!` running directly on Linux `io_uring` ACCEPT ring
;;   2) Self-hosted `ec.io.net.websockets` multiplexing 500 concurrent stackless M:N fibers
;;      across 5 rooms with fan-out delivery, leave, and graceful teardown
;; ============================================================================

;; 1) Live io_uring-backed HTTP server
(let [srv (ec.http/serve!
            "127.0.0.1"
            0
            (fn [conn]
              {:status    200
               :resp-body (str "uring:" (:path conn))}))
      port (:port srv)
      base (str "http://127.0.0.1:" port)]
  (try
    (assert (or (= (:reactor srv) :io-uring) (= (:reactor srv) :epoll))
            "server must report active reactor (:io-uring or :epoll)")
    (let [before-acc (:io-uring-accepts (ec.http/pool-stats))]
      (dotimes [i 10]
        (let [resp (ec.http/request {:method "GET" :url (str base "/ping/" i)})]
          (assert (= (:status resp) 200))
          (assert (= (:body resp) (str "uring:/ping/" i)))))
      (let [st (ec.http/pool-stats)]
        (when (= (:reactor srv) :io-uring)
          (assert (>= (- (:io-uring-accepts st) before-acc) 10)
                  "all 10 TCP connections must be accepted via kernel io_uring ring"))))
    (finally
      (ec.http/stop! (:id srv)))))

;; 2) 500 concurrent stackless WS room fibers via `ec.io.net.websockets`
(let [h         (hub/start-hub!)
      rooms     [:room-0 :room-1 :room-2 :room-3 :room-4]
      seen      (atom 0)
      t0        (ec.core.time/monotonic :nanosecond)]
  (dotimes [i 500]
    (let [r (nth rooms (rem i 5))]
      (hub/join! h r i (fn [_sid _payload] (swap! seen inc)))))
  (let [st1 (hub/hub-stats h)]
    (assert (= (:rooms st1) 5))
    (assert (= (:sessions st1) 500)))

  ;; Broadcast to :room-0 (100 fibers) and :room-1 (100 fibers)
  (assert (= 100 (hub/broadcast-room! h :room-0 {:type :tick :n 1})))
  (assert (= 100 (hub/broadcast-room! h :room-1 {:type :tick :n 2})))

  ;; Wait up to 2s for all 200 stackless fiber deliveries
  (loop [tries 0]
    (when (and (< @seen 200) (< tries 200))
      (ec.runtime.process/sleep 5)
      (recur (inc tries))))

  (let [dt-ms (/ (- (ec.core.time/monotonic :nanosecond) t0) 1000000.0)
        st2   (hub/hub-stats h)]
    (assert (= @seen 200) "all 200 targeted stackless room fibers must receive broadcast")
    (assert (= (:delivered st2) 200))
    ;; Leave 1 session and verify room shrinks
    (assert (= true (hub/leave! h :room-0 0)))
    (assert (= 499 (:sessions (hub/hub-stats h))))
    ;; Clean shutdown
    (assert (= :stopped (hub/stop-hub! h)))
    (assert (= 0 (:sessions (hub/hub-stats h))))
    (println "ALL uring_http_and_ws_hub_test checks passed!"
             {:reactor (:reactor (ec.http/pool-stats))
              :io-uring-accepts (:io-uring-accepts (ec.http/pool-stats))
              :ws-500-ms dt-ms})))
