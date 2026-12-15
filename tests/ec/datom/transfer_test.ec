(ns ec.datom.transfer-test
  (:require [datom :as d] [datom.store.durable :as disk] [datom.replica.apply :as log]
            [datom.change.dbsp.replica :as r] [datom.change.dbsp.transfer :as t]))

(defn open-store [p] (d/connect-with (disk/open p {:layout :paged-ranges}) log/schema))
(defn refusal [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn batch [n value]
  {:lineage "s" :position n :left {} :right {"x" {:id "x" :value value}}})

(let [root (str (ec.sys/tmp-dir) "/transfer-" (ec.sys/pid) "-" (ec.sys/unique-id))
      c (open-store (str root "/source")) f (open-store (str root "/follower"))
      socket (str root "/local.sock") [status listener] (ec.io.net/listen-unix socket :line)
      serve (fn [] (Task/async (fn [] (t/serve-once! c "s" listener))))
      pull (fn [] (let [job (serve) result (t/pull! f "s" socket 64)]
                    (assert (= :sent (Task/await job 30000)))
                    result))
      data (loop [v "x" i 18] (if (zero? i) v (recur (str v v) (dec i))))]
  (try
    (assert (= :ok status))
    (assert (= :invalid-request (refusal #(t/pull! f "s" socket 65))))
    (let [job (serve)]
      (assert (= :relay-unavailable (refusal #(t/pull! f "other" socket 1))))
      (assert (= {:error :invalid-request} (Task/await job 30000))))
    (doseq [n (range 1 5)] (assert (= n (r/commit! c "s" (batch n (str data n))))))
    (assert (= {:after 0 :position 2 :through 2 :high 4} (pull)))
    (assert (= {:after 2 :position 4 :through 4 :high 4} (pull)))
    (assert (= {:after 4 :position 4 :through 4 :high 4} (pull)))
    (assert (= (str data 4) (get-in (r/recover f "s" 4) [:state :r-by-k "x" :value])))
    (assert (= 5 (r/commit! c "s" (batch 5 (str data data data data)))))
    (let [job (serve)]
      (assert (= :relay-unavailable (refusal #(t/pull! f "s" socket 8))))
      (assert (= {:error :oversize-patch} (Task/await job 30000))))
    (assert (= 4 (log/position (d/db f) "s")))
    (finally (ec.io.net/close listener) (d/close! c) (d/close! f) (ec.io.files/rm-rf root))))
