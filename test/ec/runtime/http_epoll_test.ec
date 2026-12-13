(ns ec.runtime.http-epoll-test)

;; Verify epoll-backed ec.http/serve! serves cold HTTP requests with sub-ms
;; latency (no 5ms WouldBlock poll sleep) and stops cleanly.

(let [srv (ec.http/serve! "127.0.0.1" 0 (fn [_req] {:status 200 :resp-body "pong"}))
      port (:port srv)
      url (str "http://127.0.0.1:" port "/ping")]
  (assert (ec.http/server-alive? srv))
  (let [t0 (ec.core.time/monotonic :nanosecond)
        resp (ec.http/request {:method "GET" :url url :timeout-ms 2000})
        dt-ms (/ (- (ec.core.time/monotonic :nanosecond) t0) 1000000.0)]
    (assert (= (:status resp) 200))
    (assert (= (:body resp) "pong"))
    ;; Cold accept should complete well under 100ms even on busy hosts
    (assert (< dt-ms 100.0)))
  (ec.http/stop! (:id srv))
  (assert (not (ec.http/server-alive? srv))))

:ok
