(ns datom.group-commit-test
  (:require [datom :as d] [datom.conn :as conn] [datom.store :as store]
            [datom.store.durable :as disk] [datom.replica.attributes :as a]
            [ec.data.durable :as durable]))

(def p (a/causal-plan "desk" {:hours :counter}))
(defn edit [i] (a/envelope p (str i) [["job" :hours :add 1 []]] nil))
(defn open [dir width]
  (d/connect-with (disk/open dir {:wal-mode :sealed :replica-group-size width}) a/schema))
(defn clear! [dir] (ec.io.files/rm-rf dir) (ec.io.files/rm-rf (str dir ".blobs")))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn await! [a v]
  (let [until (+ (ec.core.time/monotonic-time :millisecond) 10000)]
    (loop []
      (when (not= @a v)
        (assert (< (ec.core.time/monotonic-time :millisecond) until) (str [v @a]))
        (ec.system.process/sleep 1)
        (recur)))))

(doseq [opts [{:replica-group-size 2} {:wal-mode :sealed :replica-group-size 0}
              {:wal-mode :sealed :replica-group-size 65} {:wal-mode :sealed :replica-group-size true}]]
  (let [dir (store/fresh-path ".invalid-group")]
    (assert (= :invalid-replica-group (refused #(disk/open dir opts))))
    (assert (not (ec.io.files/exists? dir)))))

;; Stop each caller AFTER its own turn, while the writer is available
;; to others. Exercise the actual sync and failure fence deterministically.
(doseq [failure? [false true]]
  (let [dir (store/fresh-path ".shared") c (open dir 8)
        pending (atom 0) ready (atom false) returned (atom 0) seals (atom 0)
        turn conn/serialized! publish durable/publish-end!
        submit (fn [e]
                 (try
                   (let [r (a/accept! c p e)] (swap! returned inc) r)
                   (catch err :failed)))]
    (try
      (try
        (a/accept! c p (edit 0))
        (with-redefs [conn/serialized!
                      (fn [conn f]
                        (let [r (turn conn f)]
                          (when (and (vector? r) (true? (second r)) (:position (first r)))
                            (swap! pending inc)
                            (await! ready true))
                          r))
                      durable/publish-end!
                      (fn [wal end]
                        (swap! seals inc)
                        (if failure? (throw (ex-info "lost sync" {:kind :failed-sync}))
                          (publish wal end)))]
          (let [jobs (mapv (fn [e] (Task/async #(submit e))) (mapv edit [1 2 3]))]
            (try
              (await! pending 3)
              (assert (zero? @returned))
              (assert (zero? @seals))
              (assert (nil? (a/confirmed-retry c p (edit 1))))
              (assert (= :read-only-observation (refused #(conn/observing (fn [] (a/accept! c p (edit 4)))))))
              (assert (= :missing-parent
                         (refused #(a/accept! c p (a/envelope p "child" (:ops (edit 1)) (:id (edit 9)))))))
              (finally (reset! ready true)))
            (let [rs (mapv #(Task/await % 15000) jobs)]
              (assert (= 1 @seals))
              (if failure?
                (do (assert (= [:failed :failed :failed] rs)) (assert (zero? @returned)))
                (do
                  (assert (= (mapv (comp :id edit) [1 2 3]) (mapv :id rs)))
                  (assert (= #{2 3 4} (set (map :position rs))))
                  (assert (= 3 (count (set (map #(get-in % [:report :tx]) rs)))))
                  (assert (= 3 @returned)))))))
        (finally (d/close! c)))
      (let [r (open dir 8)]
        (try
          (assert (= (if failure? 1 4) (:high (a/head (d/db r) p))))
          (doseq [i [1 2 3]]
            (let [result (a/retry! r p (edit i))]
              (assert (= (not failure?) (true? (:duplicate result))))))
          (assert (= 4 (:value (a/inspect (a/snapshot! r p) p "job" :hours))))
          (finally (d/close! r))))
      (finally (clear! dir)))))

;; A caller already in the writer must never wait for another turn.
;; A lone edit still publishes, and the reservation scope cannot leak.
(let [dir (store/fresh-path ".solo") c (open dir 2)]
  (try
    (conn/serialized! c
      (fn []
        (let [before (ec.system.process/pdict-get :datom.replica/reserving)]
          (assert (= 1 (:position (a/accept! c p (edit 1)))))
          (assert (= before (ec.system.process/pdict-get :datom.replica/reserving)))
          (assert (store/-synced? (:store c))))))
    (assert (:duplicate (a/retry! c p (edit 1))))
    (finally (d/close! c) (clear! dir))))

;; The width forces publication even when the previous caller has
;; stopped after its transaction. A lost reply is safe to retry.
(let [dir (store/fresh-path ".width") c (open dir 2)
      turn conn/serialized! paused (atom false) resume (atom false)
      seals (atom 0) publish durable/publish-end!]
  (try
    (with-redefs [conn/serialized!
                  (fn [conn f]
                    (let [r (turn conn f)]
                      (when (and (vector? r) (true? (second r)) (= 1 (:position (first r))))
                        (reset! paused true)
                        (await! resume true))
                      r))
                  durable/publish-end!
                  (fn [wal end] (publish wal end) (swap! seals inc))]
      (let [first-job (Task/async #(a/accept! c p (edit 1)))]
        (try
          (await! paused true)
          (assert (= 0 @seals))
          (assert (= 2 (:position (a/accept! c p (edit 2)))))
          (assert (= 1 @seals))
          (assert (:duplicate (a/retry! c p (edit 1))))
          (assert (= 1 @seals))
          (finally (reset! resume true)))
        (assert (= 1 (:position (Task/await first-job 15000))))
        (assert (= 1 @seals))))
    (finally (d/close! c) (clear! dir))))
