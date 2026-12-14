(ns datom.confirmed-retry-test
  (:require [datom :as d] [datom.conn :as conn] [datom.store :as store]
            [datom.store.durable :as disk] [datom.replica.attributes :as a]
            [datom.replica.routing :as routing] [dev.verify.model :as model]))

(def path (store/fresh-path ".receipts"))
(def p (a/plan "receipts" {:amount :counter}))
(defn open [] (d/connect-with (disk/open path {:layout :paged-ranges}) a/schema))
(defn edit [c nonce amount]
  (a/prepare (d/db c) p nonce [["sale" :amount :add amount]]))
(defn rejected [f] (try (f) nil (catch e (ex-data e))))
(defn await! [state expected]
  (let [until (+ (ec.core.time/monotonic-time :millisecond) 10000)]
    (loop []
      (when (not= expected @state)
        (assert (< (ec.core.time/monotonic-time :millisecond) until) (str expected))
        (ec.system.process/sleep 1)
        (recur)))))

(try
  (let [c (open) first-edit (edit c "a" 1) next-edit (edit c "b" 2)
        duplicate {:id (:id first-edit) :duplicate true :delta []}]
    (try
      ;; An uncertain first attempt might never have reached the writer.
      (assert (nil? (a/confirmed-retry c p first-edit)))
      (assert (= 1 (:position (a/retry! c p first-edit))))
      (assert (= duplicate (a/confirmed-retry c p first-edit)))
      (assert (= :invalid-envelope
                 (:kind (rejected #(a/retry! c p (assoc first-edit :nonce "changed"))))))
      (assert (= :read-only-observation
                 (:kind (rejected #(conn/observing (fn [] (a/retry! c p first-edit)))))))
      (assert (nil? (conn/confirmed-view (assoc c :basis (atom @(:basis c))))))
      (conn/guard! c :tests/guard (fn [_] true))
      (try
        (assert (nil? (a/confirmed-retry c p first-edit)))
        (assert (= duplicate (a/retry! c p first-edit)))
        (finally (conn/unguard! c :tests/guard)))
      ;; Stall the writer twice. An older synced edit can be confirmed
      ;; while it is busy. A published but unsynced edit cannot.
      (let [phase (atom :starting) gate (atom :hold)
            job (Task/async
                  (fn []
                    (conn/serialized! c
                      (fn []
                        (reset! phase :inside)
                        (await! gate :publish)
                        (d/transact! c (:tx (a/acceptance (d/db c) p next-edit)))
                        (reset! phase :published)
                        (await! gate :finish)
                        (store/sync! (:store c))
                        :done))))]
        (try
          (await! phase :inside)
          (assert (= (:id first-edit) ((:write (routing/local c p "east" "one")) first-edit)))
          (assert (= duplicate (a/retry! c p first-edit)))
          (assert (nil? (a/confirmed-retry c p next-edit)))
          (reset! gate :publish)
          (await! phase :published)
          (assert (= 2 (:high (a/head (d/db c) p))))
          (assert (nil? (a/confirmed-retry c p next-edit)))
          (assert (nil? (a/confirmed-retry c p first-edit)))
          (finally (reset! gate :finish) (assert (= :done (Task/await job 15000))))))
      (assert (:duplicate (a/confirmed-retry c p next-edit)))
      (disk/checkpoint! (:store c))
      (assert (= duplicate (a/confirmed-retry c p first-edit)))
      (finally (d/close! c)))
    (assert (nil? (a/confirmed-retry c p first-edit)))
    (assert (some? (rejected #(a/retry! c p first-edit))))
    (let [fresh (open)]
      (try
        (assert (nil? (a/confirmed-retry fresh p first-edit)))
        (with-redefs [store/sync! (fn [_] (throw (ex-info "Injected sync failure" {:kind :failed-sync})))]
          (assert (= :failed-sync (:kind (rejected #(a/retry! fresh p first-edit))))))
        (assert (nil? (a/confirmed-retry fresh p first-edit)))
        (assert (= duplicate (a/retry! fresh p first-edit)))
        (assert (= duplicate (a/confirmed-retry fresh p first-edit)))
        (assert (= 3 (:value (a/inspect (d/db fresh) p "sale" :amount))))
        (finally (d/close! fresh)))))
  (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))

;; Two ordered pairs have six interleavings. Run the real publication
;; and sync before pin (0), between pin and checking durability (1),
;; or after the durability observation, before returning it (2).
(def schedules [[0 0] [0 1] [0 2] [1 1] [1 2] [2 2]])
(defn observe [[publish sync]]
  (let [c (open) s (:store c) old (edit c "old" 1) e (edit c "new" 2)
        synced? store/-synced? seen (atom 0)
        step! (fn [i]
                (when (= i publish)
                  (d/transact! c (:tx (a/acceptance (d/db c) p e))))
                (when (= i sync) (store/sync! s)))]
    (try
      (a/accept! c p old)
      (step! 0)
      (let [reply (with-redefs [store/-synced?
                                (fn [store]
                                  (swap! seen inc)
                                  (step! 1)
                                  (let [answer (synced? store)]
                                    (step! 2)
                                    answer))]
                    (a/confirmed-retry c p e))]
        (assert (= 1 @seen))
        (assert (= 3 (:value (a/inspect (d/db c) p "sale" :amount))))
        (assert (:duplicate (a/confirmed-retry c p e)))
        (boolean (:duplicate reply)))
      (finally (d/close! c) (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))))

(let [observed (zipmap schedules (mapv observe schedules))
      check (fn [rule]
              (model/forall (model/gen-elements schedules)
                            (fn [order] (= (get observed order) (rule order))) {}))
      result (check (fn [[publish sync]] (and (zero? publish) (< sync 2))))]
  (assert (= :proven-bounded (:modality result)))
  (assert (= 6 (:tried result)))
  ;; Both trusting mere visibility and reading the latest view after the
  ;; durability check acknowledge an edit outside the verified prefix.
  (assert (= :refuted (:modality (check (fn [[publish _]] (zero? publish))))))
  (assert (= :refuted (:modality (check (fn [[publish sync]] (or (= 2 publish) (< sync 2))))))))
