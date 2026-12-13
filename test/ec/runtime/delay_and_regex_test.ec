(ns ec.runtime.delay-and-regex-test)

;; `delay` is a memo cell: `@d` runs the body once and returns its value,
;; never the thunk. A cold run (no ec.core/force) must behave the same.
(let [n (atom 0)
      d (delay (swap! n inc) [:v @n])]
  (assert (= [:v 1] @d))
  (assert (= [:v 1] @d))
  (assert (= 1 @n)))

;; The shape a service relies on: a lazily compiled pattern table.
(def ^:private compiled
  (delay (mapv (fn [[k re]] [k (Regex/compile! re)]) [["aws" "AKIA[0-9A-Z]{16}"]])))
(assert (vector? @compiled))
(assert (= 1 (count (Regex/scan (second (first @compiled)) "x AKIAABCDEFGHIJKLMNOP y"))))

;; A pattern must be a string or a regex. An absent pattern used to compile to
;; the literal text of its printed form and silently match ordinary input.
(assert (= :rejected (try (Regex/compile! (first [])) (catch _ :rejected))))
(assert (= :rejected (try (Regex/compile! 42) (catch _ :rejected))))
(assert (= [["ab"] ["ac"]] (Regex/scan (Regex/compile! "a.") "abac")))
(assert (= [["ab"]] (Regex/scan (Regex/compile! (Regex/compile! "ab")) "abc")))

(println "delay-and-regex: ok")
