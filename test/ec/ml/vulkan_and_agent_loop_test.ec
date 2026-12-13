(ns test.ec.ml.vulkan-and-agent-loop-test
  (:require [ec.dev.tools.agent :as agent]
            [ec.compute.backend.spirv :as spirv]
            [ec.dev.check.verify.rules :as rules]))

;; ============================================================================
;; Frontier 5 Production Test:
;;   1) Pure-Enchant SPIR-V 1.3 binary -> Lazy Vulkan 1.4 `ec.compute.gpu/compile-spirv`
;;      (real `vkCreateShaderModule` on available GPU, graceful skip otherwise)
;;   2) Autonomous verifier-gated repair loop (`ec.dev.tools.agent/run-repair-loop!`)
;;      with syntax rejection, witness rejection + byte-identical rollback,
;;      and certified formal commit!
;; ============================================================================

;; 1) Emit pure-Enchant SPIR-V 1.3 compute shader and compile via lazy Vulkan runner
(let [k   (spirv/emit-compute-kernel {:name "main" :local-size [64 1 1] :op :fmul})
      val (spirv/validate-words (:words k))
      rep (ec.compute.gpu/compile-spirv (:bytes k))]
  (assert (= (:ok val) true) "SPIR-V offline validation must pass")
  (assert (= (:valid-spirv rep) true))
  (assert (= (:byte-len rep) (* 4 (:word-count k))))
  (when (:available rep)
    (assert (= (:shader-ok rep) true) "live Vulkan vkCreateShaderModule must return VK_SUCCESS")
    (assert (> (count (:gpus rep)) 0) "live Vulkan must enumerate at least 1 physical GPU"))

  ;; 2) Autonomous verifier-gated repair loop
  (let [dir   (str (ec.sys/tmp-dir) "/ec_agent_loop_test_" (ec.sys/unique-id))
        f     (str dir "/billing.ec")
        buggy "(ns app.billing)\n(defn safe-unit-price [total qty] (/ total qty))\n"]
    (ec.io.fs/mkdir-p dir)
    (try
      (ec.io.fs/write f buggy)
      ;; Step A: Diagnose bug + synthesize concrete repro form
      (let [diag (agent/diagnose-source buggy)]
        (assert (= (:ok diag) false))
        (assert (= (count (:witnesses diag)) 1))
        (assert (= (count (:repros diag)) 1)))

      ;; Step B: Run repair loop over 3 proposals (broken syntax, still buggy, verified fix)
      (let [res (agent/run-repair-loop!
                  f
                  "safe-unit-price"
                  ["(defn safe-unit-price [total qty] (/ total"
                   "(defn safe-unit-price [total qty] (+ 1 (/ total qty)))"
                   "(defn safe-unit-price [total qty] (if (> qty 0) (/ total qty) 0))"]
                  {:rules [(rules/require-pure-prefix "safe-")
                           (rules/require-zero-witnesses)]})
            final-diag (agent/diagnose-source (ec.io.fs/read f))]
        (assert (= (:status res) :repaired))
        (assert (= (:attempts res) 3))
        (assert (= (:status (nth (:history res) 0)) :rejected-syntax))
        (assert (= (:status (nth (:history res) 1)) :rejected-and-rolled-back))
        (assert (= (:status (nth (:history res) 2)) :admitted))
        (assert (= (:ok final-diag) true) "repaired source must have 0 witnesses"))

      (println "ALL vulkan_and_agent_loop_test checks passed!"
               {:vulkan-available (:available rep)
                :gpus             (:gpus rep)
                :shader-us        (:compile-us rep)
                :rss-before-mb    (:rss-before-mb rep)
                :rss-after-mb     (:rss-after-mb rep)})
      (finally
        (ec.io.fs/rm-rf dir)))))
