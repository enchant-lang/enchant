(ns browser.navigation-test
  (:require [browser.page :as page] [web]))

(defn free-port []
  (let [socket (elem (gen_tcp/listen 0 (list :binary (tuple :active false)
                                          (tuple :ip (tuple 127 0 0 1)))) 1)]
    (try (elem (elem (inet/sockname socket) 1) 1)
      (finally (gen_tcp/close socket)))))

(deftest committed-url-wait-survives-slow-native-form-navigation-without-resubmission
  (let [root (str "/tmp/bl-navigation-test-" (ec.system/unique-id (list :positive)))
        posts (atom 0) port (free-port) origin (str "http://127.0.0.1:" port)
        server (elem (web/serve {:port port :ip (tuple 127 0 0 1) :log :off
                    :plug (fn [c]
                      (cond
                        (= "post" (web/method c))
                        (do (web/form-params c) (swap! posts inc)
                            (Process/sleep 35000)
                            (web/redirect (web/resp-header c "connection" "close") "/accepted"))
                        (= "/accepted" (web/path c)) (web/html c 200 "<p id='accepted'>Accepted</p>")
                        :else (web/html c 200 "<form method='post' action='/accept'><button id='accept'>Accept</button></form>")))}) 1)
        p (page/open! {:width 640 :height 480
                       :launch {"profile" (str root "/profile") "runtime" (str root "/runtime")
                                "chromium" (System/get_env "CHROMIUM") "compositor" (System/get_env "SWAY")
                                "vnc" (System/get_env "WAYVNC") "width" 640 "height" 580}})]
    (try
      (page/navigate! p origin) (page/wait! p "!!document.querySelector('#accept')")
      (is (= (str origin "/") (page/current-url p)))
      (let [started (ec.core.time/monotonic-time :millisecond)]
        (page/click! p "#accept")
        (is (page/wait-url! p #(= (str origin "/accepted") %) 45000))
        (is (> (- (ec.core.time/monotonic-time :millisecond) started) 30000))
        (page/wait! p "!!document.querySelector('#accepted')")
        (is (= "Accepted" (page/evaluate! p "document.querySelector('#accepted').textContent")))
        (is (= 1 @posts)))
      (is (= "Browser URL condition timed out"
             (try (page/wait-url! p (fn [_] false) 100) (catch e (ex-message e)))))
      (let [calls (atom 0)]
        (is (= "URL predicate sentinel"
               (try (page/wait-url! p (fn [_] (swap! calls inc) (throw (ex-info "URL predicate sentinel" {}))) 1000)
                    (catch e (ex-message e)))))
        (is (= 1 @calls)))
      (finally (page/close! p) (Supervisor/stop server :normal 30000) (File/rm_rf! root)))))


(deftest observed-document-navigation-proves-a-same-url-reload-and-never-retries-a-redirect
 (let [root (str "/tmp/bl-document-navigation-test-" (ec.system/unique-id (list :positive)))
       documents (atom 0) redirects (atom 0) port (free-port) origin (str "http://127.0.0.1:" port)
       target (str origin "/document")
       server (elem (web/serve {:port port :ip (tuple 127 0 0 1) :log :off
                 :plug (fn [c]
                  (case (web/path c)
                   "/document" (web/html c 200 (str "<p id='version'>" (swap! documents inc) "</p>"))
                   "/redirect" (do (swap! redirects inc) (web/redirect c "/document"))
                   (web/html c 200 "<p>Fixture</p>")))}) 1)
       p (page/open! {:width 640 :height 480 :launch
            {"profile" (str root "/profile") "runtime" (str root "/runtime")
             "chromium" (System/get_env "CHROMIUM") "compositor" (System/get_env "SWAY")
             "vnc" (System/get_env "WAYVNC") "width" 640 "height" 580}})]
  (try
   (let [first (page/navigate-document! p target)]
    (is (= target (get first "url") (page/current-url p))))
   (is (= "1" (page/evaluate! p "document.querySelector('#version').textContent")))
   (page/evaluate! p "window.oldDocumentSentinel=true;true")
   (let [second (page/navigate-document! p target)]
    (is (= false (get second "retried")))
    (is (= "renderer-location-assign" (get second "method"))))
   (is (= "2" (page/evaluate! p "document.querySelector('#version').textContent")))
   (is (= true (page/evaluate! p "window.oldDocumentSentinel===undefined")))
   (is (= 2 @documents))
   (is (some? (try (page/navigate-document! p (str origin "/redirect") 1000) nil (catch e (ex-message e)))))
   (page/wait! p "document.querySelector('#version')?.textContent==='3'")
   (is (= 1 @redirects))
   (is (= 3 @documents))
   (finally (page/close! p) (Supervisor/stop server :normal 30000) (File/rm_rf! root)))))


(deftest an-explicit-redirect-arrival-still-requires-a-new-document-without-retry
 (let [root (str "/tmp/bl-redirect-arrival-test-" (ec.system/unique-id (list :positive)))
       requests (atom {}) port (free-port) origin (str "http://127.0.0.1:" port)
       arrival (str origin "/arrival")
       server (elem (web/serve {:port port :ip (tuple 127 0 0 1) :log :off
                 :plug (fn [c]
                  (let [path (web/path c)]
                   (swap! requests update path (fn [n] (inc (or n 0))))
                   (case path
                    "/redirect" (web/redirect c "/arrival")
                    "/unexpected" (web/redirect c "/wrong")
                    "/arrival" (web/html c 200 "<p id='arrived'>Arrival</p>")
                    (web/html c 200 "<p>Different destination</p>"))))}) 1)
       p (page/open! {:width 640 :height 480 :launch
            {"profile" (str root "/profile") "runtime" (str root "/runtime")
             "chromium" (System/get_env "CHROMIUM") "compositor" (System/get_env "SWAY")
             "vnc" (System/get_env "WAYVNC") "width" 640 "height" 580}})]
  (try
   (let [result (page/navigate-document! p (str origin "/redirect") 10000 arrival)]
    (is (= arrival (get result "url") (page/current-url p)))
    (is (= (str origin "/redirect") (get result "requested-url")))
    (is (= true (get result "redirected")))
    (is (= false (get result "retried"))))
   (is (= 1 (get @requests "/redirect")))
   (is (= 1 (get @requests "/arrival")))
   ; The old page already has the expected URL: it cannot satisfy the next
   ; navigation after a different redirect replaces its document.
   (is (some? (try (page/navigate-document! p (str origin "/unexpected") 1000 arrival)
                  nil (catch e (ex-message e)))))
   (page/wait-url! p #(= (str origin "/wrong") %))
   (is (= 1 (get @requests "/unexpected")))
   (is (= 1 (get @requests "/wrong")))
   (let [before @requests]
    (is (some? (try (page/navigate-document! p (str origin "/redirect") 1000 "file:///tmp/wrong")
                   nil (catch e (ex-message e)))))
    (is (= before @requests)))
   (finally (page/close! p) (Supervisor/stop server :normal 30000) (File/rm_rf! root)))))
