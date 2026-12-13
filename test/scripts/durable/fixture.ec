(ns durable.fixture (:require [ec.data.durable :as d]))
(let [h (d/open (ec.sys/env "STORE_DIR") (case (ec.sys/env "LAYOUT")
                                        "ranges" {:layout :ranges}
                                        "paged-ranges" {:layout :paged-ranges}
                                        {}))]
  (case (ec.sys/env "PHASE")
    "seed" (do (d/commit! h [[:put "kept" "stable"] [:put "gone" "before"]])
               (when-not (= "yes" (ec.sys/env "WAL_ONLY")) (d/checkpoint! h))
               (d/commit! h [[:delete "gone"] [:put "added" "after"]]))
    "vacuum" (d/compact-ranges! h)
    "compact" (d/checkpoint! h)
    "verify" (do
               (assert (= [["added" "after"] ["kept" "stable"]] (d/range h nil nil)))
               (d/put! h "future" "next" true)))
  (d/close h))
