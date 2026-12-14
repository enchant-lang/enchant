(ns durable.live-peer
  (:require [datom :as d] [datom.replica.apply :as log] [datom.store.durable :as disk]
            [datom.change.dbsp.replica :as replica] [datom.change.dbsp.transfer :as transfer]))

(def root (ec.sys/env "RELAY_DIR"))
(def stream "relay.1")
(def socket-path (if (= "live-source" (ec.sys/env "PHASE"))
                   (str root "/live.sock") "/run/datom-relay/pull.sock"))
(defn checked! [phase]
  (ec.io.files/write (str root "/verified-" phase) "ok"))

(let [phase (ec.sys/env "PHASE") source? (= "live-source" phase)
      path (str root (if source? "/source" "/live-follower"))
      c (d/connect-with (disk/open path {:layout :paged-ranges}) log/schema)]
  (try
    (case phase
      "live-source"
      (let [owner (log/handoff! c stream 0 nil "trusted")
            [status listener] (ec.io.net/listen-unix socket-path :line)]
        (assert (= status :ok))
        (try
          (assert (= :sent (transfer/serve-once! c stream listener)))
          ;; The next pull observes a later basis on the already open writer.
          (replica/publish! c stream 19 owner
            {:basis 19 :partition ["source-only"]
             :state {:l-map {"b" {:id "b" :target "pm"}}
                     :r-by-k {"pm" {:id "pm" :value :busy}}}})
          (checked! phase)
          (loop [] (transfer/serve-once! c stream listener) (recur))
          (finally (ec.io.net/close listener))))
      "live-first"
      (assert (= {:after 0 :through 7 :position 7 :high 18}
                 (transfer/pull! c stream socket-path 7)))
      "live-deny"
      (let [basis (d/basis-t (d/db c))]
        (assert (= 7 (log/position (d/db c) stream)))
        (assert (= :relay-unavailable
                   (try (transfer/pull! c stream socket-path 7) nil (catch e (:kind (ex-data e))))))
        (assert (= basis (d/basis-t (d/db c)))))
      "live-crash"
      (let [append replica/commit!]
        (with-redefs [replica/commit!
                      (fn [conn id patch]
                        (let [n (append conn id patch nil)]
                          (when (= n 10)
                            (checked! phase)
                            (ec.system.process/sleep 60000))
                          n))]
          (transfer/pull! c stream socket-path 7))
        (throw (ex-info "Expected guest crash before page acknowledgement" {})))
      "live-finish"
      (do
        (doseq [[after n] [[10 17] [17 19] [19 19]]]
          (assert (= {:after after :through n :position n :high 19}
                     (transfer/pull! c stream socket-path 7))))
        (assert (= {"b" [{:id "b" :target "pm"} {:id "pm" :value :busy}]}
                   (get-in (replica/recover c stream 19) [:state :joined])))))
    (finally (d/close! c)))
  (checked! phase))
