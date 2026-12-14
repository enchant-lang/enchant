(ns durable.directory (:require [ec.data.durable :as d]))
(defn k [i] (str "shared-prefix-longer-than-twenty/" (+ 100000 i)))
(def root (ec.sys/env "STORE_DIR"))
(defn refused? [f] (try (f) false (catch e (= :range-corruption (:reason (ex-data e))))))
(let [h (d/open root)]
  (try
    (assert (= :paged-ranges (:layout (d/stats h))))
    (assert (zero? (:reclaimable-bytes (d/stats h))))
    (doseq [i [0 15 16 127 128 255 256 1024 2049 4095 4096]]
      (assert (= (str i) (d/get h (k i)))))
    (let [fd (ec.io.fd/open (str root "/ec.pages.1") :rw) at (parse-long (ec.sys/env "LEAF"))
          original (ec.io.fd/pread fd at 1)]
      (try
        (ec.io.fd/write-at fd at "!")
        (assert (refused? #(d/get h (k 0))))
        (assert (refused? #(d/verify-ranges! h)))
        (finally (ec.io.fd/write-at fd at original) (ec.io.fd/close fd))))
    (assert (= 4097 (:pages (d/verify-ranges! h))))
    (let [seen (atom 0)]
      (d/visit h nil nil false
        (fn [key value]
          (when (zero? @seen)
            (d/commit! h (into [[:put "" "first"] [:put (k 2100) "middle"] [:put "z" "last"]]
                               (mapv (fn [i] [:delete (k i)]) (range 120 640))))
            (assert (< (:written (d/checkpoint! h)) 65536)))
          (assert (= (k @seen) (ec.data.bytes/to-string key)))
          (assert (= (str @seen) (ec.data.bytes/to-string value)))
          (swap! seen inc)
          true))
      (assert (= 4097 @seen)))
    (assert (= 3579 (:entries (d/verify-ranges! h))))
    (assert (= 84 (:written (d/checkpoint! h))))
    (finally (d/close h))))
(let [h (d/open root)]
  (try
    (assert (= "middle" (d/get h (k 2100))))
    (assert (nil? (d/get h (k 120))))
    (assert (= [[(k 119) "119"] [(k 640) "640"]] (d/range h (k 119) (k 641))))
    (finally (d/close h))))
