(ns ec.data.online-maintenance-test
  (:require [ec.data.durable :as d] [ec.data.ranges :as ranges]
            [ec.dev.check.verify.model :as model]))

(defn fresh [] (str (ec.sys/tmp-dir) "/online-" (ec.sys/pid) "-" (ec.sys/unique-id)))

(defn racing-write! [h]
  (assert (d/cas! h "a" "cut" "won"))
  (assert (not (d/cas! h "a" "cut" "lost")))
  (assert (= 2 (d/commit! h [[:delete "b"] [:put "c" "new"]] true ["a" "won"])))
  (d/put! h "d" "last" false))

(def expected [["a" "won"] ["c" "new"] ["d" "last"]])
(defn race! [layout maintain]
  (let [path (fresh) h (d/open path {:layout layout}) stage ranges/stage!]
    (try
      (try
        (d/put! h "a" "old")
        (d/checkpoint! h)
        (d/commit! h [[:put "a" "cut"] [:put "b" "remove"]])
        ;; Wait for another task inside staging. Holding the append lock
        ;; until publication would prevent this task from completing.
        (with-redefs [ranges/stage!
                      (fn [& args]
                        (let [result (apply stage args)]
                          (assert (= :ok (Task/await (Task/async #(racing-write! h)) 5000)))
                          result))]
          (assert (= 2 (:entries (maintain h)))))
        (assert (= 2 (:entries (d/verify-ranges! h))))
        (assert (= 4 (:wal-records (d/stats h))))
        (assert (= expected (d/range h nil nil)))
        (finally (d/close h)))
      (let [r (d/open path)]
        (try
          (assert (= expected (d/range r nil nil)))
          (assert (= 3 (:entries (d/checkpoint! r))))
          (assert (zero? (:wal-bytes (d/stats r))))
          (assert (= expected (d/range r nil nil)))
          (finally (d/close r))))
      (finally (ec.io.fs/rm-rf path)))))

(doseq [layout [:ranges :paged-ranges] maintain [d/checkpoint! d/compact-ranges!]]
  (race! layout maintain))

;; Force a guarded oversized writer into the budget wait. An ordinary
;; append wins while it waits. The old guard must fail on reacquisition.
(let [path (fresh) h (d/open path {:layout :paged-ranges :wal-budget 128})
      stage ranges/stage! lock d/with-maintenance waiting (atom false)
      job (atom nil) large (apply str (repeat 256 "x"))]
  (try
    (d/put! h "a" "cut" true)
    (with-redefs [ranges/stage!
                  (fn [& args]
                    (let [result (apply stage args)]
                      (with-redefs [d/with-maintenance
                                    (fn [handle f] (reset! waiting true) (lock handle f))]
                        (reset! job (Task/async #(d/cas! h "a" "cut" large)))
                        (loop [i 0]
                          (when-not @waiting
                            (assert (< i 500))
                            (ec.runtime.process/sleep 2)
                            (recur (inc i))))
                        (assert (d/cas! h "a" "cut" "won")))
                      result))]
      (d/compact-ranges! h))
    (assert (= false (Task/await @job 5000)))
    (assert (= "won" (d/get h "a")))
    (assert (= 2 (:wal-records (d/stats h))))
    (assert (d/cas! h "a" "won" large))
    (assert (= 1 (:wal-records (d/stats h))))
    (assert (= large (d/get h "a")))
    (finally (d/close h) (ec.io.fs/rm-rf path))))

;; Enumerate two successive cuts. Inject a failure after the tail is
;; acknowledged, while the new pack is still unpublished.
(defn check-cuts! [[first-value second-value fail?]]
  (let [path (fresh) stage ranges/stage!
        h (d/open path {:layout :paged-ranges})
        expected (fn [v] (if v [["keep" "stable"] ["key" v]] [["keep" "stable"]]))
        overlap (fn [v abort?]
                  (with-redefs [ranges/stage!
                                (fn [& args]
                                  (let [result (apply stage args)]
                                    (if v (d/put! h "key" v true) (d/delete! h "key" true))
                                    (when abort? (throw (ex-info "abort" {:reason :abort})))
                                    result))]
                    (assert (= abort? (try (d/checkpoint! h) false
                                          (catch e (if (= :abort (:reason (ex-data e))) true (throw e)))))))
                  (assert (not (contains? @(:state h) :staged-tail)))
                  (assert (= (expected v) (d/range h nil nil))))]
    (try
      (try
        (d/commit! h [[:put "keep" "stable"] [:put "key" "a"]])
        (overlap first-value fail?)
        (overlap second-value false)
        (assert (= 3 (:wal-records (d/stats h))))
        ;; 'keep' was checkpointed, so it should no longer be in memory.
        (assert (nil? (ec.data.sorted/lookup (:delta @(:state h)) "keep")))
        (finally (d/close h)))
      (let [r (d/open path)]
        (try
          (assert (= (expected second-value) (d/range r nil nil)))
          (d/checkpoint! r)
          (assert (= (expected second-value) (d/range r nil nil)))
          (finally (d/close r))))
      true
      (finally (ec.io.fs/rm-rf path)))))

(let [values [nil "a" "b"]
      cases (vec (for [a values b values fail? [true false]] [a b fail?]))
      proof (model/forall (model/gen-elements cases) check-cuts! {})]
  (assert (= :proven-bounded (:modality proof)) (str proof))
  (assert (= 18 (:tried proof))))
