(ns durable.fixture (:require [ec.data.durable :as d] [ec.data.ranges :as ranges]))
(let [h (d/open (ec.sys/env "STORE_DIR") (case (ec.sys/env "LAYOUT")
                                        "ranges" {:layout :ranges}
                                        "paged-ranges" {:layout :paged-ranges}
                                        {}))]
  (case (ec.sys/env "PHASE")
    "seed" (do (d/commit! h [[:put "kept" "stable"] [:put "gone" "before"]])
               (when-not (= "yes" (ec.sys/env "WAL_ONLY")) (d/checkpoint! h))
               (d/commit! h [[:delete "gone"] [:put "added" "after"]]))
    "sync-error"
    (do
      (d/put! h "committed" "yes" true)
      ;; This prefix was already synced. The injection must reach the
      ;; following unsynced batch, even after repeated durability requests.
      (d/sync! h)
      (d/sync! h)
      (d/commit! h [[:put "a" "first"] [:put "b" "second"]] false)
      ;; The second fdatasync reports EIO. A successful later sync on the
      ;; same descriptor would not prove the failed write made it to disk.
      (assert (try (d/sync! h) false (catch e true)))
      (doseq [attempt [#(d/sync! h) #(d/get h "a") #(d/put! h "later" "no" true)
                       #(d/checkpoint! h)]]
        (assert (try (attempt) false (catch e (= :reopen-required (:reason (ex-data e))))))))
    "sync-reopen"
    (do
      (assert (= "yes" (d/get h "committed")))
      (assert (contains? #{[nil nil] ["first" "second"]} [(d/get h "a") (d/get h "b")]))
      (assert (nil? (d/get h "later")))
      (d/put! h "recovered" "yes" true))
    "overlap"
    (let [stage ranges/stage!]
      (with-redefs [ranges/stage!
                    (fn [& args]
                      (let [result (apply stage args)]
                        (assert (= 3 (d/commit! h [[:delete "added"] [:put "gone" "back"]
                                                    [:put "tail" "synced"]] true)))
                        result))]
        (d/compact-ranges! h)))
    "verify-overlap"
    (do
      (assert (= [["gone" "back"] ["kept" "stable"] ["tail" "synced"]] (d/range h nil nil)))
      (assert (= 3 (:entries (d/checkpoint! h))))
      (assert (zero? (:wal-bytes (d/stats h)))))
    "vacuum" (d/compact-ranges! h)
    "compact" (d/checkpoint! h)
    "verify" (do
               (assert (= [["added" "after"] ["kept" "stable"]] (d/range h nil nil)))
               (d/put! h "future" "next" true)))
  (d/close h))
