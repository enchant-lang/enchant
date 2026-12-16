(ns example.feed-crash
  "Kill a private Drive mirror between pages. Reopen it and retry."
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [integrations.sync.keep :as keep] [integrations.providers.google.drive :as drive]
            [integrations.providers.google.fake-drive :as fake]))

(def phase (ec.sys/env "DATOM_QUERY_PHASE"))
(defn path [name] (str (ec.sys/env "DATOM_QUERY_DIR") "/" name))
(defn names [db] (d/q '[:find ?n :where [?e :file/name ?n]] db))

(if phase
  (let [source (fake/make {:page-size 1})
        feed (drive/feed "demo")
        conn (d/connect-with (disk/open (path "mirror") {:layout :paged-ranges}) (keep/full-schema))
        mirror {:conn conn :feed feed :get (fake/get-fn source)
                :roots (fn [_] [[:gdrive "demo" "team"]])}
        initial #{["Team"] ["Draft"]}
        final #{["Team"] ["Approved"] ["New"]}]
    (try
      (fake/add! source "team" {:name "Team" :folder? true :parent "root"})
      (fake/add! source "a" {:name "Draft" :parent "team" :content "a"})
      (when (= phase "hold")
        (assert (= :seeded (:ok (keep/step! mirror))))
        (store/sync! (:store conn)))
      (fake/rename! source "a" "Approved")
      (fake/add! source "b" {:name "New" :parent "team" :content "b"})
      (let [before (d/db conn)]
        (if (= phase "verify")
          (do (assert (= final (names before)))
              (assert (= "4" (keep/cursor before feed)))
              (assert (= :idle (:ok (keep/step! mirror))))
              (println "Reopened complete mirror at cursor 4. No duplicate work."))
          (do
            (assert (= initial (names before)))
            (assert (= "2" (keep/cursor before feed)))
            (if (= phase "hold")
              (let [calls (atom 0)
                    slow (fn [fetch token]
                           (when (= 2 (swap! calls inc))
                             (assert (= initial (names (d/db conn))))
                             (assert (= (d/basis-t before) (d/basis-t (d/db conn))))
                             (ec.io.files/write (path "held") "ready")
                             (ec.system.process/sleep 120000))
                           ((:changes feed) fetch token))]
                (keep/step! (assoc-in mirror [:feed :changes] slow)))
              (let [report (keep/step! mirror) after (d/db conn)]
                (assert (= [:paged 2 "4"] [(:ok report) (:pages report) (:cursor report)]))
                (assert (= (inc (d/basis-t before)) (d/basis-t after)))
                (assert (= initial (names before)))
                (assert (= final (names after)))
                (store/sync! (:store conn))
                (println "Recovered cursor 2. Both pages published in one transaction."))))))
      (finally (d/close! conn))))
  (let [[out code] (ec.sys/cmd "python3" ["examples/datom-live/feed_crash.py"])]
    (println out)
    (assert (zero? code))))
