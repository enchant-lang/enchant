(ns ^:native ec.data.bytes
  "Encode, decode and inspect binary values.")

(defn encoded-size [x] (ec.str/byte-size (ec.data.bytes/term-encode x)))
