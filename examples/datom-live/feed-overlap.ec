(ns example.feed-overlap
  "A slow Drive refresh returns after its replacement has already caught up."
  (:require [datom :as d] [integrations.sync.keep :as keep]
            [integrations.providers.google.drive :as drive]
            [integrations.providers.google.fake-drive :as fake]))

(def source (fake/make))
(def feed (drive/feed "demo"))
(def conn (d/connect (keep/full-schema)))
(def mirror {:conn conn :feed feed :get (fake/get-fn source)
             :roots (fn [_] [[:gdrive "demo" "team"]])})
(defn cursor [] (keep/cursor (d/db conn) feed))
(defn title [] (:file/name (d/entity (d/db conn) [:conn/key [:gdrive "demo" "notes"]])))

(try
  (fake/add! source "team" {:name "Team" :folder? true :parent "root"})
  (fake/add! source "notes" {:name "Draft" :parent "team" :content "draft"})
  (assert (= :seeded (:ok (keep/step! mirror))))
  (fake/rename! source "notes" "In review")
  ;; Hold the old page in memory while a replacement runs to completion.
  ;; No sleeps or network calls are needed to force this delivery order.
  (let [slow (fn [fetch token]
               (let [held ((:changes feed) fetch token)]
                 (fake/rename! source "notes" "Approved")
                 (assert (= :paged (:ok (keep/step! mirror))))
                 (println "Replacement saved" (title) "at cursor" (cursor))
                 held))
        late (keep/step! (assoc-in mirror [:feed :changes] slow))
        winner (cursor)]
    (assert (= :superseded (:error late)))
    (assert (= "Approved" (title)))
    (assert (= :idle (:ok (keep/step! mirror))))
    (assert (= winner (cursor)))
    (println "Late response" (:error late) "Next poll kept" (title) "at cursor" winner))
  (finally (d/close! conn)))
