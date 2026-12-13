;; lab.rules — some of the tier's rewrites on main, declared as rules.
;;
;; Each mirrors a match arm in enchant-native/src/ec_vm.rs (line numbers
;; at 61748bb25). In the proposal this table is the source the Rust arms
;; are generated from; here it is what the checker holds the binary to.

(ns lab.rules
  (:require [lab.lower :refer [deflower]]))

;; ec_vm.rs:1365 — StrSplit treats its separator as text.
(deflower split-on-literal :safe
  (String/split ?s ?sep) => (%op str-split ?s ?sep)
  :when {?sep :literal-string})

;; ec_vm.rs:1362
(deflower starts-with :safe
  (starts-with? ?s ?prefix) => (%op str-starts-with ?s ?prefix))

;; ec_vm.rs:1371
(deflower slice-from :safe
  (String/slice ?s ?i) => (%op str-slice2 ?s ?i))

;; ec_vm.rs:1355-1357
(deflower max-of-two :safe (max ?a ?b) => (%op max ?a ?b))
(deflower min-of-two :safe (min ?a ?b) => (%op min ?a ?b))
(deflower conj-one   :safe (conj ?c ?x) => (%op conj-move ?c ?x))

;; ec_vm.rs:1103-1120 — predicates and accessors with a fixed arity.
(deflower count-of   :safe (count ?x) => (%op count ?x))
(deflower get-key    :safe (get ?m ?k) => (%op get ?m ?k))
(deflower contains   :safe (contains? ?m ?k) => (%op contains ?m ?k))
(deflower negate     :safe (not ?x) => (%op not ?x))
(deflower keyword-of :safe (keyword ?x) => (%op keyword ?x))
(deflower first-of   :safe (first ?x) => (%op first ?x))
