(ns runtime.unsigned-bit-shift-right-test
  "Regression test for Clojure standard `unsigned-bit-shift-right` in native Enchant.")

(assert (= 16 (unsigned-bit-shift-right 256 4)))
(assert (= 15 (unsigned-bit-shift-right -1 60)))
(assert (= 1  (unsigned-bit-shift-right -1 63)))
(assert (= 0  (unsigned-bit-shift-right 0 13)))
(assert (= 15 (apply unsigned-bit-shift-right [-1 60])))
:ok
