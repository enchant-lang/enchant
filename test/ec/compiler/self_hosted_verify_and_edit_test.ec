(ns test.ec.compiler.self-hosted-verify-and-edit-test
  (:require [ec.dev.check.verify.solver :as smt]
            [ec.dev.source.edit :as edit]
            [ec.dev.check.verify.rules :as rules]
            [ec.dev.source.transaction] [ec.dev.check.test]))

;; ============================================================================
;; Milestone 0 + Workstream A End-to-End Verification:
;;   - Zero-copy compiler bridge (`ec.anf/inspect`, `ec.kernel/*`, `ec.runtime.compiler.jit/*`)
;;   - Self-hosted homoiconic SMT-LIB2 bridge & SHA-256 memo (`ec.dev.check.verify.solver`)
;;   - Self-hosted AST structural editor & auto-repro synthesizer (`ec.dev.source.edit`)
;;   - User-extensible domain verification rules (`ec.dev.check.verify.rules`)
;; ============================================================================

;; 1. Zero-copy compiler bridge + interprocedural return interval propagation
(let [sample "(ns demo.a)\n(defn const-five [] 5)\n(defn use-five [x] (/ x (const-five)))\n(defn risky-div [a b] (/ a b))\n(defn sum-100 [] (loop [i 0 acc 0] (if (< i 100) (recur (+ i 1) (+ acc 2)) acc)))"
      info   (ec.anf/inspect sample)
      wits   (:witnesses (:deep info))
      invs   (:invariants (:deep info))]
  (ec.dev.check.test/assert-eq! "inspect found 5 top-level forms" (count (:forms info)) 5)
  ;; `use-five` calls `(const-five)` -> interprocedural interval [5,5] proves divisor != 0!
  ;; ONLY `risky-div` emits a DIV_BY_ZERO witness!
  (ec.dev.check.test/assert-eq! "interprocedural proves use-five safe, catches risky-div" (count wits) 1)
  (ec.dev.check.test/assert-eq! "witness targets risky-div" (:fn (first wits)) "risky-div")
  (ec.dev.check.test/assert-eq! "IC3/PDR proved 2 invariants on sum-100" (count invs) 2))

;; 2. Direct trusted proof-kernel calls from Enchant
(let [ok-inv  (ec.kernel/check-invariant {:fn "loop1" :var "acc" :init-lo 0 :init-hi 0 :step-lo 1 :step-hi 5 :max-steps 1000 :inv-lo 0 :inv-hi 5000})
      bad-inv (ec.kernel/check-invariant {:fn "loop1" :var "acc" :init-lo 0 :init-hi 0 :step-lo 1 :step-hi 5 :max-steps 1000 :inv-lo 0 :inv-hi 100})
      ok-aara (ec.kernel/check-aara {:fn "fn1" :alloc-sites 2 :max-iters 16 :bytes-per-obj 64 :max-bytes 2048})]
  (ec.dev.check.test/assert-eq! "kernel accepts sound invariant" (:proved ok-inv) true)
  (ec.dev.check.test/assert-eq! "kernel rejects unsound invariant" (:proved bad-inv) false)
  (ec.dev.check.test/assert-eq! "kernel rejects reason" (:reason bad-inv) "consecution_failed")
  (ec.dev.check.test/assert-eq! "kernel accepts sound AARA bound" (:proved ok-aara) true))

;; 3. Generation-pinned Option C x86_64 constant specialization directly from Enchant
(let [h (ec.runtime.compiler.jit/specialize-const 4242)]
  (ec.dev.check.test/assert-eq! "jit specialized const gen 1" (ec.runtime.compiler.jit/call-const h) 4242)
  (let [g2 (ec.runtime.compiler.jit/update-const! h 9001)]
    (ec.dev.check.test/assert-eq! "jit generation bumped to 2" g2 2)
    (ec.dev.check.test/assert-eq! "jit specialized const gen 2" (ec.runtime.compiler.jit/call-const h) 9001)))

;; 4. Self-hosted homoiconic SMT-LIB2 bridge + SHA-256 memo cache + kernel proof
(let [p1 (smt/prove-linear-bound "sum-100" "acc" 0 0 0 2 100 -1000000 1000000)
      p2 (smt/prove-linear-bound "sum-100" "acc" 0 0 0 2 100 -1000000 1000000)]
  (ec.dev.check.test/assert-eq! "smt+kernel proved" (:proved p1) true)
  (ec.dev.check.test/assert-eq! "smt2 emitted QF_LIA" (ec.str/contains? (:smt2 p1) "(set-logic QF_LIA)") true)
  (ec.dev.check.test/assert-eq! "second call hits SHA-256 cache" (:cached? p2) true))

;; 5. Self-hosted AST structural editor & homoiconic auto-repro synthesizer
(let [dir (str (ec.sys/tmp-dir) "/ec_self_edit_" (ec.sys/unique-id))
      f   (str dir "/calc.ec")
      src "(ns demo.calc)\n(defn divide [a b] (/ a b))\n(defn add [a b] (+ a b))\n"]
  (ec.io.fs/mkdir-p dir)
  (ec.io.fs/write f src)
  (let [repros (edit/synthesize-repro-forms src)]
    (ec.dev.check.test/assert-eq! "synthesized 1 repro example" (count repros) 1)
    (ec.dev.check.test/assert-eq! "repro contains ec.dev.check.test/defexample"
                   (ec.str/contains? (:form (first repros)) "(ec.dev.check.test/defexample") true))
  (let [ed (edit/apply-structural-edit! f "divide" "(defn divide [a b] (if (> b 0) (/ a b) 0))")]
    (ec.dev.check.test/assert-eq! "structural edit succeeded" (:ok ed) true)
    (let [after-wits (:witnesses (:deep (ec.anf/inspect (ec.io.fs/read f))))]
      (ec.dev.check.test/assert-eq! "after structural fix, zero DIV_BY_ZERO witnesses!" (count after-wits) 0))
    ;; One-call atomic rollback restores original file
    (ec.dev.source.transaction/rollback-tx! (:tx ed))
    (ec.dev.check.test/assert-eq! "rollback restored exact source" (ec.io.fs/read f) src))
  (ec.io.fs/rm-rf dir))

;; 6. User-extensible domain rules in pure Enchant (`ec.dev.check.verify.rules`)
(let [bad-src "(ns demo.rules)\n(defn pure-bad [a] (swap! a inc))\n(defn div-bad [a b] (/ a b))\n"
      chk     (rules/check-source-with-rules
                bad-src
                [(rules/require-pure-prefix "pure-")
                 (rules/require-zero-witnesses)])]
  (ec.dev.check.test/assert-eq! "custom rules caught violations" (:ok chk) false)
  (ec.dev.check.test/assert-eq! "custom rules reported 2 findings" (count (:findings chk)) 2))

(println "ALL self_hosted_verify_and_edit_test checks passed!")
