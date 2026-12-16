(ns ec.api.feed-test
  (:require [integrations :as conn] [integrations.sync.keep :as k] [integrations.providers.google.drive :as g]
            [integrations.providers.google.fake-drive :as fake] [datom :as d] [datom.store.durable :as disk]))

(let [remote (fake/make {:page-size 1})
      feed (g/feed "acct")
      root [:gdrive "acct" "team"]
      store (disk/open-fresh) path (:path store)
      open (fn [s] {:conn (d/connect-with s (k/full-schema)) :feed feed
                    :get (fake/get-fn remote) :roots (fn [_] [root])})
      a (open store)
      cursor (fn [m] (k/cursor (d/db (:conn m)) feed))
      names (fn [m] (d/q '[:find ?n :where [?e :file/name ?n]] (d/db (:conn m))))]
  (try
    (fake/add! remote "team" {:name "team" :folder? true :parent "root"})
    (fake/add! remote "incoming" {:name "incoming" :folder? true :parent "root"})
    (fake/add! remote "nested" {:name "nested" :folder? true :parent "incoming"})
    (fake/add! remote "leaf" {:name "leaf" :parent "nested" :content "hello"})
    (assert (= :seeded (:ok (k/step! a))))
    (fake/move! remote "incoming" "team")
    (let [before (cursor a)
          fail (fn [get key page]
                 (if (= "nested" (last key)) {:error :interrupted} ((:children feed) get key page)))]
      (assert (= :interrupted (:error (k/step! (assoc-in a [:feed :children] fail)))))
      (assert (= before (cursor a)))
      (assert (= #{["team"]} (names a)))
      (disk/checkpoint! store)
      (d/close! (:conn a))
      (let [b (open (disk/open path))]
        (try
          (assert (= before (cursor b)))
          (assert (= :seed-limit (:error (k/step! (assoc b :max-seed-items 1)))))
          (assert (= before (cursor b)))
          (assert (= :paged (:ok (k/step! b))))
          (assert (= #{["team"] ["incoming"] ["nested"] ["leaf"]} (names b)))
          (assert (= :idle (:ok (k/step! b))))
          ;; Re-enter during provider IO. An old response must not erase a
          ;; newer file, regress the cursor, or overwrite the winner's status.
          (doseq [result [:page :error :reset]]
            (let [prior (cursor b)
                  name (str "winner-" result)
                  late (fn [_ _]
                         (fake/rename! remote "leaf" name)
                         (assert (= :paged (:ok (k/step! b))))
                         (when (= :reset result)
                           (d/transact! (:conn b) [{:db/id -1 :feed/key (k/feed-key feed)
                                                   :feed/cursor prior}]))
                         (if (= :error result) {:error :late}
                           {:ok {:items [{:key root :removed true}] :cursor "obsolete"}}))]
              (assert (= {:error :superseded} (k/step! (assoc-in b [:feed :changes] late))))
              (assert (not= "obsolete" (cursor b)))
              (assert (contains? (names b) [name]))
              (assert (not (:file/gone (d/entity (d/db (:conn b)) [:conn/key root]))))
              (assert (not= ":late" (:error (k/status (d/db (:conn b)) feed [root]))))))
          (let [prior (cursor b) basis (d/basis-t (d/db (:conn b)))]
            (doseq [markers [{:next prior} {:next false :cursor "new"}
                             {:next "more" :cursor "new"} {:next ""} {:cursor ""} {}]]
              (let [page (assoc markers :items [{:key root :removed true}])
                    pull (fn [_ _] {:ok page})]
                (assert (= :invalid-change-page
                           (:error (k/step! (assoc-in b [:feed :changes] pull)))))
                (assert (= prior (cursor b)))
                (assert (= basis (d/basis-t (d/db (:conn b))))))))
          (finally (d/close! (:conn b))))))
    (finally (ec.io.files/rm-rf path))))

(let [feed (g/feed "test") partial (fn [_] {:ok {"files" [] "incompleteSearch" true}})]
  (assert (= :incomplete-listing (:error ((:children feed) partial [:gdrive "test" "root"] nil))))
  (assert (= :incomplete-changes (:error ((:changes feed) partial "cursor"))))
  (assert (= :invalid-cursor (:error ((:start-token feed) partial)))))

(let [fetch (fn [url]
              (case url
                "https://example.test/messages" {:ok {"messages" [] "nextPageToken" "one"}}
                "https://example.test/messages?pageToken=one"
                {:ok {"messages" [1 2 3]}}))
      walk (fn [get] (conn/walk-via get "https://example.test/messages" [] "messages" "nextPageToken" {:limit 2}))]
  (assert (= {:ok [1 2]} (walk fetch)))
  (assert (= :invalid-continuation (:error (walk (fn [_] {:ok {"nextPageToken" "one"}})))))
  (assert (= :incomplete-page (:error (walk (fn [_] {:ok {"incompleteSearch" true}}))))))
