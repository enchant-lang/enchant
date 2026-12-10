;; Stub for `clojure.test.generative` so upstream Clojure files containing both
;; unit `deftest`s and generative `defspec`s can load and run all unit tests.

(ns clojure.test.generative)

(defmacro defspec [_name & _body]
  nil)
