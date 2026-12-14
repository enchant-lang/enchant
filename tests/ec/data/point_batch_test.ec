(ns ec.data.point-batch-test
  (:require [ec.data.durable :as d] [ec.data.ranges :as ranges]))

(doseq [opts [{} {:layout :ranges} {:layout :paged-ranges}]]
  (let [dir (str (ec.sys/tmp-dir) "/points-" (ec.sys/pid) "-" (ec.sys/unique-id))
        h (d/open dir opts)
        key-of (fn [i] (str "k" (+ 1000 (* 2 i))))
        ks ["a" "k1000" "k1001" "k1002" "k1000" "k1256" "k1500" "k1254" "z"]]
    (try
      (d/commit! h (mapv (fn [i] [:put (key-of i) (str i)]) (range 260)))
      (assert (= [] (d/get-many h [])))
      (assert (= (mapv #(d/get h %) ks) (d/get-many h ks)))
      (d/checkpoint! h)
      (assert (= (mapv #(d/get h %) ks) (d/get-many h ks)))
      (when (:layout opts)
        ;; A new write lands after the batch captured its basis. Even a
        ;; different page must see the old value until the next batch.
        (let [rows ranges/rows loads (atom 0)]
          (with-redefs [ranges/rows
                        (fn [snap i]
                          (when (= 1 (swap! loads inc))
                            (d/commit! h [[:put "k1256" "new"] [:delete "k1002"]]))
                          (rows snap i))]
            (assert (= ["0" nil "1" "0" "128"]
                       (d/get-many h ["k1000" "k1001" "k1002" "k1000" "k1256"])))
            (assert (= 2 @loads)))
          (assert (= ["new" nil] (d/get-many h ["k1256" "k1002"])))))
      (d/commit! h [[:put "k1001" ""] [:delete "k1500"] [:put "z" (ec.data.bytes/pack [:u32 255])]])
      (assert (= (mapv #(d/get h %) ks) (d/get-many h ks)))
      (assert (= (vec (repeat 64 "0")) (d/get-many h (vec (repeat 64 "k1000")))))
      (assert (try (d/get-many h (vec (repeat 65 "k1000"))) false
                   (catch e (= :invalid-batch (:reason (ex-data e))))))
      (let [chunk (apply str (repeat 128 "x"))]
        (d/put! h "large" (apply str (repeat 128 chunk)))
        (assert (= 64 (count (d/get-many h (vec (repeat 64 "large"))))))
        (d/put! h "large" (str (d/get h "large") "y"))
        (assert (nil? (d/get-many h (vec (repeat 64 "large"))))))
      (finally (d/close h) (ec.io.files/rm-rf dir)))))
