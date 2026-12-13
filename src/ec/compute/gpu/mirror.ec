(ns ^:native ec.compute.gpu.mirror
  (:require [ec.data.history :as img]
            [ec.compute.backend.spirv :as spirv]))

;; ============================================================================
;; ec.compute.gpu.mirror — Canonical Bitemporal DBSP <-> Vulkan VRAM Mirror
;;
;; Clean hierarchical home for Frontier 11 & Frontier 12:
;;   - Immutable bitemporal `ec.data.history` + dense SoA `DEVICE_LOCAL` VRAM mirror
;;   - O(|Delta|) slice patching (`patch-delta!`) & scattered indirect dispatch
;;     (`patch-dirty-indirect!`) with pre-compiled dirty shader & reusable SSBO
;;   - 2-axis shader time-travel (`register-shader!`), sound memoization (`run-pass!`),
;;     speculative GPU branch sweeps (`speculative-eval!`), and validated
;;     `ec.data.history/putback` parameter steering (`steer-params!`).
;; ============================================================================

(defn- cpu-eval-fallback [xs mode scale bias]
  (mapv (fn [x]
          (if (= mode :quad)
            (+ (* (* x x) scale) bias)
            (+ (* x scale) bias)))
        xs))

(defn create-mirror!
  "Create a bitemporal GPU SoA mirror backed by `ec.data.history` and lazy Vulkan SSBOs."
  [init-vec init-scale init-bias]
  (let [n      (count init-vec)
        info   (ec.compute.gpu/info)
        gpu?   (:available info)
        sh-v1  (spirv/emit-ssbo-kernel :affine 64)
        sh-drt (spirv/emit-dirty-ssbo-kernel 64)
        db0    (img/new-image)
        tx1    (img/transact db0 [[:add :shader/active :mode :affine]
                                  [:add :shader/active :hash (:hash sh-v1)]
                                  [:add :sim/params    :scale init-scale]
                                  [:add :sim/params    :bias  init-bias]])
        ssbos  (if gpu?
                 {:in        (ec.compute.gpu/alloc-ssbo init-vec)
                  :params    (ec.compute.gpu/alloc-ssbo [init-scale init-bias 0.0 0.0])
                  :out       (ec.compute.gpu/alloc-ssbo (vec (repeat n 0.0)))
                  :dirty     (ec.compute.gpu/alloc-u32-ssbo (vec (repeat 256 0)))
                  :dirty-cap 256}
                 nil)]
    {:gpu?         gpu?
     :gpus         (:gpus info)
     :n            n
     :ssbos        ssbos
     :dirty-shader sh-drt
     :cpu-buf      (atom (vec init-vec))
     :image        (atom (:image tx1))
     :shaders      (atom {(:hash sh-v1) sh-v1})
     :memo         (atom {})
     :memo-cap     64
     :dispatches   (atom 0)
     :memo-hits    (atom 0)}))

(defn register-shader!
  "Compile a pure-Enchant SPIR-V 1.3 SSBO kernel (`:affine` or `:quad`),
   store it as a bitemporal datom in the mirror's `ec.data.history`, and return its spec."
  [mirror mode]
  (let [sh  (spirv/emit-ssbo-kernel mode 64)
        txr (img/transact @(:image mirror)
                          [[:add :shader/active :mode mode]
                           [:add :shader/active :hash (:hash sh)]])]
    (reset! (:image mirror) (:image txr))
    (swap! (:shaders mirror)
           (fn [m]
             (if (< (count m) 32)
               (assoc m (:hash sh) sh)
               {(:hash sh) sh})))
    (assoc sh :tx (:tx-id txr))))

(defn patch-delta!
  "Apply an O(|Delta|) sparse slice update at `offset` and stream ONLY changed floats to VRAM."
  [mirror offset new-slice]
  (let [txr (img/transact @(:image mirror)
                          [[:add :sim/delta :offset offset]
                           [:add :sim/delta :len    (count new-slice)]])
        _   (reset! (:image mirror) (:image txr))
        _   (swap! (:cpu-buf mirror)
                   (fn [buf]
                     (loop [i 0 b buf]
                       (if (< i (count new-slice))
                         (recur (+ i 1) (assoc b (+ offset i) (nth new-slice i)))
                         b))))
        us  (if (:gpu? mirror)
              (ec.compute.gpu/patch-ssbo! (:in (:ssbos mirror)) offset new-slice)
              0.0)]
    {:tx (:tx-id txr) :offset offset :count (count new-slice) :dma-us us}))

(defn steer-params!
  "Bidirectionally steer simulation parameters via a validated `ec.data.history/putback` lens."
  [mirror new-scale new-bias valid-scale?]
  (let [cur-tx (- (:next-tx @(:image mirror)) 1)
        w      (img/as-of @(:image mirror) cur-tx)
        cur-sc (or (get-in w [:sim/params :scale]) 1.0)
        proj   (img/project-editable
                 {:db/id :sim/params :scale cur-sc}
                 :scale identity identity valid-scale?)
        pb     (img/putback proj new-scale)]
    (if (not (:ok pb))
      {:ok false :error :invariant-violation}
      (let [txr (img/transact @(:image mirror)
                              (conj (:tx pb) [:add :sim/params :bias new-bias]))
            _   (reset! (:image mirror) (:image txr))
            us  (if (:gpu? mirror)
                  (ec.compute.gpu/patch-ssbo! (:params (:ssbos mirror)) 0 [new-scale new-bias])
                  0.0)]
        {:ok true :tx (:tx-id txr) :scale new-scale :bias new-bias :dma-us us}))))

(defn run-pass!
  "Execute (or soundly skip via `(tx, shader-hash, scale, bias)` memoization) a GPU compute pass."
  ([mirror read-offset read-count] (run-pass! mirror read-offset read-count nil))
  ([mirror read-offset read-count shader-override]
   (let [tx      (- (:next-tx @(:image mirror)) 1)
         w       (img/as-of @(:image mirror) tx)
         scale   (or (get-in w [:sim/params :scale]) 1.0)
         bias    (or (get-in w [:sim/params :bias]) 0.0)
         sh-hash (if shader-override (:hash shader-override) (get-in w [:shader/active :hash]))
         sh      (or shader-override (get @(:shaders mirror) sh-hash))
         mkey    [tx sh-hash scale bias read-offset read-count]
         cached  (get @(:memo mirror) mkey)]
     (if (some? cached)
       (do
         (swap! (:memo-hits mirror) inc)
         {:cached true :tx tx :shader-mode (:mode sh) :dispatch-us 0.0 :values cached})
       (let [groups  (max 1 (quot (+ (:n mirror) 63) 64))
             res     (if (:gpu? mirror)
                       (let [ss   (:ssbos mirror)
                             _    (ec.compute.gpu/patch-ssbo! (:params ss) 0 [scale bias])
                             dus  (ec.compute.gpu/dispatch! (:bytes sh) [(:in ss) (:params ss) (:out ss)] groups)
                             vals (ec.compute.gpu/read-ssbo (:out ss) read-offset read-count)]
                         {:dispatch-us dus :values vals})
                       (let [all  (cpu-eval-fallback @(:cpu-buf mirror) (:mode sh) scale bias)
                             vals (subvec all read-offset (+ read-offset read-count))]
                         {:dispatch-us 0.0 :values vals}))]
         (swap! (:dispatches mirror) inc)
         (swap! (:memo mirror)
                (fn [m]
                  (if (< (count m) (:memo-cap mirror))
                    (assoc m mkey (:values res))
                    {mkey (:values res)})))
         {:cached      false
          :tx          tx
          :shader-mode (:mode sh)
          :dispatch-us (:dispatch-us res)
          :values      (:values res)})))))

(defn speculative-eval!
  "Evaluate speculative parameter branches directly on the GPU without mutating `ec.data.history`."
  [mirror branches read-offset read-count score-fn]
  (let [tx      (- (:next-tx @(:image mirror)) 1)
        w       (img/as-of @(:image mirror) tx)
        sh-hash (get-in w [:shader/active :hash])
        sh      (get @(:shaders mirror) sh-hash)
        groups  (max 1 (quot (+ (:n mirror) 63) 64))
        scored  (mapv (fn [br]
                        (let [sc   (:scale br)
                              bi   (:bias br)
                              vals (if (:gpu? mirror)
                                     (let [ss (:ssbos mirror)]
                                       (ec.compute.gpu/patch-ssbo! (:params ss) 0 [sc bi])
                                       (ec.compute.gpu/dispatch! (:bytes sh) [(:in ss) (:params ss) (:out ss)] groups)
                                       (ec.compute.gpu/read-ssbo (:out ss) read-offset read-count))
                                     (let [all (cpu-eval-fallback @(:cpu-buf mirror) (:mode sh) sc bi)]
                                       (subvec all read-offset (+ read-offset read-count))))]
                          (assoc br :score (score-fn vals) :sample (first vals))))
                      branches)
        winner  (reduce (fn [best cur]
                          (if (< (:score cur) (:score best)) cur best))
                        (first scored)
                        (rest scored))]
    {:winner winner :branches scored}))

(defn stats [mirror]
  {:gpu?       (:gpu? mirror)
   :gpus       (:gpus mirror)
   :tx         (- (:next-tx @(:image mirror)) 1)
   :dispatches @(:dispatches mirror)
   :memo-hits  @(:memo-hits mirror)})

(defn destroy-mirror!
  "Release all Vulkan SSBO allocations cleanly."
  [mirror]
  (when (and (:gpu? mirror) (:ssbos mirror))
    (let [ss (:ssbos mirror)]
      (ec.compute.gpu/free-ssbo! (:in ss))
      (ec.compute.gpu/free-ssbo! (:params ss))
      (ec.compute.gpu/free-ssbo! (:out ss))
      (when (:dirty ss)
        (ec.compute.gpu/free-ssbo! (:dirty ss)))))
  (reset! (:memo mirror) {})
  :destroyed)

(defn patch-dirty-indirect!
  "True O(|Delta|) scattered GPU DBSP update via `vkCmdDispatchIndirect` using
   the pre-compiled dirty shader & reusable dirty-index SSBO."
  [mirror pairs]
  (let [cnt     (count pairs)
        txr     (img/transact @(:image mirror) [[:add :sim/dirty :count cnt]])
        _       (reset! (:image mirror) (:image txr))
        _       (swap! (:cpu-buf mirror)
                       (fn [buf]
                         (reduce (fn [b p] (assoc b (first p) (second p))) buf pairs)))
        w       (img/as-of @(:image mirror) (:tx-id txr))
        scale   (or (get-in w [:sim/params :scale]) 1.0)
        bias    (or (get-in w [:sim/params :bias]) 0.0)]
    (if (not (:gpu? mirror))
      {:tx (:tx-id txr) :dirty-count cnt :groups 0 :gpu? false :dma-us 0.0 :dispatch-us 0.0}
      (let [ss      (:ssbos mirror)
            groups  (max 1 (quot (+ cnt 63) 64))
            padded  (* groups 64)
            idxs    (mapv first pairs)
            last-i  (if (empty? idxs) 0 (nth idxs (- (count idxs) 1)))
            full-id (loop [acc idxs]
                      (if (< (count acc) padded)
                        (recur (conj acc last-i))
                        acc))
            sh-d    (or (:dirty-shader mirror) (spirv/emit-dirty-ssbo-kernel 64))
            dma-us  (ec.compute.gpu/patch-scattered! (:in ss) pairs)
            _       (ec.compute.gpu/patch-ssbo! (:params ss) 0 [scale bias])
            reuse?  (and (:dirty ss) (<= padded (or (:dirty-cap ss) 0)))
            disp-us (if reuse?
                      (do
                        (ec.compute.gpu/patch-u32-ssbo! (:dirty ss) 0 full-id)
                        (ec.compute.gpu/dispatch-indirect!
                          (:bytes sh-d)
                          [(:in ss) (:params ss) (:out ss) (:dirty ss)]
                          groups))
                      (let [d-buf (ec.compute.gpu/alloc-u32-ssbo full-id)]
                        (try
                          (ec.compute.gpu/dispatch-indirect!
                            (:bytes sh-d)
                            [(:in ss) (:params ss) (:out ss) d-buf]
                            groups)
                          (finally
                            (ec.compute.gpu/free-ssbo! d-buf)))))]
        (swap! (:dispatches mirror) inc)
        {:tx          (:tx-id txr)
         :dirty-count cnt
         :groups      groups
         :gpu?        true
         :dma-us      dma-us
         :dispatch-us disp-us}))))
