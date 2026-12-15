(ns ec.api.quota-test
  (:require [integrations.preview :as access] [gateway.client :as api]
            [integrations.sync.connected :as cc] [datom :as d]))

(let [ledger (access/open-ledger)
      calls (atom 0) clock (atom 100)
      session (fn [place] (cc/session ledger :test place 1 60000))
      op {:id :tests/read :revision 1
          :request (fn [id] {:method :get :path (str "/item/" id)})
          :project (fn [_ body] body)}
      read (fn [place id mode]
             (try (cc/read! (session place) op id mode)
                  (catch e (ex-data e))))]
  (try
    (with-redefs [api/read-scope (fn [& _] {:scope "fixture"})
                  cc/monotonic-ms (fn [] @clock)
                  api/call (fn [& _]
                             (if (= 3 (swap! calls inc))
                               {:status 429 :headers {"retry-after" "120"}}
                               {:status 200 :body "ok"}))]
      (doseq [id ["a" "b"]] (assert (= :provider (:source (read "desk" id :prefer-cache)))))
      (assert (= 429 (:status (read "desk" "a" :refresh))))
      (assert (= :miss (:source (read "desk" "a" :cache-only))))
      (assert (= :cache (:source (read "desk" "b" :prefer-cache))))
      (let [url "https://www.googleapis.com/drive/v3/files?pageToken=abc%2B"
            get-page (:get (cc/drive-keep (session "desk") ["folder"]))]
        (assert (= :cooldown (get-in (get-page url) [:error :reason]))))
      (assert (= 120000 (:retry-after-ms (read "desk" "c" :prefer-cache))))
      (assert (= 3 @calls))
      (assert (= :provider (:source (read "other" "a" :prefer-cache))))
      (swap! clock + 119999)
      (assert (= 1 (:retry-after-ms (read "desk" "a" :prefer-cache))))
      (swap! clock inc)
      (assert (= :provider (:source (read "desk" "a" :prefer-cache))))
      (assert (= 5 @calls)))
    (finally (d/close! ledger))))
