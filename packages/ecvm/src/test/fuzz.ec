;; ecvm/test/fuzz.ec — fuzz the device emulation without KVM.
;;
;;   enchant-native run ecvm/test/fuzz.ec [iterations] [seed]
;;
;; Drives the same virtio-mmio registers, split virtqueues, virtio-blk and
;; virtio-console code the VMM uses, with a guest that writes random registers,
;; random descriptor tables (bad addresses, huge lengths, loops) and random
;; console input. Guest memory is a real bounds-checked region.
;;
;; A refusal raised by our own checks (ex-info, or an ec.kvm bounds error) is
;; the correct outcome. Anything else — a runtime error, a crash, a hang — is
;; a finding, printed with the seed and step that reproduce it.
(ns ecvm.test.fuzz
  (:require [clojure.string :as str]
            [ecvm.device.virtio :as v]
            [ecvm.device.peripherals :as dev]))

(def MEM (* 1024 1024))

;; Deterministic PRNG (31-bit LCG), state in an atom.
(def rng (atom 1))
(defn rnd [n] (let [x (swap! rng (fn [x] (bit-and (+ (* x 1103515245) 12345) 0x7fffffff)))] (mod x (max 1 n))))
(defn pick [xs] (nth xs (rnd (count xs))))

(def REGS [0x000 0x004 0x008 0x010 0x014 0x020 0x024 0x030 0x034 0x038 0x044 0x050
           0x060 0x064 0x070 0x080 0x084 0x090 0x094 0x0a0 0x0a4 0x0fc 0x100 0x108 0x1ff 0xffc])

(defn interesting-value []
  (pick [0 1 2 3 4 0xf 0x10 0xff 0x100 0xfff 0x1000 0x7fffffff 0xffffffff (rnd MEM) (rnd 0x10000)
         (- MEM 8) (- MEM 1) MEM (+ MEM 4096)]))

(defn fresh-vm []
  (let [mem (ec.kvm/mem-new MEM)
        backing "/tmp/ecvm-fuzz-disk.img"
        fd (ec.kvm/open backing :create)]
    (ec.kvm/ftruncate fd (* 64 1024))
    (ec.kvm/close fd)
    {:mem mem :mem-size MEM
     :devs [(dev/console (fn [vm _] vm)) (dev/blk backing :work)]
     :irq! (fn [_] nil)}))

;; Put plausible-but-hostile virtqueue structures into guest memory and
;; point queue `q` of device `idx` at them.
(defn plant-queue! [vm idx q]
  (let [mem (:mem vm)
        desc (pick [(* 4096 (rnd 200)) (- MEM 16) (rnd MEM) 0 (+ MEM 4096)])
        avail (pick [(* 4096 (+ 1 (rnd 200))) (rnd MEM) (- MEM 2)])
        used (pick [(* 4096 (+ 2 (rnd 200))) (rnd MEM) (- MEM 4)])
        num (pick [1 2 8 256 0 1024])]
    ;; random descriptors: addresses anywhere, huge lengths, NEXT loops
    (dotimes [i (min num 16)]
      (try (ec.kvm/mem-write! mem (+ desc (* 16 i))
                              (ec.data.bytes/pack [:u64 (interesting-value) :u32 (interesting-value)
                                              :u16 (rnd 8) :u16 (rnd (max 1 num))]))
           (catch e nil)))
    (try (ec.kvm/mem-write! mem avail (ec.data.bytes/pack [:u16 0 :u16 (rnd 0x10000) :u16 (rnd num) :u16 (rnd num)])) (catch e nil))
    (-> vm
        (assoc-in [:devs idx :t :queues q] {:num num :ready 1 :desc desc :avail avail :used used :last-avail (rnd 0x10000)}))))

(defn step [vm idx]
  (let [region (v/mmio-region idx)
        op (rnd 10)]
    (cond
      (< op 4) ((:write region) vm (pick REGS) (ec.data.bytes/pack [:u32 (interesting-value)]))
      (< op 6) (first ((:read region) vm (pick REGS) (pick [1 2 4 8])))
      ;; plant hostile structures on a queue, then notify that same queue
      (< op 9) (let [q (rnd (get-in vm [:devs idx :nqueues]))]
                 ((:write region) (plant-queue! vm idx q) 0x050 (ec.data.bytes/pack [:u32 q])))
      :else (dev/console-send vm 0 (ec.data.bytes/pack (vec (mapcat (fn [_] [:u8 (rnd 256)]) (range (rnd 64)))))))))

(defn clean? [e]
  (let [m (str (ex-message e))]
    ;; ex-message can return the whole printed ex-info, so match content
    (or (str/includes? m "ec.kvm:")
        (str/includes? m "virtio:")
        (str/includes? m "outside region")
        (str/includes? m "descriptor"))))

(defn run [n seed]
  (reset! rng seed)
  (loop [i 0 vm (fresh-vm) clean 0 findings []]
    (if (>= i n)
      {:iterations n :clean-refusals clean :findings findings}
      (let [idx (rnd 2)
            r (try [:ok (step vm idx)] (catch e [:err e]))]
        (case (first r)
          :ok (recur (inc i) (let [x (second r)] (if (map? x) x vm)) clean findings)
          :err (let [e (second r)]
                 (if (clean? e)
                   (recur (inc i) vm (inc clean) findings)
                   (recur (inc i) (fresh-vm) clean
                          (conj findings {:step i :seed seed :device idx :error (str (ex-message e))})))))))))

(when (seq *command-line-args*)
(let [args *command-line-args*
      n (if (first args) (read-string (first args)) 20000)
      seed (if (second args) (read-string (second args)) 1)
      t0 (ec.kvm/mono-ns)
      r (run n seed)]
  (println (format "fuzz: %d steps in %.0f ms, %d clean refusals, %d findings"
                   n (/ (- (ec.kvm/mono-ns) t0) 1e6) (:clean-refusals r) (count (:findings r))))
  (doseq [[msg fs] (take 12 (sort-by (fn [[_ fs]] (- (count fs))) (group-by :error (:findings r))))]
    (println (format "  %4d x %s   (first: seed %d step %d)" (count fs) (subs msg 0 (min 140 (count msg))) (:seed (first fs)) (:step (first fs)))))))
