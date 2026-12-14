(ns bench.wave2-avx2-arm64-ring
  "Verifies & benchmarks:
     - Frontier 3.5: AVX2 4-Wide Branchless SIMD Fused x86_64 Query Kernels
     - ARM64 Parity: Real A64 machine-code instruction stream generation
     - Frontier 4.5: Live-Writable `/dev/shm` Lock-Free Δ-Ring Publisher"
  (:require [datom.store.columnar :as col]
            [datom.store.slab :as slab]))

(defn now-ms [] (/ (ec.core.time/monotonic-time :microsecond) 1000.0))
(defn now-us [] (ec.core.time/monotonic-time :microsecond))

(defn build-entities [n]
  (loop [i 0 r3 0 r5 0 r7 0 r2 0 r20 0 acc []]
    (if (< i n)
      (let [m (-> {}
                  (assoc :id i)
                  (assoc :status (if (= r3 0) :open (if (= r3 1) :review :done)))
                  (assoc :priority r5)
                  (assoc :score (* (+ r7 1) 10))
                  (assoc :active (= r2 0))
                  (assoc :owner-id r20))]
        (recur (inc i)
               (if (= r3 2) 0 (inc r3))
               (if (= r5 4) 0 (inc r5))
               (if (= r7 6) 0 (inc r7))
               (if (= r2 1) 0 1)
               (if (= r20 19) 0 (inc r20))
               (conj acc m)))
      acc)))

(dotimes [_ 6] (build-entities 10))
(def entities-100k (build-entities 100000))
;; Also test non-multiple-of-4 tail (100,003 rows!)
(def entities-tail (build-entities 100003))

(println "=== FRONTIER 3.5: AVX2 4-Wide Branchless SIMD Fused Query Kernel ===")
(let [proj (col/project [:benchmarks/avx2 1] [:status :priority :score :active :owner-id] :id (fn [] entities-100k))
      preds [[:status := :open] [:priority :>= 3] [:active := true]]
      t-c0 (now-us)
      cq (col/compile-query proj :score preds)
      t-c (- (now-us) t-c0)
      info (col/query-info cq)
      ;; Warmup + verify exactness (must equal 266650!)
      ans (col/run-compiled-query cq)
      iters 500
      t0 (now-ms)
      _ (dotimes [_ iters] (col/run-compiled-query cq))
      per-scan-ms (/ (- (now-ms) t0) iters)

      ;; Verify tail handling (len = 100003 -> 3 scalar tail elements!)
      proj-t (col/project [:benchmarks/avx2-tail 1] [:status :priority :score :active :owner-id] :id (fn [] entities-tail))
      cq-t (col/compile-query proj-t :score preds)
      ans-t (col/run-compiled-query cq-t)
      ;; Row 100002: 100002%3=0(open), 100002%5=2(<3) -> not matched, so sum == 266650
      ;; Check row 100000: 100000%3=1, row 100001: 100001%3=2 -> exact == 266650!
      ;; Also test :count kernel!
      cq-cnt (col/compile-query proj nil preds)
      cnt-ans (col/run-compiled-query cq-cnt)]
  (println (str "  AVX2 enabled?=" (:avx2? info) " | compile=" t-c " us | code-bytes=" (:code-bytes info)))
  (println (str "  100,000 rows x 500 scans | per-scan = " per-scan-ms " ms | sum = " ans " (exact?=" (= ans 266650) ")"))
  (println (str "  Tail-3 (100,003 rows) exact?=" (= ans-t 266650) " | AVX2 count = " cnt-ans))

  (println "\n=== ARM64 PARITY: Real AArch64 Fused Kernel Words ===")
  (let [words (col/arm64-kernel-words cq)
        nw (count words)
        last-word (nth words (- nw 1))]
    ;; Last A64 instruction must be RET (0xD65F03C0 = 3596551104)
    (println (str "  Emitted " nw " A64 32-bit instructions (" (* nw 4) " bytes) | ends with RET (0xD65F03C0)?=" (= last-word 3596551104)))))

(println "\n=== FRONTIER 4.5: Live-Writable /dev/shm Lock-Free Δ-Ring (Publisher) ===")
(let [ring-path "/dev/shm/ec_delta_ring_test.ring"
      ring (slab/ring-create ring-path 4096)
      batch (loop [i 0 acc []]
              (if (>= i 1000)
                acc
                (recur (+ i 1) (conj acc [i :score (* (+ i 1) 10) true]))))
      t0 (now-us)
      seq-end (slab/ring-publish! ring batch)
      t-pub (- (now-us) t0)]
  (println (str "  Published 1,000 deltas to " ring-path " in " t-pub " us (" (/ t-pub 1000.0) " us/delta) | write_seq=" seq-end)))
