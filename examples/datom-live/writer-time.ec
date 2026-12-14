(ns examples.datom-live.writer-time
  "Temporary probes for the native two-office exercise. Keep only elapsed times."
  (:require [datom :as d] [datom.conn :as conn] [datom.store :as store]
            [datom.tx :as tx] [datom.change.current :as current] [datom.index :as index]
            [datom.replica.attributes :as a] [ec.data.durable :as durable]
            [ec.data.ranges :as ranges]))

(defn us [] (ec.core.time/monotonic-time :microsecond))

;; Only the foreground accept! call carries a sample. A repair on the
;; same connection must not charge its own transaction to this request.
(defn timed [field f]
  (fn [& args]
    (if-let [sample (Process/get :office/attempt)]
      (let [start (us) result (apply f args) elapsed (- (us) start)]
        (swap! sample update field (fn [n] (+ (or n 0) elapsed)))
        result)
      (apply f args))))

(defn dispatch [call]
  (fn [pid f timeout]
    (let [sample (Process/get :office/attempt)]
      (if (and sample (= pid (:writer @sample)))
        (let [sent (us)]
          (call pid (fn [state]
                      (swap! sample assoc :dispatch (- (us) sent))
                      (f state)) timeout))
        (call pid f timeout)))))

(defn observe [samples accept]
  (fn [c p e]
    (let [sample (atom {:writer (:writer c)})]
      (assert (nil? (Process/get :office/attempt)))
      (Process/put :office/attempt sample)
      (try
        (let [start (us) receipt (accept c p e) total (- (us) start)
              {:keys [dispatch plan transact storage sync stage resolve realize projections indexes lookup]} @sample
              retry? (:duplicate receipt)
              _ (assert (if dispatch
                          (and plan sync (if retry? (nil? transact) (and transact storage resolve realize projections indexes)))
                          (and retry? lookup (nil? transact) (nil? sync))))
              row {:dispatch (or dispatch 0) :lookup (or lookup 0) :plan (or plan 0)
                   :transaction (- (or transact 0) (or storage 0))
                   :storage (- (or storage 0) (or stage 0)) :stage (or stage 0) :sync (or sync 0)
                   :other (- total (or dispatch 0) (or lookup 0) (or plan 0) (or transact 0) (or sync 0))}]
          (assert (and (every? #(<= 0 %) (vals row)) (= total (reduce + 0 (vals row)))))
          (swap! samples update (if retry? :retry :first) conj
                 (assoc row :total total :queued (some? dispatch) :resolve (or resolve 0) :realize (or realize 0)
                            :projections (or projections 0) :indexes (or indexes 0)))
          receipt)
        (finally (ec.system.process/clear-local :office/attempt))))))

(defn run! [work]
  (let [samples (atom {:first [] :retry []})
        accept a/accept! measured (observe samples accept)
        result (with-redefs [a/accept! (fn [c p e]
                                         ((if (Process/get :office/attempt) accept measured) c p e))
                             a/retry! (observe samples a/retry!)
                             a/confirmed-retry (timed :lookup a/confirmed-retry)
                             conn/agent-get-and-update (dispatch conn/agent-get-and-update)
                             a/acceptance (timed :plan a/acceptance)
                             d/transact! (timed :transact d/transact!)
                             durable/guarded-write! (timed :storage durable/guarded-write!)
                             tx/resolve-tempids-batched (timed :resolve tx/resolve-tempids-batched)
                             tx/realize-with-reader (timed :realize tx/realize-with-reader)
                             current/grouped-ops (timed :projections current/grouped-ops)
                             index/write-datoms (timed :indexes index/write-datoms)
                             store/sync! (timed :sync store/sync!)
                             ranges/stage! (timed :stage ranges/stage!)]
                 (work))]
    [result @samples]))

(defn report [samples expected percentiles]
  (doseq [kind [:first :retry]]
    (let [rows (get samples kind)
          total (transduce (map :total) + 0 rows)]
      (assert (= expected (count rows)))
      (println kind :samples expected :total-us total :queued (count (filterv :queued rows))
               :with-checkpoint (count (filterv #(pos? (:stage %)) rows)))
      (doseq [k [:dispatch :lookup :plan :transaction :storage :stage :sync :other :total
                 :resolve :realize :projections :indexes]]
        (let [times (mapv k rows) sum (reduce + 0 times)]
          (when (pos? sum)
            (println kind (if (contains? #{:resolve :realize :projections :indexes} k) :nested :phase)
                     k :us-p50-p95-p99-max (percentiles times)
                     :sum-us sum)))))))
