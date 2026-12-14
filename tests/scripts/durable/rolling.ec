(ns durable.rolling
  (:require [datom :as d] [datom.store.durable :as disk]
            [datom.replica.concurrent :as peer] [clojure.string :as str]))
;; Private fault injection fixture. One process and one store per socket.
(def root (ec.sys/env "ROLLING"))
(def k "demo")
(def c (d/connect-with (disk/open (str root "/store") {:layout :paged-ranges}) peer/schema))
(defn respond [line]
  (let [[op n version] (str/split (str/trim line) #"/")]
    (case op
      "read" (try
               (let [v (peer/snapshot! c k [version])]
                 (assert (= :present (:status v)))
                 (first (:values v)))
               (catch e (if (= :behind (:kind (ex-data e))) "behind" (throw e))))
      "sample" (let [v (peer/snapshot! c k [version])]
                 (assert (contains? #{:present :conflict} (:status v)))
                 (str/join "," (sort (:values v))))
      "history" (let [v (peer/snapshot! c k (vec (str/split version #",")))]
                  (assert (= :present (:status v)))
                  (first (:values v)))
      "conflict" (let [heads (vec (str/split version #","))
                       v (peer/snapshot! c k heads)]
                   (assert (= :conflict (:status v)))
                   (assert (= heads (:heads v)))
                   (str/join "," (sort (:values v))))
      "write" (let [base {:key k :heads (if (= "root" version) [] (vec (str/split version #",")))}
                    id (peer/accept! c k (peer/edit base n n))]
                (when (= n (ec.sys/env "LOSE_REPLY"))
                  (ec.io.files/write (str root "/synced") "ok")
                  (ec.system.process/sleep 60000))
                id))))
(let [[status listener] (ec.io.net/listen-unix (str root "/sock") :line)]
  (assert (= :ok status))
  (try
    (ec.io.files/write (str root "/ready") "ok")
    (loop []
      (let [[accepted client] (ec.io.net/accept listener)]
        (assert (= :ok accepted))
        (try
          (let [[received s] (ec.io.net/recv client 0 10000)]
            (assert (= :ok received))
            (assert (= :ok (ec.io.net/send client
                              (str (respond (if (string? s) s (ec.str/from-unicode s))) "\n")))))
          (finally (ec.io.net/close client))))
      (recur))
    (finally (ec.io.net/close listener) (d/close! c))))
