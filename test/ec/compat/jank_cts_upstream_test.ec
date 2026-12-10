;; jank (jank-lang/clojure-test-suite) upstream .cljc test suite on enchant-native
;; Runs unmodified upstream test files directly on enchant-native.
;; Any regression in a currently-passing deftest fails this test immediately.

(ns ec.compat.jank-cts-upstream-test
  (:require [ec.compat.runner :as runner]))

(def ^:private specs
  [
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/abs.cljc"
    :ns "clojure.core-test.abs"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/boolean_qmark.cljc"
    :ns "clojure.core-test.boolean-qmark"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/comp.cljc"
    :ns "clojure.core-test.comp"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/even_qmark.cljc"
    :ns "clojure.core-test.even-qmark"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/get_in.cljc"
    :ns "clojure.core-test.get-in"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/juxt.cljc"
    :ns "clojure.core-test.juxt"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/list.cljc"
    :ns "clojure.core-test.list"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/max.cljc"
    :ns "clojure.core-test.max"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/min.cljc"
    :ns "clojure.core-test.min"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/nil_qmark.cljc"
    :ns "clojure.core-test.nil-qmark"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/not.cljc"
    :ns "clojure.core-test.not"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/odd_qmark.cljc"
    :ns "clojure.core-test.odd-qmark"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/pos_qmark.cljc"
    :ns "clojure.core-test.pos-qmark"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/some_qmark.cljc"
    :ns "clojure.core-test.some-qmark"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/vector.cljc"
    :ns "clojure.core-test.vector"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/zero_qmark.cljc"
    :ns "clojure.core-test.zero-qmark"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/assoc.cljc"
    :ns "clojure.core-test.assoc"
    :xfail #{"test-assoc"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/assoc_in.cljc"
    :ns "clojure.core-test.assoc-in"
    :xfail #{"test-assoc-in"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/atom.cljc"
    :ns "clojure.core-test.atom"
    :xfail #{"test-atom"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/conj.cljc"
    :ns "clojure.core-test.conj"
    :xfail #{"test-conj"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/cons.cljc"
    :ns "clojure.core-test.cons"
    :xfail #{"test-cons"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/count.cljc"
    :ns "clojure.core-test.count"
    :xfail #{"test-count"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/dissoc.cljc"
    :ns "clojure.core-test.dissoc"
    :xfail #{"test-dissoc"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/distinct.cljc"
    :ns "clojure.core-test.distinct"
    :xfail #{"test-distinct"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/drop.cljc"
    :ns "clojure.core-test.drop"
    :xfail #{"test-drop"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/empty_qmark.cljc"
    :ns "clojure.core-test.empty-qmark"
    :xfail #{"test-empty?"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/first.cljc"
    :ns "clojure.core-test.first"
    :xfail #{"test-first"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/get.cljc"
    :ns "clojure.core-test.get"
    :xfail #{"test-get"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/group_by.cljc"
    :ns "clojure.core-test.group-by"
    :xfail #{"test-group-by"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/into.cljc"
    :ns "clojure.core-test.into"
    :xfail #{"test-into"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/keys.cljc"
    :ns "clojure.core-test.keys"
    :xfail #{"test-keys"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/merge.cljc"
    :ns "clojure.core-test.merge"
    :xfail #{"test-merge"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/next.cljc"
    :ns "clojure.core-test.next"
    :xfail #{"test-next"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/partition.cljc"
    :ns "clojure.core-test.partition"
    :xfail #{"test-partition"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/range.cljc"
    :ns "clojure.core-test.range"
    :xfail #{"test-range"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/reduce.cljc"
    :ns "clojure.core-test.reduce"
    :xfail #{"test-reduce"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/rest.cljc"
    :ns "clojure.core-test.rest"
    :xfail #{"test-rest"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/reverse.cljc"
    :ns "clojure.core-test.reverse"
    :xfail #{"test-reverse"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/second.cljc"
    :ns "clojure.core-test.second"
    :xfail #{"test-second"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/set.cljc"
    :ns "clojure.core-test.set"
    :xfail #{"test-set"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/sort.cljc"
    :ns "clojure.core-test.sort"
    :xfail #{"test-sort"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/sort_by.cljc"
    :ns "clojure.core-test.sort-by"
    :xfail #{"test-sort-by"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/take.cljc"
    :ns "clojure.core-test.take"
    :xfail #{"test-take"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/vals.cljc"
    :ns "clojure.core-test.vals"
    :xfail #{"test-vals"}}
   {:path "test/fixtures/clojure-compat/jank-cts/clojure/core_test/vec.cljc"
    :ns "clojure.core-test.vec"
    :xfail #{"test-vec"}}
  ])

(let [summary (runner/run-upstream-batch! specs)]
  (assert (>= (:passed summary) 16)
          (str "expected passing deftests, got: " (pr-str summary))))

:ok
