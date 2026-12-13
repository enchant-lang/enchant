(ns ^:native ec.runtime.compiler.tune
  (:require [ec.compute.ml :as ml]))

;; ============================================================================
;; ec.runtime.compiler.tune — Proof-Bounded Differentiable Systems Tuner
;;
;; 100% pure Enchant.
;; Optimizes live system parameters (batch windows, slab sizes, router weights)
;; using AVX2 reverse-mode AD (`ec.compute.ml/dense-backward-avx2`), certifies the
;; resulting integer strictly within `[safe-lo, safe-hi]` via the independent
;; 150-LOC proof kernel (`ec.kernel/check-invariant`), and hot-pins it into
;; zero-lookup native x86_64 immediates (`ec.runtime.compiler.jit/specialize-const` / `update-const!`).
;; ============================================================================

(defn ad-step
  "Run one AVX2 reverse-mode AD gradient descent step on `cur` toward `target`
   clamped cleanly into `[safe-lo, safe-hi]`."
  [cur target lr safe-lo safe-hi]
  (let [diff (- cur target)
        bw   (ml/dense-backward-avx2 [1.0] [2.0] [diff] 1 1 1)
        g    (first (:dx bw))
        raw  (- cur (* lr g))]
    (max (double safe-lo) (min (double safe-hi) raw))))

(defn certify-bound
  "Certify that tuned integer `val` satisfies `[safe-lo, safe-hi]` via the
   independent trusted proof kernel (`ec.kernel/check-invariant`)."
  [param-name val safe-lo safe-hi]
  (ec.kernel/check-invariant
    {:fn        param-name
     :var       param-name
     :init-lo   val
     :init-hi   val
     :step-lo   0
     :step-hi   0
     :max-iters 1
     :inv-lo    safe-lo
     :inv-hi    safe-hi}))

(defn create-tunable!
  "Allocate a native x86_64 `GenPinnedConstant` tunable parameter pinned initially at `init-val`."
  [param-name init-val safe-lo safe-hi]
  (let [cert (certify-bound param-name init-val safe-lo safe-hi)]
    (if (not (:proved cert))
      (throw (str "ec.runtime.compiler.tune: initial value " init-val " outside [" safe-lo ", " safe-hi "]"))
      {:name    param-name
       :handle  (ec.runtime.compiler.jit/specialize-const init-val)
       :safe-lo safe-lo
       :safe-hi safe-hi
       :val     (atom init-val)})))

(defn read-pinned
  "Read the current value directly from native x86_64 machine code (0 map lookups!)."
  [tunable]
  (ec.runtime.compiler.jit/call-const (:handle tunable)))

(defn tune-toward!
  "Run `steps` AVX2 reverse-mode AD iterations optimizing `tunable` toward `target`,
   certify the result via `ec.kernel/check-invariant`, and atomically hot-pin
   the newly certified immediate into x86_64 machine code."
  [tunable target lr steps]
  (let [lo    (:safe-lo tunable)
        hi    (:safe-hi tunable)
        start (double (read-pinned tunable))
        opt-f (loop [i 0 cur start]
                (if (< i steps)
                  (recur (+ i 1) (ad-step cur (double target) lr lo hi))
                  cur))
        opt-i (int (+ opt-f 0.5))
        cert  (certify-bound (:name tunable) opt-i lo hi)]
    (if (not (:proved cert))
      {:ok false :reason :kernel-rejected :candidate opt-i}
      (let [gen (ec.runtime.compiler.jit/update-const! (:handle tunable) opt-i)]
        (reset! (:val tunable) opt-i)
        {:ok true :value opt-i :gen gen :proved true}))))
