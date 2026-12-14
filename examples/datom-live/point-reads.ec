(ns example.point-reads
  "Count page reads for one calendar update and its idempotent retry."
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [ec.data.ranges :as ranges] [datom.replica.attributes :as a]
            [examples.datom-live.office :as o]))

(defn trial [batch?]
  (let [root (store/fresh-path ".points") site (o/open-site root "west")
        c (:facts site) pages (atom 0) load-page ranges/rows
        fetch (if batch? store/-get-many (fn [_ _] nil))]
    (try
      (doseq [i (range 1 7)] (o/commit! site i (o/calendars i)))
      (disk/checkpoint! (:store c))
      (let [before (d/db c)
            id (with-redefs [store/-get-many fetch
                             ranges/rows (fn [snap i]
                                           (swap! pages inc)
                                           (load-page snap i))]
                 (o/commit! site 7 (o/calendars 7)))
            status (fn [db] (:value (a/inspect db o/policy "Ada" :calendar/status)))]
        (assert (= "free" (status before)))
        (assert (= "busy" (status (d/db c))))
        (assert (= 7 (:high (o/head site))))
        {:pages @pages :id id})
      (finally
        (o/close! site)
        (doseq [suffix ["" ".blobs" "-counts" "-counts.blobs"]]
          (ec.io.files/rm-rf (str root "west" suffix)))))))

(let [single (trial false) batch (trial true)]
  (assert (= (:id single) (:id batch)))
  (assert (< (:pages batch) (:pages single)))
  (println "Ada changed from free to busy. The earlier snapshot still says free.")
  (println "Range page reads including retry" :scalar (:pages single) :batched (:pages batch)))
