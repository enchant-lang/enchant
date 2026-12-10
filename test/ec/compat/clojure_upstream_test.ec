;; Full JVM Clojure (`clojure/clojure` test_clojure/) compatibility suite on enchant-native.
;; All 88 upstream files are vendored verbatim under test/fixtures/clojure-compat/clojure/
;; and classified in test/fixtures/clojure-compat/clojure/MANIFEST.edn.
;; This runner executes all currently loadable :portable and :mixed upstream suites;
;; any regression in a passing deftest fails immediately.

(ns ec.compat.clojure-upstream-test
  (:require [ec.compat.runner :as runner]))

(ec.sys/add-load-path "test/fixtures/clojure-compat/clojure")

(def ^:private specs
  [
   {:path "test/fixtures/clojure-compat/clojure/clojure_set.clj"
    :ns "clojure.test-clojure.clojure-set"
    :xfail #{"test-rename" "test-join" "test-map-invert"}}
   {:path "test/fixtures/clojure-compat/clojure/clojure_walk.clj"
    :ns "clojure.test-clojure.clojure-walk"
    :xfail #{"t-transform-keys" "walk" "retain-meta"}}
   {:path "test/fixtures/clojure-compat/clojure/control.clj"
    :ns "clojure.test-clojure.control"
    :xfail #{"test-do" "test-cond" "test-condp" "test-while" "test-case"}}
   {:path "test/fixtures/clojure-compat/clojure/data_structures.clj"
    :ns "clojure.test-clojure.data-structures"
    :xfail #{"test-equality" "test-count" "test-conj" "test-peek" "test-pop" "test-find" "test-contains?" "test-keys" "test-vals" "test-sorted-map-keys" "test-get" "test-req!" "test-map-entry?" "test-hash-set" "test-sorted-set" "test-sorted-set-by" "test-set" "test-disj" "test-queues" "test-duplicates" "test-assoc-some" "test-merge-deep" "test-merge-deep-with" "test-merge" "ordered-collection-equality-test" "set-equality-test" "map-equality-test" "ireduce-reduced" "test-seq-iter-match" "record-hashing" "singleton-map-in-destructure-context" "trailing-map-destructuring" "keys-bang" "syms-bang" "strs-bang" "missing-directive" "select-directive" "select-or" "all-directive" "excess" "req!-directive" "selector-test"}}
   {:path "test/fixtures/clojure-compat/clojure/evaluation.clj"
    :ns "clojure.test-clojure.evaluation"
    :xfail #{"Eval" "Literals" "SymbolResolution" "Metadata" "Collections"}}
   {:path "test/fixtures/clojure-compat/clojure/logic.clj"
    :ns "clojure.test-clojure.logic"
    :xfail #{"test-if" "test-not"}}
   {:path "test/fixtures/clojure-compat/clojure/multimethods.clj"
    :ns "clojure.test-clojure.multimethods"
    :xfail #{"cycles-are-forbidden" "derivation-world-bridges-to-java-inheritance" "global-hierarchy-test" "basic-multimethod-test" "isA-multimethod-test" "preferences-multimethod-test" "indirect-preferences-mulitmethod-test" "remove-all-methods-test" "methods-test" "get-method-test"}}
   {:path "test/fixtures/clojure-compat/clojure/other_functions.clj"
    :ns "clojure.test-clojure.other-functions"
    :xfail #{"test-fnil" "test-complement" "test-juxt" "test-every-pred" "test-some-fn" "test-max-min-key" "test-regex-matcher" "test-update-vals" "test-update-keys"}}
   {:path "test/fixtures/clojure-compat/clojure/special.clj"
    :ns "clojure.test-clojure.special"
    :xfail #{"multiple-keys-in-destructuring" "empty-list-with-:as-destructuring" "keywords-in-destructuring" "namespaced-keywords-in-destructuring" "namespaced-keys-in-destructuring" "namespaced-syms-in-destructuring" "namespaced-keys-syntax" "namespaced-syms-syntax" "binding-types-not-allowed" "keywords-not-allowed-in-let-bindings" "namespaced-syms-only-allowed-in-map-destructuring" "or-doesnt-create-bindings" "amp-not-allowed-as-let-or-loop*-binding-name" "resolve-keyword-ns-alias-in-destructuring" "quote-with-multiple-args"}}
   {:path "test/fixtures/clojure-compat/clojure/string.clj"
    :ns "clojure.test-clojure.string"
    :xfail #{"t-subs" "t-split" "t-reverse" "t-replace" "t-replace-first" "t-join" "nil-handling" "char-sequence-handling" "t-escape" "t-index-of" "t-last-index-of" "t-starts-with?" "t-ends-with?" "t-includes?"}}
   {:path "test/fixtures/clojure-compat/clojure/transients.clj"
    :ns "clojure.test-clojure.transients"
    :xfail #{"popping-off" "dissocing" "test-disj!" "empty-transient" "persistent-assoc-on-collision" "transient-mod-after-persistent" "transient-mod-ok-across-threads" "transient-lookups" "metadata-propagation-across-growing-transient-map"}}
   {:path "test/fixtures/clojure-compat/clojure/vectors.clj"
    :ns "clojure.test-clojure.vectors"
    :xfail #{"test-reversed-vec" "test-vecseq" "test-primitive-subvector-reduce" "test-large-primitive-vector-reduce" "test-vec-compare" "test-vec-associative" "test-vec-creation" "empty-vector-equality" "test-subvec" "test-vec" "test-reduce-kv-prim-vectors" "test-vector-eqv-to-non-counted-types" "test-empty-vector-spliterator" "test-spliterator-trySplit" "test-vector-parallel-stream"}}
   {:path "test/fixtures/clojure-compat/clojure/atoms.clj"
    :ns "clojure.test-clojure.atoms"
    :xfail #{"swap-vals-returns-old-value" "deref-swap-arities" "deref-reset-returns-old-value" "reset-on-deref-reset-equality" "atoms-are-suppliers"}}
   {:path "test/fixtures/clojure-compat/clojure/delays.clj"
    :ns "clojure.test-clojure.delays"
    :xfail #{"calls-once" "calls-once-in-parallel" "saves-exceptions" "saves-exceptions-in-parallel" "delays-are-suppliers"}}
   {:path "test/fixtures/clojure-compat/clojure/errors.clj"
    :ns "clojure.test-clojure.errors"
    :xfail #{"arity-exception" "compile-error-examples" "assert-arg-messages" "extract-ex-data" "Throwable->map-test" "ex-info-allows-nil-data" "ex-info-arities-construct-equivalent-exceptions"}}
   {:path "test/fixtures/clojure-compat/clojure/fn.clj"
    :ns "clojure.test-clojure.fn"
    :xfail #{"fn-error-checking"}}
   {:path "test/fixtures/clojure-compat/clojure/math.clj"
    :ns "clojure.test-clojure.math"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/clojure/numbers.clj"
    :ns "clojure.test-clojure.numbers"
    :xfail #{"test-nan-comparison" "test-add" "test-mod" "unchecked-negate-overflow" "unchecked-inc-overflow" "test-bit-flip" "clj-868" "BigInteger-conversions" "comparisons" "test-multiply-longs-at-edge" "test-unsigned-bit-shift-right" "test-multiply" "test-bit-shift-left" "test-bit-shift-right" "test-bit-test" "test-ratios" "unchecked-multiply-overflow" "unchecked-cast-num-prim" "unchecked-dec-overflow" "unchecked-cast-char" "test-subtract" "test-min-max" "test-expected-casts" "test-rem" "unchecked-add-overflow" "Coerced-BigDecimal" "test-abs" "test-prim-with-matching-hint" "test-nan-as-operand" "test-quot" "unchecked-subtract-overflow" "test-arbitrary-precision-subtract" "test-bit-clear" "test-array-types" "test-bit-set" "unchecked-cast-num-obj" "warn-on-boxed" "equality-tests"}}
   {:path "test/fixtures/clojure-compat/clojure/parse.clj"
    :ns "clojure.test-clojure.parse"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/clojure/printer.clj"
    :ns "clojure.test-clojure.printer"
    :xfail #{"print-length-empty-seq" "print-length-seq" "print-length-empty-vec" "print-length-vec" "print-level-seq" "print-level-length-coll" "print-dup-expected" "print-dup-readable" "print-var" "print-meta" "print-throwable" "print-ns-maps" "print-symbol-values"}}
   {:path "test/fixtures/clojure-compat/clojure/tap.clj"
    :ns "clojure.test-clojure.tap"
    :xfail #{"capture-tapped" "capture-tapped-threaded"}}
   {:path "test/fixtures/clojure-compat/clojure/test_fixtures.clj"
    :ns "clojure.test-clojure.test-fixtures"
    :xfail #{"can-use-once-fixtures" "can-use-each-fixtures" "use-fixtures-replaces" "can-run-a-single-test-with-fixtures" "a-var-lacking-test-meta-should-not-trigger-fixtures"}}
   {:path "test/fixtures/clojure-compat/clojure/try_catch.clj"
    :ns "clojure.test-clojure.try-catch"
    :xfail #{"catch-receives-checked-exception-from-eval" "catch-receives-checked-exception-from-reflective-call"}}
   {:path "test/fixtures/clojure-compat/clojure/vars.clj"
    :ns "clojure.test-clojure.vars"
    :xfail #{"test-binding" "test-with-local-vars" "test-with-precision" "test-settable-math-context" "test-with-redefs-fn" "test-with-redefs" "test-with-redefs-throw" "test-with-redefs-inside-binding" "test-vars-apply-lazily"}}
   {:path "test/fixtures/clojure-compat/clojure/volatiles.clj"
    :ns "clojure.test-clojure.volatiles"
    :xfail #{"volatile-basics" "volatile-vswap!"}}
  ])

(let [summary (runner/run-upstream-batch! specs)]
  (assert (>= (:passed summary) 117)
          (str "expected passing deftests, got: " (pr-str summary))))

:ok
