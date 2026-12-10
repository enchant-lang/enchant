;; SCI (babashka/sci) upstream test suite routed through enchant-native eval
;; Runs unmodified upstream test files directly on enchant-native.
;; Any regression in a currently-passing deftest fails this test immediately.

(ns ec.compat.sci-upstream-test
  (:require [ec.compat.runner :as runner]))

(def ^:private specs
  [
   {:path "test/fixtures/clojure-compat/sci/multimethods_test.cljc"
    :ns "sci.multimethods-test"
    :xfail #{"remove-method-test" "prefer-method-test"}}
   {:path "test/fixtures/clojure-compat/sci/hierarchies_test.cljc"
    :ns "sci.hierarchies-test"
    :xfail #{"derive-test" "descendants-test" "ancestors-test" "parents-test" "hierarchy-lookups-work-for-sci-defrecord" "hierarchy-lookups-work-for-sci-deftype" "hierarchy-lookups-work-transitively-for-sci-types"}}
   {:path "test/fixtures/clojure-compat/sci/clojure_destructure_test.cljc"
    :ns "sci.clojure-destructure-test"
    :xfail #{"clojure-destructure-test"}}
   {:path "test/fixtures/clojure-compat/sci/defrecords_and_deftype_test.cljc"
    :ns "sci.defrecords-and-deftype-test"
    :xfail #{"protocol-test" "destructuring-protocol-fn-test" "shadow-record-field-protocol-fn-test" "extends?-test" "multiple-functions-test" "instance-test" "record?-test" "import-test" "field-access-test" "constructor-test" "repr-test" "type-test" "derive-test" "to-string-test" "roundtrip-test" "deftype-test" "with-meta-preserves-type-test" "syntax-quote-test" "map-constructor-nil-test" "dissoc-test" "deftype-macro-expanding-to-deftype-test" "deftype-via-defcache-like-macro-test" "deftype-macroexpand-1-produces-deftype*-test" "ns-map-includes-types-test" "deftype-resolve-test" "constructor-metadata-test" "deftype-macroexpand-constructor-visible-test" "deftype*-uses-flat-methods-not-metadata-test" "syntax-quote-type-produces-dotted-form-test" "use-does-not-bring-constructor-test" "re-eval-deftype-test" "constructor-self-reference-test" "ns-with-special-chars-test" "ifn-on-defrecord-test"}}
  ])

(let [summary (runner/run-upstream-batch! specs)]
  (assert (>= (:passed summary) 6)
          (str "expected passing deftests, got: " (pr-str summary))))

:ok
