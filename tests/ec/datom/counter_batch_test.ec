(ns datom.counter-batch-test
  (:require [datom :as d] [datom.conn :as conn] [datom.store :as store]
            [datom.store.durable :as disk] [datom.schema.basis :as marks]
            [datom.codec.value :as codec] [ec.data.durable :as wal]))

(def counter conn/TX-COUNTER-KEY)
(def path (str (ec.sys/tmp-dir) "/batch-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [] (d/connect-with (disk/open path {:layout :paged-ranges}) []))
(defn frames [s] (:wal-records (disk/stats s)))
(defn failed [f] (try (f) nil (catch e (:kind (ex-data e)))))

(try
  (let [c (open) s (:store c) initial (frames s)]
    (try
      (assert (store/counter-batch? s))
      (assert (nil? (store/-get s counter)))
      (let [tx (:tx (d/load-facts! c [[:db/add 41 :db/doc "one"]]))]
        (assert (= tx conn/FIRST-TX (store/-get s counter)))
        (assert (= (inc initial) (frames s)))
        (assert (= tx (marks/basis-t-for s :db/doc nil)))
        (let [current (frames s)
              original wal/commit!
              competing (inc tx)
              ;; Consume the proposed tx after the durable adapter read its
              ;; guard, before the WAL lock checks the exact previous bytes.
              race (fn [h ops sync? guard]
                     (assert sync?)
                     (assert (= counter (first guard)))
                     (wal/put! h counter (codec/encode-slot competing) true)
                     (original h ops sync? guard))]
          (with-redefs [wal/commit! race]
            (assert (= :counter-changed
                       (failed #(d/load-facts! c [[:db/add 42 :db/doc "lost"]])))))
          (assert (= (inc current) (frames s)))
          (assert (= competing (store/-get s counter)))
          (assert (= tx (d/basis-t (d/db c)) (marks/basis-t-for s :db/doc nil)
                       (:db/doc (marks/committed-marks s))))
          (assert (empty? (d/datoms (d/db c) :eavt 42)))
          (assert (= (+ tx 2) (:tx (d/load-facts! c [[:db/add 43 :db/doc "three"]]))))
          (assert (= (+ current 2) (frames s)))))
      (finally (d/close! c))))
  (let [c (open) s (:store c)]
    (try
      (assert (= (+ conn/FIRST-TX 2) (store/-get s counter)))
      (assert (= "one" (:db/doc (d/entity (d/db c) 41))))
      (assert (empty? (d/datoms (d/db c) :eavt 42)))
      (assert (= "three" (:db/doc (d/entity (d/db c) 43))))
      (let [n (frames s) prior (store/-get s counter)]
        (assert (= :invalid-counter-step
                   (failed #(store/commit-with-counter! s [] [counter prior prior]))))
        (assert (= n (frames s))))
      ;; Stored nil is corrupt. A missing-key guard cannot overwrite it.
      (store/-put s counter nil)
      (let [n (frames s)]
        (assert (= :counter-changed
                   (failed #(store/commit-with-counter! s [] [counter nil conn/FIRST-TX]))))
        (assert (= :invalid-store-counter
                   (failed #(d/load-facts! c [[:db/add 44 :db/doc "no"]]))))
        (assert (= n (frames s))))
      (finally (d/close! c))))
  (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))
