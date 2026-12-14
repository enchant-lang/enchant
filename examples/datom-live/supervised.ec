(ns example.supervised
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.repair :as repair] [datom.replica.attributes :as a]
            [ec.system.concurrent.actor :as actor]))

;; Two offices record hours independently. Each worker pulls one edit at
;; a time. Losing the worker after a commit must not add those hours twice.
(def root (store/fresh-path ".supervised"))
(def plan (a/plan "office" {:hours :counter}))
(defn open [name]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) repair/schema))
(defn record! [c request hours]
  (a/accept! c plan (a/prepare (d/db c) plan request [["job" :hours :add hours]])))
(defn total [c] (:value (a/inspect (a/snapshot! c plan) plan "job" :hours)))
(defn micros [] (ec.core.time/monotonic-time :microsecond))
(defn await! [ready?]
  (let [until (+ (ec.core.time/monotonic-time :millisecond) 10000)]
    (loop []
      (when-not (ready?)
        (assert (< (ec.core.time/monotonic-time :millisecond) until))
        (ec.system.process/sleep 20)
        (recur)))))

(let [east (open "east") west (open "west")
      connected? (atom false) down (atom #{}) starts (atom []) crashes (atom 0)
      lost (atom nil) resumed (atom nil)
      worker (fn [id target source name]
               (actor/periodic id 50
                 (fn []
                   (let [serve (repair/serve source plan name 1)
                         requests (atom 0)
                         fetch (fn [request]
                                 (when (and (= id :west) (= 1 (swap! requests inc)))
                                   (when @lost (reset! resumed (micros)))
                                   (swap! starts conj (second request)))
                                 (serve request))
                         tick (repair/service target plan (fn [] [[name 1]])
                                (fn [_ _] (when @connected? fetch)) 1 4096)]
                     (fn [now]
                       (let [result (first (tick now))]
                         (when (= :retry (:status result)) (swap! down conj id))
                         (when (and (= id :west) (= 1 (:through result))
                                    (= 1 (swap! crashes inc)))
                           (reset! lost (micros))
                           (throw (ex-info "Simulated loss after cursor commit" {})))))))))]
  (try
    (record! east "call" 1)
    (record! east "visit" 2)
    (record! west "mail" 4)
    (let [tree (actor/start-supervisor [(worker :west west east "east")
                                        (worker :east east west "west")] 2)
          sibling (actor/supervisor-child tree :east)]
      (try
        (await! #(= #{:east :west} @down))
        (println "Offline hours" (total east) (total west))
        (reset! connected? true)
        (await! #(= 7 (total east) (total west)))
        (assert (= [0 1] @starts))
        (assert (= sibling (actor/supervisor-child tree :east)))
        (assert (= 1 (:restarts (actor/supervisor-stats tree))))
        (println "West restarted at cursor" (last @starts) "and both offices reached seven hours.")
        (println "Worker loss to next page request in microseconds" (- @resumed @lost))
        (record! west "follow-up" 3)
        (await! #(= 10 (total east) (total west)))
        (println "A later edit reached both offices. Total hours" (total east))
        (finally (assert (= :normal (actor/shutdown! tree 10000))))))
    (finally
      (doseq [c [east west]] (d/close! c))
      (doseq [name ["east" "west"] suffix ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name suffix))))))
