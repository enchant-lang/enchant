(ns ec.api.availability-test
  (:require [integrations.sync.connected :as connected] [datom :as d]
            [integrations.domains.availability :as cal] [integrations.preview :as access]))

(def start "2026-01-01T09:00:00Z")
(def end "2026-01-01T10:00:00Z")
(def window {:calendar "primary" :start start :end end})
(def spec (cal/operation {"morning" window}))
(def response {"timeMin" start "timeMax" end "calendars" {"primary" {"busy" []}}})
(defn read-slot [body]
  (try ((get-in spec [:read :project]) "morning" body) (catch e nil)))
(assert (= ["morning"] (access/choices (:resource spec))))
(assert (= :free (read-slot response)))
(assert (= :busy (read-slot (assoc-in response ["calendars" "primary" "busy"]
                              [{"start" "2026-01-01T10:30:00.000+01:00" "end" end}]))))
(doseq [body [(assoc response "timeMin" end)
              (dissoc response "timeMax")
              (assoc response "calendars" {})
              (assoc-in response ["calendars" "primary" "errors"] [{"reason" "notFound"}])
              (assoc-in response ["calendars" "primary" "busy"] [{"start" start "end" start}])
              (assoc-in response ["calendars" "primary" "busy"] [{"start" end "end" "2026-01-01T11:00:00Z"}])]]
  (assert (nil? (read-slot body))))
(doseq [bad [end "2026-02-30T00:00:00Z" "2026-01-01" "invalid"]]
  (assert (try (cal/operation {"bad" (assoc window :start bad)}) false (catch e true))))

;; Identical responses and refresh barriers in one millisecond still
;; alternate in commit order, even when each event repeats twice.
(let [ledger (access/open-ledger)
      session (connected/session ledger :test "desk" 1 1000)
      ctx {:connection :test :scope ["desk" "scope"] :grant-generation 1}
      receipt {:context ctx :query [:test] :ttl 1000}]
  (try
    (doseq [complete [true false true false]]
      (connected/persist! session ctx [:test] 42 complete (if complete :free :pending))
      (assert (= complete (boolean (connected/query-at (d/db ledger) receipt 42)))))
    (finally (d/close! ledger))))
