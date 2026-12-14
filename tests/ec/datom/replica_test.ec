(ns ec.datom.replica-test
  (:require [datom :as d] [datom.replica.apply :as log]
            [datom.change.dbsp.replica :as r] [datom.store.durable :as disk]))

(defn refusal [f] (try (f) nil (catch e (:kind (ex-data e)))))
(let [path (str (ec.sys/tmp-dir) "/joined-" (ec.sys/pid) "-" (ec.sys/unique-id))
      open (fn [] (d/connect-with (disk/open path {:layout :ranges}) log/schema))
      c (open) stream "desk.1"
      batch (fn [n] {:lineage stream :position n
                     :left (if (= 1 n) {"a" {:id "a" :target "am"}} {})
                     :right {"am" {:id "am" :value (str n)}}})]
  (try
    (assert (= :replica-behind (refusal #(r/recover c stream 1))))
    (assert (= :out-of-order (refusal #(r/commit! c stream (batch 2)))))
    (assert (= :invalid-projection (refusal #(r/commit! c "other" (batch 1)))))
    (doseq [n (range 1 19)] (assert (= n (r/commit! c stream (batch n)))))
    (disk/checkpoint! (:store c))
    (d/close! c)
    (let [c2 (open)]
      (try
        (assert (= 1 (r/commit! c2 stream (batch 1))))
        (assert (= :operation-conflict (refusal #(r/commit! c2 stream (assoc (batch 1) :right {})))))
        (let [v (r/recover c2 stream 18)]
          (assert (= 18 (:position v)))
          (assert (empty? (:delta v)))
          (assert (= "18" (get-in v [:state :joined "a" 1 :value]))))
        (r/commit! c2 stream (assoc (batch 19) :left {"a" nil}))
        (assert (empty? (get-in (r/recover c2 stream 19) [:state :joined])))
        (finally (d/close! c2))))
    (finally (d/close! c) (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs")))))
