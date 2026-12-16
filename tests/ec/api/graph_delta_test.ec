(ns ec.api.graph-delta-test
  (:require [integrations.providers.microsoft.graph :as graph]))

(let [feed (graph/feed "drive" "https://example.test")
      enumerate (:enumerate feed) changes (:changes feed)
      final {"value" [] "@odata.deltaLink" "cursor"}
      first-page {"value" [{"id" "one" "name" "First"}] "@odata.nextLink" "more"}]
  (doseq [bad [(dissoc final "value") (assoc final "value" {})
               (assoc final "value" [{}]) (assoc final "@odata.deltaLink" "")
               (assoc final "@odata.nextLink" "more")]]
    (let [read (fn [_] {:ok bad})]
      (assert (= :incomplete-changes (:error (changes read "start"))))
      (assert (= :incomplete-changes (:error (enumerate read nil))))))
  (let [calls (atom []) read (fn [url]
                              (swap! calls conj url)
                              {:ok (if (= url "more") (assoc first-page "@odata.nextLink" "start") first-page)})]
    (assert (= :invalid-change-page (:error (enumerate read "start"))))
    (assert (= ["start" "more"] @calls)))
  (let [read (fn [url] {:ok (if (= url "more") final first-page)})
        result (:ok (enumerate read "start"))]
    (assert (= "cursor" (:cursor result)))
    (assert (= ["one"] (mapv :id (:items result))))
    (assert (= [] (:items (:ok (changes read "more"))))))
  (let [deleted (assoc final "value" [{"id" "one" "deleted" {}}])
        read (fn [url] {:ok (if (= url "more") deleted first-page)})]
    (assert (= {:items [] :cursor "cursor"} (:ok (enumerate read "start")))))
  (assert (= :invalid-cursor (:error ((:start-token feed) (fn [_] {:ok {"@odata.deltaLink" false}}))))))
