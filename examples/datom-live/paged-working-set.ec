(ns example.paged-working-set
  "Exercise Datom's paged storage engine with a bounded buffer and a restart."
  (:require [datom.store :as store] [ec.data.durable :as disk]))

(def n (if (= "1" (ec.sys/env "DATOM_LARGE_PAGES")) 3072 64))
(def path (store/fresh-path ".working-set"))
(defn open [] (disk/open path {:layout :paged-ranges :wal-budget 2097152}))
(def tail (ec.data.bytes/from-iolist (vec (repeat 4095 "abcdefgh"))))
(defn key-of [i] (ec.data.bytes/pack [:u64 i]))
(defn value-of [i] (ec.data.bytes/concat [(key-of i) tail]))
(defn check-value [h i expected]
  (assert (zero? (ec.data.bytes/compare (value-of expected) (disk/get h (key-of i))))))

(try
  (let [h (open)]
    (try
      (doseq [base (range 0 n 16)]
        (disk/commit! h (into [] (map #(vector :put (key-of %) (value-of %)))
                              (range base (+ base 16))) false))
      (let [snapshot (disk/checkpoint! h)]
        (assert (= n (:entries snapshot)))
        (println "Checkpoint" n "rows, payload bytes" (* n 32768)
                 "pages" (:pages (disk/stats h))))
      ;; Keep the replacement in the WAL for the next opener.
      (disk/put! h (key-of 0) (value-of n) true)
      (finally (disk/close h))))
  (let [h (open)]
    (try
      (assert (= n (:entries (disk/verify-ranges! h))))
      ;; 37 is coprime to both sizes. Read every key in a different order.
      (dotimes [k n]
        (let [i (mod (* 37 k) n)]
          (check-value h i (if (zero? i) n i))))
      (assert (= n (:entries (disk/checkpoint! h))))
      (println "All values verified after replay and checkpoint")
      (finally (disk/close h))))
  (finally (ec.io.files/rm-rf path)))
