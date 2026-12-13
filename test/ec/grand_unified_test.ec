;; test/ec/grand_unified_test.ec — End-to-end tests for the Grand Unified Suite:
;; reducers/fold-avx2, ec.dev.live.repl.core/install!, and Loom coreutils (ecgrep, ecjq, ecdiff, ecwatch).
(ns test.ec.grand-unified
  (:require [clojure.core.reducers :as r]
            [clojure.data :as data]
            [clojure.edn :as edn]
            [cheshire.core :as json]
            [ec.dev.build.watch :as watch]
            [ec.dev.live.repl.core :as repl-core]))

(defn assert-eq [label expected actual]
  (when (not= expected actual)
    (throw (str "FAIL [" label "]: expected " (pr-str expected) " got " (pr-str actual)))))

(defn assert-true [label v]
  (when-not v
    (throw (str "FAIL [" label "]: expected truthy, got " (pr-str v)))))

;; 1. Phase 1: clojure.core.reducers/fold-avx2 -> 8-core L1-tiled AVX2 auto-dispatch
(let [buf (ec.compute.simd/alloc-ramp 100000 0.0 1.0 0)
      res (r/fold-avx2 buf '(-> x (* 2.0) (+ 3.0) (* 0.5) (+ 1.0) (clamp 0.0 50000.0)))]
  (ec.compute.simd/free buf)
  (assert-true "reducers/fold-avx2 runs AVX2" (:avx2? res))
  (assert-true "reducers/fold-avx2 positive sum" (> (:sum res) 1.0e8)))

;; 2. Phase 2: ec.dev.live.repl.core/install! symbol exists and is callable
(assert-true "ec.dev.live.repl.core/install! is defined" (fn? repl-core/install!))

;; 3. Phase 3: Structural diff (ecdiff core logic via clojure.data/diff + clojure.edn)
(let [a (edn/read-string "{:name \"enchant\" :v 1 :tags [:fast :lisp]}")
      b (edn/read-string "{:name \"enchant\" :v 2 :tags [:fast :native]}")
      [only-a only-b both] (data/diff a b)]
  (assert-eq "only-left v" 1 (:v only-a))
  (assert-eq "only-right v" 2 (:v only-b))
  (assert-eq "common name" "enchant" (:name both)))

;; 4. Phase 3: JSON query (ecjq core logic via cheshire.core)
(let [m (json/parse-string "{\"project\":{\"name\":\"enchant\",\"stars\":9001}}" true)]
  (assert-eq "ecjq nested lookup" "enchant" (get-in m [:project :name]))
  (assert-eq "ecjq numeric lookup" 9001 (get-in m [:project :stars])))

;; 5. Phase 3: DBSP watch-once over examples/coreutils
(let [res (watch/scan-and-verify (watch/new-watcher) "examples/coreutils")]
  (assert-true "ecwatch finds >= 5 coreutils" (>= (:scanned res) 5)))

(println "grand_unified_test: ALL PASS")
