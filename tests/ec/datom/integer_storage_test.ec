(ns ec.datom.integer-storage-test
  (:require [datom.codec :as key] [datom.codec.value :as slot]
            [datom.offline.layout :as layout] [datom.store :as store]
            [datom.store.durable :as disk] [datom.store.ec :as legacy]))

(defn bytes [xs] (ec.data.bytes/from-iolist (to-list xs)))

;; Independent little-endian two's complement and ETF magnitude fixtures.
(doseq [[v expected] [[-1 [1 255 255 255 255 255 255 255 255]]
                      [-9223372036854775808 [1 0 0 0 0 0 0 0 128]]
                      [9223372036854775807 [1 255 255 255 255 255 255 255 127]]
                      [9223372036854775808 [255 131 110 8 0 0 0 0 0 0 0 0 128]]
                      [-9223372036854775809 [255 131 110 8 1 1 0 0 0 0 0 0 128]]]]
  (assert (= (bytes expected) (slot/encode-slot v)))
  (assert (= v (layout/checked-slot (bytes expected)))))

(def wide 340282366920938463463374607431768211457)
(def huge (reduce (fn [n _] (* 256 n)) 1 (range 255)))
(let [wire (bytes (concat [131 111 0 0 1 0 1] (repeat 255 0) [1]))]
  (assert (= wire (ec.data.bytes/term-encode (- 0 huge))))
  (assert (= (- 0 huge) (layout/checked-slot wire))))
(doseq [bad [[131 110 1 2 1] [131 111 255 255 255 255 0] [131 110 8 0 1]]]
  (assert (try (layout/checked-slot (bytes bad)) false (catch _ true))))
(doseq [endian [:little :big] n [0 255 256 18446744073709551615 wide huge]]
  (assert (= n (binary/decode_unsigned (binary/encode_unsigned n endian) endian))))

(def ordered [(- 0 wide) -340282366920938463463374607431768211456
              -9223372036854775809 -9223372036854775808 -9223372036854775807
              -1 0 1 9007199254740992 9007199254740993
              9223372036854775807 9223372036854775808 9223372036854775809
              340282366920938463463374607431768211456 wide])
(doseq [[x y] (partition 2 1 ordered)]
  (assert (neg? (ec.data.bytes/compare (key/encode-value x) (key/encode-value y)))))
(assert (= (key/encode-value 9223372036854775808) (key/encode-value 9223372036854775808.0)))

(doseq [[open checkpoint close] [[legacy/open legacy/checkpoint! legacy/close!]
                                 [disk/open disk/checkpoint! disk/close!]
                                 [#(disk/open % {:layout :paged-ranges}) disk/checkpoint! disk/close!]
                                 [#(disk/open % {:layout :ranges}) disk/checkpoint! disk/close!]]]
  (let [p (str (ec.sys/tmp-dir) "/integers-" (ec.sys/pid) "-" (ec.sys/unique-id))
        entries (mapv (fn [n] [(key/encode-value n) [42 :tests/n n 1000001 true]]) ordered)
        rows (conj entries [(bytes [0 99]) {:nested [wide (- 0 huge)]}])]
    (try
      (let [st (open p)]
        (try (store/put-all st rows) (finally (close st))))
      (doseq [save [true false]]
        (let [st (open p)]
          (try
            (doseq [[k v] rows] (assert (= v (store/-get st k))))
            (when save (checkpoint st))
            (finally (close st)))))
      (finally (ec.io.files/rm-rf p) (ec.io.files/rm-rf (str p ".blobs"))))))
