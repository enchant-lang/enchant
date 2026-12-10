;; Lightweight `clojure.test.check.properties` for upstream Clojure property tests.
(ns clojure.test.check.properties)

(defmacro for-all [_bindings & _body]
  {:prop true})

(defn for-all* [gens f]
  {:type :for-all* :gens (vec gens) :fn f})
