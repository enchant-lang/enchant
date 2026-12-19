(ns calibre.jobs
  "Supervised background job manager (`calibre/gui2/jobs.py` parity) with live
   progress, structured logs, cancellation, and library-event broadcasts."
  (:require [calibre.db.store :as store]))

(defn create-job-manager []
  {:jobs (atom {})
   :order (atom [])})

(defn list-jobs [jm]
  (let [m @(:jobs jm)]
    (vec (keep #(get m %) (reverse @(:order jm))))))

(defn get-job [jm jid]
  (get @(:jobs jm) jid))

(defn active-count [jm]
  (count (filter #(= :running (:status %)) (vals @(:jobs jm)))))

(defn cancel-job! [jm jid]
  (swap! (:jobs jm) update jid
         (fn [j] (when j (assoc j :cancelled? true :status :cancelled :finished-at (store/now-ms)))))
  (get-job jm jid))

(defn run-job!
  "Execute `(work-fn report-progress!)` inside a tracked job entry.
   `report-progress!` takes `[frac msg]` and throws `:cancelled` if cancelled."
  ([jm label work-fn] (run-job! jm label work-fn {}))
  ([jm label work-fn opts]
   (let [jid (str "job-" (ec.sys/unique-id))
         rec {:id jid
              :label (str label)
              :kind (or (:kind opts) :generic)
              :status :running
              :progress 0.0
              :message "Starting..."
              :log []
              :cancelled? false
              :started-at (store/now-ms)
              :finished-at nil
              :result nil
              :error nil}
         _ (swap! (:jobs jm) assoc jid rec)
         _ (swap! (:order jm) conj jid)
         report! (fn [frac msg]
                   (when (:cancelled? (get @(:jobs jm) jid))
                     (throw "job-cancelled"))
                   (swap! (:jobs jm) update jid
                          (fn [j]
                            (-> j
                                (assoc :progress (double frac) :message (str msg))
                                (update :log conj {:at (store/now-ms) :progress (double frac) :msg (str msg)})))))]
     (try
       (let [res (work-fn report!)]
         (swap! (:jobs jm) update jid assoc
                :status :done :progress 1.0 :message "Completed" :result res :finished-at (store/now-ms))
         (get-job jm jid))
       (catch e
         (let [st (if (= (str e) "job-cancelled") :cancelled :failed)]
           (swap! (:jobs jm) update jid assoc
                  :status st :error (str e) :message (str "Error: " e) :finished-at (store/now-ms))
           (get-job jm jid)))))))
