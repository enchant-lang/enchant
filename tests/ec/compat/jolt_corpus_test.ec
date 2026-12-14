;; Jolt (jolt-lang/jolt) JVM-certified `:common` behavioral corpus on enchant-native.
;; Runs unmodified `:common` rows from tests/fixtures/clojure-compat/jolt/corpus_common.edn.
;; Any regression in a required passing row fails immediately.

(ns ec.compat.jolt-corpus-test
  (:require [ec.system.internal.compat.runner :as runner]))

(def ^:private suite-specs
  [
   {:suite "assoc / bounds"
    :required ["assoc past a vector end throws IndexOutOfBoundsException"]}
   {:suite "charsets / named encodings"
    :required ["an unknown charset is an UnsupportedEncodingException, not silent UTF-8"]}
   {:suite "chunked-seq / over a vector"
    :required ["chunked-seq? false for a list seq"]}
   {:suite "clojure.core / leaf batch (complement fnil munge etc.)"
    :required ["complement true" "complement false" "complement multi" "fnil patches nil" "fnil passes non-nil" "fnil two defaults" "fnil in update" "bigdec"]}
   {:suite "clojure.core / leaf batch 3"
    :required ["empty vector" "empty map" "empty set" "empty nil" "empty string" "assoc-in" "assoc-in deep" "assoc-in keeps siblings" "assoc-in vector idx" "assoc-in nested vec" "update-in" "update-in extra args" "update-in fnil" "update-in single key" "empty sorted keeps cmp" "interpose xform" "take-nth xform" "take-nth into"]}
   {:suite "clojure.core / range"
    :required ["(range 0) is the empty seq ()" "(range 5 5) is the empty seq ()" "empty range is not nil" "empty range count"]}
   {:suite "clojure.set"
    :required ["intersection" "difference" "subset? true" "superset? true" "join" "rename-keys" "map-invert"]}
   {:suite "clojure.set / variadic"
    :required ["intersection of 3 sets"]}
   {:suite "clojure.string"
    :required ["join" "join no sep" "split-lines" "upper-case" "lower-case" "capitalize" "trim" "triml" "blank? true" "blank? false" "includes?" "starts-with?" "ends-with?" "replace" "replace with an empty match inserts at every position" "replace empty match on empty input inserts once" "index-of" "split" "index-of with a char needle" "index-of char needle miss is nil" "reverse"]}
   {:suite "clojure.string / trim-newline"
    :required ["trailing newline" "trailing \\r\\n" "no trailing" "only newlines" "interior kept"]}
   {:suite "clojure.string / unicode case"
    :required ["cyrillic round-trips" "accented latin round-trips"]}
   {:suite "clojure.walk / lists + seqs"
    :required ["postwalk-replace in a vector" "keywordize-keys still works"]}
   {:suite "clojure.walk / map entries"
    :required ["postwalk hands outer each entry as a map entry" "a walk over the vectors in a map's values leaves its entries alone" "prewalk sees each entry as a map entry" "walk rebuilds an entry as an entry" "an entry replaced by a pair goes into the map"]}
   {:suite "clojure.walk / records keep their type"
    :required ["postwalk still walks record fields" "postwalk preserves record type" "instance? survives a walk" "a record nested in a map keeps its type" "prewalk preserves record type"]}
   {:suite "compare / identity"
    :required ["NaN and the ordinary orderings are unchanged"]}
   {:suite "compile-eval / quoted require not scanned"
    :required ["quoted require does not leak aliases"]}
   {:suite "compile-eval / require scope"
    :required ["a require inside a fn body aliases nothing until it runs"]}
   {:suite "conformance / CRITICAL: vec / into over lazy + maps"
    :required ["vec of map-result" "vec of range" "into vec" "into vec from lazy" "into map pairs" "into map onto map"]}
   {:suite "conformance / HIGH: destructuring"
    :required ["destr nested seq" "destr map :keys" "destr map :or" "destr nested map" "destr fn-param map" "destr let map key" "destr map :strs"]}
   {:suite "conformance / HIGH: str semantics"
    :required ["str concat nil" "str keyword" "str symbol" "str mixed" "str seq"]}
   {:suite "conformance / HIGH: update / assoc-in on map literals"
    :required ["update extra args" "get-in"]}
   {:suite "conformance / Option A: lazy transformers return seqs, not vectors"
    :required ["map vec is seq" "map vec not vector" "filter vec is seq" "take vec is seq" "map over set" "next empty lazy" "drop vec is seq" "distinct vec is seq" "map-indexed is seq" "nth lazy false elem" "nth lazy past false"]}
   {:suite "conformance / atoms (full support)"
    :required ["swap! args" "reset! ret" "atom map swap" "add-watch" "atom validator"]}
   {:suite "conformance / defn self-call"
    :required ["self-call with no redefinition still recurses" "a local shadowing the defn's name is called, not the var" "a wrong-arity self-call raises ArityException" "an older instance of a re-evaluated defn calls the var's current fn"]}
   {:suite "conformance / migratus enablement: def/defmacro/defmulti forms, assoc, try, ns"
    :required ["def 3-arg docstring" "def docstring value type" "def ^{:map} name" "defn ^{:map} name" "defmacro arity-clause" "defmacro doc + arity" "defmulti docstring" "try multi-body last" "try finally on ok+catch" "cross-ns methods visible"]}
   {:suite "conformance / regex"
    :required ["re-find" "re-matches" "hex escapes match their characters"]}
   {:suite "conformance / regex (capturing groups, backtracking, flags, lookahead)"
    :required ["str/replace regex" "re-matches no" "re-seq" "re-find groups" "re-find no-groups" "re-matches groups" "greedy backtrack" "greedy thru group" "lazy quantifier" "flag case-insens" "lookahead" "neg-lookahead" "word-boundary" "word-boundary no" "alternation" "str/replace $1" "str/replace regex (2)"]}
   {:suite "conformance / strings (clojure.string)"
    :required ["str/trim" "str/replace" "subs" "str/split regex" "str/split ws"]}
   {:suite "conformance / throwable-record"
    :required ["(:k ex-info) is nil (not a map)" "get returns default" "= self is true"]}
   {:suite "conformance / transducers"
    :required ["transduce map" "transduce comp" "transduce conj" "into comp xform" "into take xform" "transduce no-init" "transduce drop" "transduce remove" "transduce take-while" "transduce map-indexed" "partition-all xform" "partition-all xform comp" "partition-by xform" "partition-by xform reduced" "cat stops once the downstream take is done" "cat hands a long inner coll's reduced back once" "cat walks its inner coll only as far as reduced" "mapcat walks each inner coll only as far as reduced"]}
   {:suite "conformance / try / catch"
    :required ["try catch" "ex-data" "ex-message"]}
   {:suite "control / conditional-binding scope"
    :required ["if-let else sees outer" "if-let then binds" "if-some else sees outer" "if-some binds false" "when-let else via or" "when-let multi-form body" "if-let in fn param" "when-some binds zero" "if-let evals test once"]}
   {:suite "control / conditionals"
    :required ["if true" "if false" "if nil is false" "if no else" "when true" "when false" "when-not" "cond" "cond :else" "cond no match" "case" "case default" "case symbol const" "case vector const" "case map const" "case list const" "case keyword" "a large case evaluates its expression once and an arm may recur" "a large case over integers past the long range"]}
   {:suite "control / iteration"
    :required ["dotimes side-effect" "doseq side-effect" "doseq nested" "doseq :when" "doseq :while" "doseq :let" "doseq returns nil" "while"]}
   {:suite "control / let & loop"
    :required ["let" "let sequential" "let shadowing" "letfn mutual" "loop/recur" "when-let" "when-let nil" "if-let" "if-let else" "if-some zero" "when-some nil"]}
   {:suite "control / logic"
    :required ["and all true" "and short circuits" "and empty" "or first truthy" "or all false" "or empty" "not"]}
   {:suite "control / loop lowering"
    :required ["closure captures per-iter binding" "fib via loop" "recur args no clobber" "nested loops" "loop sequential init" "recur through let" "fn-arity recur intact"]}
   {:suite "defn / attr-map"
    :required ["a map body in a single-arity defn is a body, not an attr-map" "metadata on an arity's param vector does not break the arity"]}
   {:suite "destructure / associative"
    :required ["keys" ":as map" ":or default" ":or present" "explicit binding" "nested map" "keys + as" "map in vector"]}
   {:suite "destructure / fn params & loop"
    :required ["fn vector param" "fn map param" "fn :or param" "fn multi-arity destr" "loop vector binding" "loop map binding" "loop init sees destr"]}
   {:suite "destructure / for :let"
    :required ["a for/doseq :let binding may itself destructure"]}
   {:suite "distinct / any seqable"
    :required ["the head of a distinct set is an element, not nil" "distinct over a set keeps every element" "distinct over a map yields its entries" "a sorted set with an =-inconsistent comparator still dedups" "a default sorted set is unaffected"]}
   {:suite "equality / base scalars of different kinds"
    :required ["nil vs number" "number vs nil" "nil vs false" "nil vs nil" "keyword vs symbol" "symbol vs keyword" "keyword vs string" "string vs symbol" "long vs bigint" "ratio vs double" "boolean vs keyword" "false vs zero" "char vs string" "string vs long" "not= across kinds" "case: keyword clauses fed a symbol take the default" "case: keyword clauses fed a string take the default" "case: a nil clause matches nil" "case: an int clause fed a keyword takes the default" "some with a set of keywords over mixed values" "long vs double" "variadic = stops at the first cross-kind miss"]}
   {:suite "equality / case by identity"
    :required ["keyword clause hit" "nil clause hit" "boolean clauses" "a keyword-valued case fed a string of the same name" "symbol clause still compares by value" "string clause still compares by value"]}
   {:suite "exceptions / ex-info"
    :required ["ex-message" "ex-data" "ex-data via catch" "propagates to outer" "catch binds thrown value" "rethrow preserves ex" "ex-data on non-ex" "ex-message of string" "ex-cause on non-ex"]}
  ])

(let [summary (runner/run-jolt-corpus! "tests/fixtures/clojure-compat/jolt/corpus_common.edn" suite-specs)]
  (assert (>= (:passed summary) 304)
          (str "expected Jolt corpus passes, got: " (pr-str summary))))

:ok
