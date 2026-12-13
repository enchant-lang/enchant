(ns ec.datom.publisher-test
  (:require [datom :as d] [datom.replica.apply :as log]
            [datom.dbsp.replica :as r] [datom.store-durable :as disk]))

(defn refusal [f] (try (f) nil (catch e (:kind (ex-data e)))))
(def stream "desk.1")
(defn batch [n]
  {:lineage stream :position n
   :left (if (= 1 n) {"a" {:id "a" :target "am"}} {})
   :right {"am" {:id "am" :value (str n)}}})
(defn open-store [path] (d/connect-with (disk/open path {:layout :paged-ranges}) log/schema))

(let [root (str (ec.sys/tmp-dir) "/publisher-" (ec.sys/pid) "-" (ec.sys/unique-id))
      path (str root "/source") source (open-store path)
      follower (open-store (str root "/follower"))]
  (try
    ;; Enroll after an existing prefix. A stale handoff cannot skip a write.
    (assert (= 1 (r/commit! source stream (batch 1))))
    (assert (= :position-changed (refusal #(log/handoff! source stream 0 nil "a"))))
    (let [a (log/handoff! source stream 1 nil "a")
          _ (assert (= 2 (r/commit! source stream (batch 2) a)))
          _ (assert (= a (log/handoff! source stream 1 nil "a")))
          _ (assert (= :position-changed (refusal #(log/handoff! source stream 1 a "b"))))
          requests (mapv (fn [i]
                           (Task/async
                             (fn [] (try (log/handoff! source stream 2 a (str "worker-" i))
                                         (catch e (:kind (ex-data e)))))))
                         (range 8))
          answers (mapv #(Task/await % 30000) requests)
          winner (first (filterv map? answers))]
      (assert (= 7 (count (filterv #(= :writer-fenced %) answers))))
      (assert (= 2 (:epoch winner)))
      (disk/checkpoint! (:store source))
      (d/close! source)
      (let [c (open-store path)]
        (try
          (assert (= winner (log/handoff! c stream 2 a (:owner winner))))
          (assert (= :writer-fenced (refusal #(r/commit! c stream (batch 3) a))))
          (assert (= :writer-fenced (refusal #(r/commit! c stream (batch 3)))))
          (assert (= :writer-fenced (refusal #(r/commit! c stream (batch 2) a))))
          (assert (= :writer-fenced (refusal #(log/handoff! c stream 1 nil "a"))))
          (assert (= :writer-fenced (refusal #(r/commit! c stream (batch 3) (assoc winner :owner "a")))))
          (let [a3 (log/handoff! c stream 2 winner "a")]
            (assert (= 3 (:epoch a3)))
            (assert (= :writer-fenced (refusal #(r/commit! c stream (batch 3) a))))
            (doseq [n (range 3 20)] (assert (= n (r/commit! c stream (batch n) a3)))))
          (assert (= :invalid-projection (refusal #(r/committed-page! c stream 0 65))))
          (assert (= :replica-behind (refusal #(r/committed-page! c stream 20 1))))
          (let [delayed (first (:patches (r/committed-page! c stream 6 1)))]
            (assert (= :out-of-order (refusal #(r/commit! follower stream delayed)))))
          (doseq [after [0 5 5 10 15 19]]
            (let [page (r/committed-page! c stream after 5)]
              (assert (= 19 (:high page)))
              (assert (= (min 19 (+ after 5)) (:through page)))
              (assert (= (- (:through page) after) (count (:patches page))))
              (doseq [patch (:patches page)] (r/commit! follower stream patch))))
          (assert (= (r/recover c stream 19) (r/recover follower stream 19)))
          (finally (d/close! c)))))
    (finally (d/close! source) (d/close! follower) (ec.io.fs/rm-rf root))))
