(ns durable.id-transition
  (:require [datom :as d] [datom.conn :as conn] [datom.store :as store]
            [datom.store.durable :as disk]))
;; Pin the layout value here so this same fixture loads on the previous runtime.
(def base 4503599627370496)
(def c (d/connect-with (disk/open (ec.sys/env "STORE_DIR") {:layout :paged-ranges}) []))
(def n (case (ec.sys/env "PHASE") "new" 0 "previous" 1 "resume" 2))
(try
  (when (zero? n)
    (store/-put (:store c) conn/ENTITY-COUNTER-KEY 999999))
  (doseq [i (range n)]
    (let [row (d/entity (d/db c) (+ base i))]
      (assert (= (str "row" i) (:db/doc row)))
      (assert (nil? (:db/txInstant row)))))
  (let [r (d/transact! c [{:db/id -1 :db/doc (str "row" n)}])]
    (println :phase n :id (get (:tempids r) -1) :tx (:tx r))
    (assert (= (+ base n) (get (:tempids r) -1)))
    (assert (= (+ 1000000 n) (:tx r)))
    (store/sync! (:store c)))
  (finally (d/close! c)))
