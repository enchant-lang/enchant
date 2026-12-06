;; enchant-native/examples/macros_demo.ec — Real User Hygienic Macros (.ec)
;;
;; Proves Horizon 1 (Phase 1.5): user-defined `defmacro` with syntax-quote,
;; unquote, unquote-splicing, and hygienic auto-gensym (`tmp#`) expands live
;; in Tier-0 VM, then compiles into flat bl-ANF -> Tier-0 VM, Tier-1 x86_64 JIT,
;; AND binary ETF cerl for real OTP 29 BEAM!

(ns examples.macros-demo)

(defmacro unless-zero [pred body]
  `(if ~pred 0 ~body))

;; Hygienic auto-gensym: `v#` never captures caller's local `v`!
(defmacro square-plus-one [expr]
  `(let [v# ~expr]
     (+ (* v# v#) 1)))

(defmacro chain-add [init & xs]
  (reduce (fn [acc x] `(+ ~acc ~x)) init xs))

(defn compute_macro_kernel [n v]
  ;; Note: local `v` must NOT be captured by `square-plus-one`'s `v#`!
  (let [base (square-plus-one (+ n v))
        extra (unless-zero (< n 0) (chain-add 10 20 30 n))]
    (+ base extra v)))
