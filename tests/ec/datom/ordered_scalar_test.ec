(ns datom.ordered-scalar-test
  (:require [datom.codec :as codec]))

;; Fixed bytes from the pre-split encoder. Changing either format can
;; invalidate existing indexes or identities even if round trips work.
(defn octets [buf] (vec (ec.data.bytes/to-list buf)))
(defn both [v expected]
  (assert (= expected (octets (codec/encode-value v))))
  (assert (= expected (octets (codec/encode-identity-v1 v)))))

(both -9007199254740993 [48 60 191 255 255 255 255 255 255 0 0 255 255 255 248 223 255 255 255 255 255 254])
(both -9007199254740992 [48 60 191 255 255 255 255 255 255 1])
(both -1.5 [48 64 7 255 255 255 255 255 255 1])
(both 0 [48 128 0 0 0 0 0 0 0 1])
(both 0.0 [48 128 0 0 0 0 0 0 0 1])
(both 9007199254740992 [48 195 64 0 0 0 0 0 0 1])
(both 9007199254740993 [48 195 64 0 0 0 0 0 0 2 1 0 0 0 7 32 0 0 0 0 0 1])
(both "a\u0000é" [64 97 0 255 195 169 0])

;; The next exactly representable integer deliberately differs across formats.
(assert (= [48 195 64 0 0 0 0 0 1 1]
           (octets (codec/encode-value 9007199254740994))))
(assert (= [48 195 64 0 0 0 0 0 1 2 1 0 0 0 7 32 0 0 0 0 0 2]
           (octets (codec/encode-identity-v1 9007199254740994))))

;; Recursive calls must keep the selected format.
(let [xs (list 1 2)
      body [48 191 240 0 0 0 0 0 0 1 48 192 0 0 0 0 0 0 0 1 0]]
  (assert (= (into [112] body) (octets (codec/encode-identity-v1 xs))))
  (assert (= (into [113] body) (octets (codec/encode-value xs)))))
