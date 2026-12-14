;; ClojureScript (clojure/clojurescript) upstream test suite on enchant-native
;; Runs unmodified upstream test files directly on enchant-native.
;; Any regression in a currently-passing deftest fails this test immediately.

;; Allow ClojureScript `#js` tagged literals in JS-specific xfailed tests to read cleanly.
(ns ec.core)
(def *data-readers* (assoc *data-readers* 'js identity))

(ns ec.compat.clojurescript-upstream-test
  (:require [ec.system.internal.compat.runner :as runner]))

(def ^:private specs
  [
   {:path "tests/fixtures/clojure-compat/clojurescript/apply_test.cljs"
    :ns "cljs.apply-test"
    :xfail #{"js-fns-test" "data-structures-test" "meta-fn-test" "single-arity-variadic-test" "multi-arity-variadic-test"}}
   {:path "tests/fixtures/clojure-compat/clojurescript/hash_map_test.cljs"
    :ns "cljs.hash-map-test"
    :xfail #{"test-cljs-1765" "test-array-map-with-duplicate-keys" "test-cljs-1888"}}
   {:path "tests/fixtures/clojure-compat/clojurescript/hash_set_test.cljs"
    :ns "cljs.hash-set-test"
    :xfail #{"test-hash-set-with-duplicate-keys"}}
   {:path "tests/fixtures/clojure-compat/clojurescript/letfn_test.cljs"
    :ns "cljs.letfn-test"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojurescript/other_functions_test.cljs"
    :ns "cljs.other-functions-test"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojurescript/recur_test.cljs"
    :ns "cljs.recur-test"
    :xfail #{"cljs-2085-test"}}
  ])

(let [summary (runner/run-upstream-batch! specs)]
  (assert (>= (:passed summary) 21)
          (str "expected passing deftests, got: " (pr-str summary))))

:ok
