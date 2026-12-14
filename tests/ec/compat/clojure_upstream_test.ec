;; Full JVM Clojure (`clojure/clojure` test_clojure/) compatibility suite on enchant-native.
;; All 88 upstream files are vendored verbatim under tests/fixtures/clojure-compat/clojure/
;; and classified in tests/fixtures/clojure-compat/clojure/MANIFEST.edn.
;; This runner executes all currently loadable :portable and :mixed upstream suites;
;; any regression in a passing deftest fails immediately.

(ns ec.compat.clojure-upstream-test
  (:require [ec.system.internal.compat.runner :as runner]))

(ec.sys/add-load-path "tests/fixtures/clojure-compat/clojure")

(def ^:private specs
  [
   {:path "tests/fixtures/clojure-compat/clojure/clojure_set.clj"
    :ns "clojure.test-clojure.clojure-set"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/clojure_walk.clj"
    :ns "clojure.test-clojure.clojure-walk"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/clojure_zip.clj"
    :ns "clojure.test-clojure.clojure-zip"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/control.clj"
    :ns "clojure.test-clojure.control"
    :xfail #{"test-case"}}
   {:path "tests/fixtures/clojure-compat/clojure/data.clj"
    :ns "clojure.test-clojure.data"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/data_structures.clj"
    :ns "clojure.test-clojure.data-structures"
    :xfail #{"test-equality" "test-count" "test-conj" "test-contains?" "test-map-entry?" "test-set" "test-duplicates" "test-merge" "ordered-collection-equality-test" "set-equality-test" "map-equality-test" "ireduce-reduced" "test-seq-iter-match"}}
   {:path "tests/fixtures/clojure-compat/clojure/evaluation.clj"
    :ns "clojure.test-clojure.evaluation"
    :xfail #{"Eval" "Literals" "SymbolResolution" "Metadata" "Collections"}}
   {:path "tests/fixtures/clojure-compat/clojure/logic.clj"
    :ns "clojure.test-clojure.logic"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/macros.clj"
    :ns "clojure.test-clojure.macros"
    :xfail #{"->>metadata-test" "->>test" "->metadata-test" "->test" "macro-invocation-metadata"}}
   {:path "tests/fixtures/clojure-compat/clojure/multimethods.clj"
    :ns "clojure.test-clojure.multimethods"
    :xfail #{"derivation-world-bridges-to-java-inheritance" "isA-multimethod-test"}}
   {:path "tests/fixtures/clojure-compat/clojure/other_functions.clj"
    :ns "clojure.test-clojure.other-functions"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/sequences.clj"
    :ns "clojure.test-clojure.sequences"
    :xfail #{"test-sort-retains-meta" "test-iterate" "test-distinct" "test-first" "test-cons" "test-nthnext+rest-on-pos" "test-ArrayIter" "test-into-IReduceInit" "test-longrange-corners" "test-cycle" "test-reduce-from-chunked-into-unchunked" "test-shuffle-invariants" "test-iteration" "test-iteration-opts" "test-reduce-on-coll-seqs" "test-flatten-present" "test-seq" "test-range" "test-reduce" "test-partition-by" "test-nth" "range-meta" "test-seqs-implements-iobj" "test-lazy-seq" "test-frequencies" "test-next" "test-rand-nth-invariants" "test-last" "test-nthnext+rest-on-0" "test-nthnext"}
    :skip #{"reduce-with-varying-impls"}}
   {:path "tests/fixtures/clojure-compat/clojure/special.clj"
    :ns "clojure.test-clojure.special"
    :xfail #{"empty-list-with-:as-destructuring" "binding-types-not-allowed" "keywords-not-allowed-in-let-bindings" "namespaced-syms-only-allowed-in-map-destructuring" "or-doesnt-create-bindings" "amp-not-allowed-as-let-or-loop*-binding-name" "quote-with-multiple-args"}}
   {:path "tests/fixtures/clojure-compat/clojure/string.clj"
    :ns "clojure.test-clojure.string"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/transients.clj"
    :ns "clojure.test-clojure.transients"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/vectors.clj"
    :ns "clojure.test-clojure.vectors"
    :xfail #{"test-reversed-vec" "test-vecseq" "test-vec-compare" "test-vec-associative" "test-vec-creation" "empty-vector-equality" "test-vec" "test-reduce-kv-prim-vectors" "test-vector-eqv-to-non-counted-types" "test-empty-vector-spliterator" "test-spliterator-trySplit" "test-vector-parallel-stream"}}
   {:path "tests/fixtures/clojure-compat/clojure/atoms.clj"
    :ns "clojure.test-clojure.atoms"
    :xfail #{"atoms-are-suppliers"}}
   {:path "tests/fixtures/clojure-compat/clojure/delays.clj"
    :ns "clojure.test-clojure.delays"
    :xfail #{"calls-once-in-parallel" "saves-exceptions-in-parallel" "delays-are-suppliers"}}
   {:path "tests/fixtures/clojure-compat/clojure/edn.clj"
    :ns "clojure.test-clojure.edn"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/errors.clj"
    :ns "clojure.test-clojure.errors"
    :xfail #{"arity-exception" "compile-error-examples" "assert-arg-messages"}}
   {:path "tests/fixtures/clojure-compat/clojure/fn.clj"
    :ns "clojure.test-clojure.fn"
    :xfail #{"fn-error-checking"}}
   {:path "tests/fixtures/clojure-compat/clojure/for.clj"
    :ns "clojure.test-clojure.for"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/math.clj"
    :ns "clojure.test-clojure.math"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/metadata.clj"
    :ns "clojure.test-clojure.metadata"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/numbers.clj"
    :ns "clojure.test-clojure.numbers"
    :xfail #{"test-nan-comparison" "test-add" "test-mod" "unchecked-negate-overflow" "unchecked-inc-overflow" "test-bit-flip" "clj-868" "BigInteger-conversions" "comparisons" "test-multiply-longs-at-edge" "test-unsigned-bit-shift-right" "test-multiply" "test-bit-shift-left" "test-bit-shift-right" "test-bit-test" "test-ratios" "unchecked-multiply-overflow" "unchecked-cast-num-prim" "unchecked-dec-overflow" "unchecked-cast-char" "test-subtract" "test-min-max" "test-expected-casts" "test-rem" "unchecked-add-overflow" "Coerced-BigDecimal" "test-abs" "test-prim-with-matching-hint" "test-nan-as-operand" "test-quot" "unchecked-subtract-overflow" "test-arbitrary-precision-subtract" "test-bit-clear" "test-array-types" "test-bit-set" "unchecked-cast-num-obj" "warn-on-boxed" "equality-tests"}}
   {:path "tests/fixtures/clojure-compat/clojure/parse.clj"
    :ns "clojure.test-clojure.parse"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/printer.clj"
    :ns "clojure.test-clojure.printer"
    :xfail #{"print-ns-maps"}}
   {:path "tests/fixtures/clojure-compat/clojure/reader.cljc"
    :ns "clojure.test-clojure.reader"
    :xfail #{"Strings" "Numbers" "t-Characters" "reading-keywords" "t-line-column-numbers" "set-line-number" "t-Anonymous-function-literal" "division" "Instants" "UUID" "preserve-read-cond-test" "reader-conditionals" "eof-option" "namespaced-maps" "namespaced-map-errors" "invalid-symbol-value" "test-read+string" "t-Explicit-line-column-numbers"}}
   {:path "tests/fixtures/clojure-compat/clojure/reducers.clj"
    :ns "clojure.test-clojure.reducers"
    :xfail #{}
    :skip #{"test-closed-over-clearing"}}
   {:path "tests/fixtures/clojure-compat/clojure/tap.clj"
    :ns "clojure.test-clojure.tap"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/test_fixtures.clj"
    :ns "clojure.test-clojure.test-fixtures"
    :xfail #{}}
   {:path "tests/fixtures/clojure-compat/clojure/transducers.clj"
    :ns "clojure.test-clojure.transducers"
    :xfail #{"test-dedupe"}}
   {:path "tests/fixtures/clojure-compat/clojure/try_catch.clj"
    :ns "clojure.test-clojure.try-catch"
    :xfail #{"catch-receives-checked-exception-from-eval" "catch-receives-checked-exception-from-reflective-call"}}
   {:path "tests/fixtures/clojure-compat/clojure/vars.clj"
    :ns "clojure.test-clojure.vars"
    :xfail #{"test-settable-math-context" "test-with-redefs-fn" "test-with-redefs"}}
   {:path "tests/fixtures/clojure-compat/clojure/volatiles.clj"
    :ns "clojure.test-clojure.volatiles"
    :xfail #{}}
  ])

(let [summary (runner/run-upstream-batch! specs)]
  (assert (>= (:passed summary) 363)
          (str "expected passing deftests, got: " (pr-str summary))))

:ok
