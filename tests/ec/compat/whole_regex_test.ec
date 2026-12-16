;; Full input is part of the matcher's success condition. The first
;; successful search can be a prefix of a different successful path.
(ns test.ec.compat.whole-regex-test
  (:require [clojure.re :as cre]))

(assert (= ["aa" "aa"] (re-matches #"(a|aa)" "aa")))
(assert (= ["aa" "aa"] (cre/re-matches (re-pattern "(a|aa)") "aa")))
(assert (= "aa" (re-matches #"(?:a|aa)" "aa")))
(assert (= ["λβ12" "λβ" "12"] (re-matches #"(.*?)([0-9]+)?" "λβ12")))
(assert (= "" (re-matches #".*?" "")))
(assert (= "AA" (re-matches #"(?i)a|aa" "AA")))
(assert (nil? (re-matches #"(?m)^a$" "a\nb")))
(assert (nil? (re-matches #"(a|aa)" "ba")))
(assert (nil? (re-matches #"(a|aa)" "aaa")))
(assert (= ["a" "a"] (re-find #"(a|aa)" "aa")))
(assert (= ["a" "a"] (re-seq #"a|aa" "aa")))
