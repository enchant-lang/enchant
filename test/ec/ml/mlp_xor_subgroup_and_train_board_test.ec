(ns test.ec.ml.mlp-xor-subgroup-and-train-board-test
  (:require [ec.compute.gpu.diff       :as gdiff]
            [enchant.dashboard.training :as tb]
            [ec.dev.check.test]))

;; ============================================================================
;; Phase B Production Tests — Frontiers 34, 37 & 35 (100% Pure Enchant, 0 Rust!):
;;   1. Frontier 34: Real 2-Layer ReLU MLP (`2 -> 4 (ReLU) -> 1`, 17 weights)
;;      solving nonlinear XOR in ONE SINGLE Vulkan command buffer!
;;   2. Frontier 37: Vulkan 1.1+ Hardware Warp-Shuffle (`OpGroupNonUniformFAdd`)
;;      32-lane subgroup reduction head-to-head vs F27 Workgroup SRAM!
;;   3. Frontier 35: Interactive Live-DOM GPU Training Dashboard (`enchant.dashboard.training`)
;;      with validated `/putback` LR steering (422/200) & `/as-of/:tx` checkpoints!
;; ============================================================================

(defn- approx= [a b eps]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) eps))

;; ----------------------------------------------------------------------------
;; 1. Frontier 34: 2-Layer ReLU MLP Solving Nonlinear XOR in 1 VkCommandBuffer!
;; ----------------------------------------------------------------------------
(let [res   (gdiff/train-mlp-xor-gpu! {:epochs 400 :lr 0.18})
      preds (:preds res)]
  (ec.dev.check.test/assert-eq! "XOR(0,0) < 0.15" (< (nth preds 0) 0.15) true)
  (ec.dev.check.test/assert-eq! "XOR(0,1) > 0.85" (> (nth preds 1) 0.85) true)
  (ec.dev.check.test/assert-eq! "XOR(1,0) > 0.85" (> (nth preds 2) 0.85) true)
  (ec.dev.check.test/assert-eq! "XOR(1,1) < 0.15" (< (nth preds 3) 0.15) true)
  (ec.dev.check.test/assert-eq! "XOR MSE < 0.01"  (< (:mse res) 0.01) true)
  (println (str "[mlp_xor_subgroup_and_train_board_test] F34 PASS | LIVE GPU=" (:gpu res)
                " | 2-Layer ReLU MLP (2->4->1, 17 weights, " (:shader-b res) "B SPIR-V)"
                " | 400 epochs in ONE VkCommandBuffer = " (/ (:graph-us res) 1000.0) " ms!"
                " | XOR preds=" preds " (MSE=" (:mse res) ")")))

;; ----------------------------------------------------------------------------
;; 2. Frontier 37: Hardware Warp-Shuffle `OpGroupNonUniformFAdd` vs F27 SRAM!
;; ----------------------------------------------------------------------------
(let [n      1024
      packed (loop [i 0 acc []]
               (if (>= i n)
                 acc
                 (let [x0 (- (/ (double (rem (* i 17) 97)) 97.0) 0.5)
                       x1 (- (/ (double (rem (* i 31) 89)) 89.0) 0.5)
                       x2 (- (/ (double (rem (* i 47) 83)) 83.0) 0.5)
                       y  (+ (* 2.0 x0) (* -1.5 x1) (* 3.0 x2) 0.75)]
                   (recur (+ i 1) (-> acc (conj x0) (conj x1) (conj x2) (conj y))))))
      r-sram (gdiff/train-linear4-gpu!          packed {:epochs 120 :lr 0.6})
      r-warp (gdiff/train-linear4-subgroup-gpu! packed {:epochs 120 :lr 0.6})
      ws     (:weights r-warp)]
  (ec.dev.check.test/assert-eq! "F37 warp-shuffle w0 near 2.0"  (approx= (nth ws 0)  2.0  0.05) true)
  (ec.dev.check.test/assert-eq! "F37 warp-shuffle w1 near -1.5" (approx= (nth ws 1) -1.5  0.05) true)
  (ec.dev.check.test/assert-eq! "F37 warp-shuffle w2 near 3.0"  (approx= (nth ws 2)  3.0  0.05) true)
  (ec.dev.check.test/assert-eq! "F37 warp-shuffle b  near 0.75" (approx= (nth ws 3)  0.75 0.05) true)
  (println (str "[mlp_xor_subgroup_and_train_board_test] F37 PASS | Vulkan 1.1+ OpGroupNonUniformFAdd"
                " (" (:shader-b r-warp) "B SPIR-V, 0 SRAM, 0 barriers!)"
                " | F27 Workgroup SRAM=" (:graph-us r-sram) " us -> F37 Warp-Shuffle=" (:graph-us r-warp) " us"
                " | learned=" ws)))

;; ----------------------------------------------------------------------------
;; 3. Frontier 35: Live GPU Training Dashboard + Putback Steering + Checkpoints
;; ----------------------------------------------------------------------------
(let [board (tb/mount-train-board! {:init-lr 0.10 :init-scale 0.5 :init-bias 0.0})]
  (try
    (let [ssr  (ec.http/request {:method "GET" :url (str (:url board) "/")})
          s1   (tb/step-epochs! board 15)
          bad  (tb/steer-lr! board 50.0)
          good (tb/steer-lr! board 0.20)
          s2   (tb/step-epochs! board 35)
          cp1  (tb/checkpoint-as-of board 1)
          cp4  (tb/checkpoint-as-of board (:tx s2))]
      (ec.dev.check.test/assert-eq! "SSR 200 with learning-rate lens"
                     [(:status ssr) (ec.str/contains? (:body ssr) "data-ec-lens=\"learning-rate\"")]
                     [200 true])
      (ec.dev.check.test/assert-eq! "step 1 HTML patch has epoch 15" (ec.str/contains? (:dom-patch s1) "data-ec-epoch=\"15\"") true)
      (ec.dev.check.test/assert-eq! "illegal lr=50.0 rejected 422" (:status bad) 422)
      (ec.dev.check.test/assert-eq! "valid lr=0.20 committed 200"  (:status good) 200)
      (ec.dev.check.test/assert-eq! "trained to target scale ~3.0 after browser steer" (approx= (:scale s2) 3.0 0.02) true)
      (ec.dev.check.test/assert-eq! "trained to target bias  ~1.5 after browser steer" (approx= (:bias  s2) 1.5 0.02) true)
      (ec.dev.check.test/assert-eq! "time-travel tx=1 had epoch 0, lr 0.10" [(:epoch cp1) (approx= (:lr cp1) 0.10 0.001)] [0 true])
      (ec.dev.check.test/assert-eq! "time-travel latest had epoch 50, lr 0.20" [(:epoch cp4) (approx= (:lr cp4) 0.20 0.001)] [50 true])
      (println (str "[mlp_xor_subgroup_and_train_board_test] F35 PASS | reactor=" (:reactor board)
                    " | step1(15)=" (:graph-us s1) " us -> browser /putback lr=50(422)/0.20(200) -> step2(35)=" (:graph-us s2) " us"
                    " | final=(" (:scale s2) ", " (:bias s2) ") | checkpoint time-travel verified!")))
    (finally
      (tb/stop-train-board! board))))
