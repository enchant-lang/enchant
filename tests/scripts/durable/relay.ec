(ns durable.relay
  (:require [ec.system.cluster :as cluster] [datom :as d] [datom.replica.apply :as log]
            [datom.change.dbsp.replica :as replica] [datom.store.durable :as disk]))

;; Only synthetic, locally generated frames in a private directory.
(def root (ec.sys/env "RELAY_DIR"))
(def stream "relay.1")
(defn tick [n]
  {:basis n :partition ["source-only"]
   :state {:l-map (cond
                    (< n 17) {"a" {:id "a" :target "am"} "b" {:id "b" :target "am"}}
                    (= n 17) {"a" {:id "a" :target "pm"} "b" {:id "b" :target "am"}}
                    :else {"a" {:id "a" :target "pm"}})
           :r-by-k {"am" {:id "am" :value (str n)} "pm" {:id "pm" :value :free}}}})
(defn send-page [source after]
  (let [page (replica/committed-page! source stream after 8)]
    (ec.io.files/write (str root "/page-" after) (cluster/encode-wire page))))
(defn receive-page [after]
  (let [page (cluster/decode-wire (ec.io.files/read (str root "/page-" after)))]
    (assert (= stream (:stream page)))
    (assert (= 18 (:high page)))
    (assert (= after (:after page)))
    (assert (= (min 8 (- 18 after)) (count (:patches page))))
    (doseq [patch (:patches page)]
      (assert (= #{:lineage :position :left :right} (set (keys patch)))))
    page))
(defn refusal [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn deliver [c after]
  (replica/accept-page! c stream (receive-page after)))

(let [phase (ec.sys/env "PHASE")
      source? (= "source" phase)
      path (str root (if source? "/source" "/follower"))
      c (d/connect-with (disk/open path {:layout :paged-ranges}) log/schema)]
  (try
    (case phase
      "source"
      (let [token (log/handoff! c stream 0 nil "trusted")]
        (doseq [n (range 1 19)] (assert (= n (replica/publish! c stream n token (tick n)))))
        (doseq [after [0 8 16]] (send-page c after)))
      "partial"
      (do
        (assert (= :replica-behind (refusal #(deliver c 8))))
        ;; Pause inside the actual acceptance loop after its third sync.
        (let [append replica/commit!]
          (with-redefs [replica/commit!
                        (fn [conn id patch]
                          (let [n (append conn id patch nil)]
                            (when (= n 3)
                              (ec.io.files/write (str root "/partial") "committed")
                              (ec.system.process/sleep 60000))
                            n))]
            (deliver c 0)))
        (throw (ex-info "expected interruption during page delivery" {})))
      "retry"
      (do
        (assert (= 3 (log/position (d/db c) stream)))
        (deliver c 0)
        (assert (= :replica-behind (refusal #(replica/recover c stream 18))))
        (assert (= :replica-behind (refusal #(deliver c 16))))
        (deliver c 8)
        (disk/checkpoint! (:store c)))
      "finish"
      (do
        (assert (= 16 (log/position (d/db c) stream)))
        (deliver c 8)
        (deliver c 16)
        (let [basis (d/basis-t (d/db c))]
          (deliver c 0)
          (deliver c 16)
          (assert (= :operation-conflict
                     (refusal #(replica/commit! c stream (assoc (first (:patches (receive-page 0))) :left {})))))
          (assert (= basis (d/basis-t (d/db c)))))
        (let [view (replica/recover c stream 18)]
          (assert (= {"a" [{:id "a" :target "pm"} {:id "pm" :value :free}]}
                     (get-in view [:state :joined])))
          (assert (empty? (:delta view))))))
    (finally (d/close! c))))
(ec.io.files/write (str root "/verified-" (ec.sys/env "PHASE")) "ok")
