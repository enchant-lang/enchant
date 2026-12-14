; java/manifest.bl — the CLOSED map from Java's names to beam-lisp's own.
;
; Unmodified Clojure libraries reach the JVM through four doors: `(.method
; obj args)`, `Class/static`, `(Class. args)` and `catch Class`. beam-lisp has
; no JVM, so each door leads HERE, and here is a table — not a runtime, not a
; reflection tier. Every row projects a Java name onto a beam-lisp value or
; function that already exists on its own terms: `java.util.Date` IS an
; integer of epoch milliseconds (the same value datom's `:db.type/instant`
; holds), `BigDecimal` IS `decimal/Decimal`, `RoundingMode/HALF_EVEN` IS the
; keyword `:half-even` — folded in at compile time, so compiled code carries
; no trace of the JVM spelling.
;
; Closed on purpose. A method, static or class that is not in this table is a
; COMPILE-TIME error naming what was asked and listing what exists — never a
; runtime "undefined". Adding a row means adding the beam-lisp fn it maps to
; and a differential test against the JVM (tests/bl/java_oracle_port_test.bl);
; there is no row without an oracle. What the table covers is what an
; accounting kernel's `:clj` lane actually calls (measured over the 73 source
; files of replikativ/kontor): decimals, dates as instants, strings, uuids,
; a hash, base64, an atomic counter, and the statics/constants beside them.
;
; Instance methods are keyed by METHOD NAME, because Clojure call sites carry
; no receiver type; where two classes share a name (`compareTo` on a decimal
; and on a date-integer, `add` on a decimal and on a mutable collection we do
; not model) the target is a fn that dispatches on the receiver's own type —
; beam-lisp's protocols and multi-clause fns, one `type_of` away.

(ns java.manifest
  (:require [decimal :as d]
            [clojure.string :as str]))

;; ── helpers the rows point at ─────────────────────────────────────────────

(defn- date-now [] (ec.core.time/system-time :millisecond))

(defn- compare-to
  "`.compareTo` on the two receivers kontor has: a decimal (numeric, scale-
   insensitive) or a date-integer. Both are `compare` in this language."
  [a b]
  (compare a b))

(defn- equals
  "`.equals` as the JVM answers it. On a decimal receiver or argument that is
   BigDecimal.equals: coefficient AND scale (`(.equals 1.0M 1.00M)` is false),
   and never equal to a non-decimal. Generic `=` is exact-value equality
   (`(= 1.0M 1.00M)` is true), which is `.compareTo` = 0, not `.equals`.
   Every other receiver modelled (string, date-integer) is `=`."
  [a b]
  (if (or (d/decimal? a) (d/decimal? b))
    (d/same-representation? a b)
    (= a b)))

(defn- to-long
  "`.longValue`/`.intValue`/`.toBigInteger`: a decimal truncates toward zero;
   an integer (BigInteger, Long) is itself."
  [x]
  (if (d/decimal? x) (d/->long x) x))

(defn- to-double
  [x]
  (if (d/decimal? x) (d/->double x) (* 1.0 x)))

(defn- to-string
  "`.toString` on every receiver modelled: a decimal prints plain, a string or
   uuid is itself, anything else is `str`."
  [x]
  (if (d/decimal? x) (d/plain-str x) (str x)))

(defn- sha256-bytes
  "`(.digest (MessageDigest/getInstance \"SHA-256\") bytes)` collapses: the
   receiver is elided (see the `digest` row) and the algorithm must be SHA-256."
  ([bytes] (crypto/hash :sha256 bytes))
  ([_digest bytes] (crypto/hash :sha256 bytes)))

(defn- message-digest
  "`MessageDigest/getInstance` — the only algorithm modelled is SHA-256; any
   other name is refused where it is asked for."
  [algo]
  (if (= algo "SHA-256")
    :sha256
    (throw (ex-info (str "java.security.MessageDigest: only SHA-256 is modelled, got " algo)
                    {:type :java/unsupported :algorithm algo}))))

(defn- base64-url-encode [_encoder bytes] (base64/encode bytes (list (ec.core.collections.tuple/from-list (list :mode :urlsafe)) (ec.core.collections.tuple/from-list (list :padding false)))))

(defn- uuid-from-string
  "`UUID/fromString` — canonical 8-4-4-4-12 lowercase text, validated."
  [s]
  (let [t (str/lower-case (str s))]
    (if (Regex/match? (Regex/compile! "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$") t)
      t
      (throw (ex-info (str "not a UUID: " s) {:type :java/illegal-argument :value s})))))

(defn- get-bytes
  "`.getBytes` — a beam-lisp string IS its UTF-8 bytes; the charset argument
   is accepted and ignored (only UTF-8 is modelled)."
  ([s] s)
  ([s _charset] s))

(defn- long-max-value [] 9223372036854775807)

;; ── the table ─────────────────────────────────────────────────────────────
;;
;; :classes    qualified name → {:methods {name target} :statics {name target}
;;                               :ctor target}
;;   a target is [:fn namespace name], or a LITERAL folded in as a constant.
;; :exceptions class → :any (untyped catch) | a beam-lisp struct module atom
;;                     | [:ex-info type] (an ExInfo whose :type matches)

(def classes
  {"java.math.BigDecimal"
   {:ctor [:fn "decimal" "of"]
    :statics {"ZERO" [:fn "decimal" "ZERO"] "ONE" [:fn "decimal" "ONE"] "TEN" [:fn "decimal" "TEN"] "valueOf" [:fn "decimal" "of"]}
    :methods {"add" [:fn "decimal" "add"] "subtract" [:fn "decimal" "sub"] "multiply" [:fn "decimal" "mul"] "divide" [:fn "decimal" "div"]
              "negate" [:fn "decimal" "neg"] "abs" [:fn "decimal" "abs"] "signum" [:fn "decimal" "signum"]
              "setScale" [:fn "decimal" "rescale"] "stripTrailingZeros" [:fn "decimal" "strip-zeros"]
              "movePointLeft" [:fn "decimal" "move-point-left"] "movePointRight" [:fn "decimal" "move-point-right"]
              "scale" [:fn "decimal" "scale"] "unscaledValue" [:fn "decimal" "unscaled"] "precision" [:fn "decimal" "precision"]
              "compareTo" [:fn "java.manifest" "compare-to"] "equals" [:fn "java.manifest" "equals"]
              "toPlainString" [:fn "decimal" "plain-str"] "toString" [:fn "java.manifest" "to-string"]
              "doubleValue" [:fn "java.manifest" "to-double"] "longValue" [:fn "java.manifest" "to-long"] "intValue" [:fn "java.manifest" "to-long"]
              "toBigInteger" [:fn "java.manifest" "to-long"]}}

   "java.math.BigInteger"
   {:statics {"valueOf" [:fn "core" "identity"] "ZERO" 0 "ONE" 1}
    :methods {"longValue" [:fn "java.manifest" "to-long"] "intValue" [:fn "java.manifest" "to-long"]}}

   "java.math.RoundingMode"
   {:statics {"HALF_EVEN" :half-even "HALF_UP" :half-up "HALF_DOWN" :half-down
              "CEILING" :ceiling "FLOOR" :floor "DOWN" :down "UP" :up
              "UNNECESSARY" :unnecessary}}

   ;; A Date / Instant is an integer of epoch milliseconds — the value datom
   ;; stores for :db.type/instant, so `:db/txInstant` compares with no adapter.
   "java.util.Date"
   {:ctor [:fn "java.manifest" "date-now"]
    :statics {"from" [:fn "core" "identity"]}
    :methods {"getTime" [:fn "core" "identity"] "toInstant" [:fn "core" "identity"]
              "before" [:fn "core" "<"] "after" [:fn "core" ">"] "compareTo" [:fn "java.manifest" "compare-to"] "equals" [:fn "java.manifest" "equals"]}}

   "java.time.Instant"
   {:statics {"now" [:fn "java.manifest" "date-now"] "ofEpochMilli" [:fn "core" "identity"]}
    :methods {"toEpochMilli" [:fn "core" "identity"] "compareTo" [:fn "java.manifest" "compare-to"] "isBefore" [:fn "core" "<"] "isAfter" [:fn "core" ">"]}}

   "java.lang.System"
   {:statics {"currentTimeMillis" [:fn "java.manifest" "date-now"]
              "nanoTime" [:fn "java.manifest" "monotonic-ns"]}}

   "java.lang.Math"
   {:statics {"abs" [:fn "core" "abs"] "max" [:fn "core" "max"] "min" [:fn "core" "min"]}}

   "java.lang.Long"
   {:statics {"MAX_VALUE" 9223372036854775807 "MIN_VALUE" -9223372036854775808
              "parseLong" [:fn "core" "parse-long"] "valueOf" [:fn "core" "identity"]}}

   "java.lang.Integer"
   {:statics {"MAX_VALUE" 2147483647 "MIN_VALUE" -2147483648
              "toString" [:fn "core" "str"] "parseInt" [:fn "core" "parse-long"] "valueOf" [:fn "core" "identity"]}}

   "java.lang.Character"
   {:statics {"isDigit" [:fn "java.manifest" "char-digit?"]}}

   "java.lang.Double" {:statics {"parseDouble" [:fn "core" "parse-double"] "valueOf" [:fn "java.manifest" "to-double"]}}
   "java.lang.Boolean" {:statics {"TRUE" true "FALSE" false}}

   "java.lang.String"
   {:methods {"length" [:fn "core" "count"] "toUpperCase" [:fn "clojure.string" "upper-case"] "toLowerCase" [:fn "clojure.string" "lower-case"]
              "trim" [:fn "clojure.string" "trim"] "startsWith" [:fn "clojure.string" "starts-with?"] "endsWith" [:fn "clojure.string" "ends-with?"]
              "contains" [:fn "clojure.string" "includes?"] "indexOf" [:fn "clojure.string" "index-of"] "lastIndexOf" [:fn "clojure.string" "last-index-of"]
              "substring" [:fn "core" "subs"] "replaceAll" [:fn "clojure.string" "replace"] "replace" [:fn "clojure.string" "replace"]
              "getBytes" [:fn "java.manifest" "get-bytes"] "equals" [:fn "java.manifest" "equals"] "hashCode" [:fn "core" "hash"] "isEmpty" [:fn "core" "empty?"]
              "compareTo" [:fn "java.manifest" "compare-to"] "toString" [:fn "java.manifest" "to-string"] "split" [:fn "clojure.string" "split"]}}

   "java.util.UUID"
   {:statics {"fromString" [:fn "java.manifest" "uuid-from-string"] "randomUUID" [:fn "core" "random-uuid"]}
    :methods {"toString" [:fn "java.manifest" "to-string"]}}

   "java.security.MessageDigest"
   {:statics {"getInstance" [:fn "java.manifest" "message-digest"]}
    :methods {"digest" [:fn "java.manifest" "sha256-bytes"]}}

   "java.nio.charset.StandardCharsets"
   {:statics {"UTF_8" :utf-8}}

   "java.util.Base64"
   {:statics {"getUrlEncoder" :url-encoder "getEncoder" :encoder}
    :methods {"encodeToString" [:fn "java.manifest" "base64-url-encode"]}}

   ;; An AtomicLong is an atom holding an integer — pure sugar.
   "java.util.concurrent.atomic.AtomicLong"
   {:ctor [:fn "java.manifest" "atomic-long"]
    :methods {"incrementAndGet" [:fn "java.manifest" "atomic-inc!"] "getAndIncrement" [:fn "java.manifest" "atomic-get-inc!"]
              "get" [:fn "core" "deref"] "set" [:fn "core" "reset!"] "addAndGet" [:fn "java.manifest" "atomic-add!"]}}

   "java.lang.Throwable"
   {:methods {"getMessage" [:fn "core" "ex-message"]}}

   "java.lang.Exception"
   {:methods {"getMessage" [:fn "core" "ex-message"]}}

   "java.lang.Class"
   {:methods {"getName" [:fn "java.manifest" "type-name"]}}})

(defn- atomic-long ([] (atom 0)) ([n] (atom n)))
(defn- atomic-inc! [a] (swap! a inc))
(defn- atomic-get-inc! [a] (let [v (deref a)] (swap! a inc) v))
(defn- atomic-add! [a n] (swap! a + n))
(defn- monotonic-ns [] (ec.core.time/monotonic-time :nanosecond))
(defn- char-digit? [c] (and (>= c 48) (<= c 57)))
(defn- type-name [t] (str t))

(def types
  "A class used as a VALUE (`(instance? BigDecimal x)`, `^BigDecimal`) is its
   beam-lisp type identity — exactly what `(type x)` answers, so `instance?`
   needs no special case. A class with no single runtime type (`Double` is a
   float; `Long`/`Integer`/`BigInteger` an integer; `String` a binary)."
  {"java.math.BigDecimal" :Elixir.BeamLisp.Decimal
   "java.math.BigInteger" :integer
   "java.lang.Long" :integer
   "java.lang.Integer" :integer
   "java.lang.Double" :float
   "java.lang.Float" :float
   "java.lang.String" :binary
   "java.lang.Boolean" :boolean
   "java.util.Date" :integer
   "java.time.Instant" :integer
   "java.util.UUID" :binary})

(defn type-target
  "`Class` as a value → `[:lit type-identity]` or nil."
  [class]
  (let [t (get types class)]
    (if (nil? t) nil [:lit t])))

(def exceptions
  "`catch Class e` → how the class is matched. `:any` is the untyped catch;
   a `[:ex-info type]` row matches an `ex-info` whose `:type` is `type`."
  {"Throwable" :any
   "Exception" :any
   "RuntimeException" :any
   "java.lang.Throwable" :any
   "java.lang.Exception" :any
   "java.lang.RuntimeException" :any
   "clojure.lang.ExceptionInfo" :Elixir.BeamLisp.ExInfo
   "ExceptionInfo" :Elixir.BeamLisp.ExInfo
   "NumberFormatException" [:ex-info :decimal/parse]
   "java.lang.NumberFormatException" [:ex-info :decimal/parse]
   "ArithmeticException" [:ex-info :decimal/non-terminating]
   "java.lang.ArithmeticException" [:ex-info :decimal/non-terminating]
   "IllegalArgumentException" [:ex-info :java/illegal-argument]
   "java.lang.IllegalArgumentException" [:ex-info :java/illegal-argument]})

;; ── derived: methods by bare name ─────────────────────────────────────────
;;
;; A `(.add x y)` names no class, so the compiler asks by method name. When
;; every class agreeing on a name agrees on its target the answer is that
;; target; when they differ the manifest must resolve it to ONE fn that
;; dispatches on the receiver (the `compare-to`/`equals` rows do exactly
;; that), so a conflict here is a manifest bug, refused at load.

(def methods-by-name
  (reduce (fn [acc [_class spec]]
            (reduce (fn [acc [m target]]
                      (let [seen (get acc m)]
                        (cond
                          (nil? seen) (assoc acc m target)
                          (= seen target) acc
                          :else (throw (ex-info (str "java.manifest: method ." m " maps to two targets: "
                                                     (pr-str seen) " and " (pr-str target))
                                                {:method m :targets [seen target]})))))
                    acc
                    (:methods spec)))
          {}
          classes))

;; ── the compiler's questions ──────────────────────────────────────────────
;;
;; Every answer is either `[:fn ns name]` (call this var), `[:lit value]` (fold
;; this constant in), or nil (not in the manifest — the compiler refuses with
;; the message from `explain-*`). Targets name their namespace explicitly.
;; Resolution reads this closed table without mutable Env bindings or provider
;; initialization.

(defn- resolve-target
  [target]
  (cond
    (and (vector? target) (= :fn (first target))) target
    (keyword? target) [:lit target]
    (number? target) [:lit target]
    (or (= target true) (= target false)) [:lit target]
    :else nil))

(defn method-target
  "`(.name recv args)` → the fn to call with `(recv args…)`, or nil."
  [name]
  (some-> (get methods-by-name name) resolve-target))

(defn static-target
  "`Class/NAME` → `[:fn ns name]` | `[:lit v]` | nil. `class` is qualified."
  [class name]
  (some-> (get (:statics (get classes class)) name) resolve-target))

(defn ctor-target
  "`(Class. args)` → the constructor fn, or nil."
  [class]
  (some-> (:ctor (get classes class)) resolve-target))

(defn exception-match
  "`catch Class` → `:any` | module atom | `[:ex-info type]` | nil."
  [class]
  (get exceptions class))

(defn known-class? [class] (contains? classes class))

(defn explain-method
  "The refusal text for an unknown `.name`."
  [name]
  (str "no Java method ." name " in the interop manifest (packages/dev/src/java/manifest.ec); "
       "known methods: " (str/join " " (map (fn [m] (str "." m)) (sort (keys methods-by-name))))))

(defn explain-static
  [class name]
  (if (known-class? class)
    (str "no static " class "/" name " in the interop manifest; this class has: "
         (str/join " " (sort (keys (:statics (get classes class))))))
    (str "class " class " is not in the interop manifest (packages/dev/src/java/manifest.ec); "
         "known classes: " (str/join " " (sort (keys classes))))))

(defn explain-exception
  [class]
  (str "catch " class ": not in the interop manifest's exception table; known: "
       (str/join " " (sort (keys exceptions)))))
