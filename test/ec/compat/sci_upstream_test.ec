;; SCI (babashka/sci) upstream test suite routed through enchant-native eval
;; Runs unmodified upstream test files directly on enchant-native.
;; Any regression in a currently-passing deftest fails this test immediately.

(ns ec.compat.sci-upstream-test
  (:require [ec.compat.runner :as runner]))

(def ^:private specs
  [
   {:path "test/fixtures/clojure-compat/sci/multimethods_test.cljc"
    :ns "sci.multimethods-test"
    :xfail #{}}
   {:path "test/fixtures/clojure-compat/sci/hierarchies_test.cljc"
    :ns "sci.hierarchies-test"
    :xfail #{"derive-test" "descendants-test" "ancestors-test" "parents-test" "hierarchy-lookups-work-for-sci-defrecord" "hierarchy-lookups-work-for-sci-deftype" "hierarchy-lookups-work-transitively-for-sci-types"}}
   {:path "test/fixtures/clojure-compat/sci/clojure_destructure_test.cljc"
    :ns "sci.clojure-destructure-test"
    :xfail #{"clojure-destructure-test"}}
   {:path "test/fixtures/clojure-compat/sci/defrecords_and_deftype_test.cljc"
    :ns "sci.defrecords-and-deftype-test"
    :xfail #{"field-access-test" "constructor-test" "repr-test" "type-test" "to-string-test" "roundtrip-test" "deftype-test" "with-meta-preserves-type-test" "syntax-quote-test" "dissoc-test" "deftype-macroexpand-1-produces-deftype*-test" "ns-map-includes-types-test" "deftype-resolve-test" "constructor-metadata-test" "deftype-macroexpand-constructor-visible-test" "deftype*-uses-flat-methods-not-metadata-test" "syntax-quote-type-produces-dotted-form-test" "use-does-not-bring-constructor-test" "re-eval-deftype-test" "ifn-on-defrecord-test"}}
   {:path "test/fixtures/clojure-compat/sci/protocols_test.cljc"
    :ns "sci.protocols-test"
    :xfail #{"protocol-test" "docstring-test" "fn-docstring-test" "extends-test" "extend-via-metadata-test" "multi-arity-test" "satisfies-default" "order-test" "fallback-on-reified-object-test" "fallback-on-record" "sigs-test" "marker-protocol-test" "return-value-test" "instance-test" "issue-975-protocol-meta" "protocol-satisfies-nil-and-boolean-test"}}
  ])

(let [summary (runner/run-upstream-batch! specs)]
  (assert (>= (:passed summary) 24)
          (str "expected passing deftests, got: " (pr-str summary))))

:ok
