(ns ec.api.feed-test
  (:require [connector.keep :as k] [connector.google.gdrive :as g]
            [connector.google.fake-drive :as fake] [datom :as d] [datom.store-durable :as disk]))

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
          (assert (= :invalid-change-page
                     (:error (k/step! (assoc-in b [:feed :changes]
                                      (fn [_ token] {:ok {:items [] :next token}}))))))
          (finally (d/close! (:conn b))))))
    (finally (ec.io.fs/rm-rf path))))
