(ns test.ec.ml.npu-place-test
  (:require [ec.compute.backend.npu.place :as place]
            [ec.dev.check.test]))

;; ============================================================================
;; ec.npu / ec.llm / ec.compute.backend.npu.place — host-independent checks.
;;   1. The NPU primitives answer cleanly on hosts without /dev/accel/accel0.
;;   2. `place/decide` admits the NPU only when its verified cells are exact,
;;      and chooses it only when it is also faster at the measured width.
;;   3. `place/force` and `rollouts-placed!` routing respect the chosen tier.
;; A live NPU run needs a GGUF model and an overlay: see enchant-rsi `./rsi`.
;; ============================================================================

;; 1. Primitives on any host
(let [avail (ec.npu/available?)
      probe (ec.npu/probe)]
  (ec.dev.check.test/assert-eq! "available? is a boolean" (boolean? avail) true)
  (ec.dev.check.test/assert-eq! "probe agrees with available?" (:available probe) avail)
  (ec.dev.check.test/assert-eq! "missing GGUF raises instead of crashing"
                 (try (ec.llm/load! "/nonexistent/model.gguf") :loaded (catch e :raised))
                 :raised))

;; 2. Placement decisions are data
(def cpu-p {:engine :cpu :tok-s 166.5})
(def npu-fast-exact {:engine :npu :tok-s 377.6 :verified-cells 4096 :mismatched-cells 0})

(let [d (place/decide 128 cpu-p npu-fast-exact)]
  (ec.dev.check.test/assert-eq! "exact and faster -> :npu" (:choice d) :npu)
  (ec.dev.check.test/assert-eq! "exact and faster admitted" (:npu-admitted? d) true)
  (ec.dev.check.test/assert-eq! "exact and faster reason" (:reason d) :npu-exact-and-faster)
  (ec.dev.check.test/assert-eq! "decision records width" (:k d) 128))

(let [d (place/decide 128 cpu-p (assoc npu-fast-exact :mismatched-cells 1))]
  (ec.dev.check.test/assert-eq! "one mismatch -> :cpu" (:choice d) :cpu)
  (ec.dev.check.test/assert-eq! "one mismatch not admitted" (:npu-admitted? d) false)
  (ec.dev.check.test/assert-eq! "one mismatch reason" (:reason d) :npu-not-proved-exact))

(let [d (place/decide 128 cpu-p (assoc npu-fast-exact :verified-cells 0))]
  (ec.dev.check.test/assert-eq! "nothing verified -> :cpu" (:choice d) :cpu)
  (ec.dev.check.test/assert-eq! "nothing verified reason" (:reason d) :npu-not-proved-exact))

(let [d (place/decide 8 cpu-p (assoc npu-fast-exact :tok-s 90.0))]
  (ec.dev.check.test/assert-eq! "exact but slower -> :cpu" (:choice d) :cpu)
  (ec.dev.check.test/assert-eq! "exact but slower still admitted" (:npu-admitted? d) true)
  (ec.dev.check.test/assert-eq! "exact but slower reason" (:reason d) :cpu-faster-at-this-width))

(let [d (place/decide 128 cpu-p nil)]
  (ec.dev.check.test/assert-eq! "no NPU -> :cpu" (:choice d) :cpu)
  (ec.dev.check.test/assert-eq! "no NPU reason" (:reason d) :npu-unavailable)
  (ec.dev.check.test/assert-eq! "no NPU not admitted" (:npu-admitted? d) false))

;; 3. Forcing a tier
(let [p (place/force {:cpu 1 :npu 2} :npu)]
  (ec.dev.check.test/assert-eq! "force records tier" (:choice (:placement p)) :npu)
  (ec.dev.check.test/assert-eq! "force records reason" (:reason (:placement p)) :forced))

(println "[npu_place_test] PASS | npu available?=" (ec.npu/available?))
