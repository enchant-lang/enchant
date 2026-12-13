(ns test.ec.runtime.slab-and-mpk-realm-test
  (:require [ec.dev.build.image :as imgb]
            [ec.dev.live.realm.policy :as rpol]
            [ec.dev.check.test]))

;; ============================================================================
;; Workstream C Verification:
;;   1. Thread-local RegionArena slab bump-allocation, cap enforcement & O(1) drop
;;   2. Opt-in Hardware MPK isolated realm (`pkey_alloc` + `pkey_mprotect` + `wrpkru`)
;;   3. Zero-copy TAG_IMMORTAL world constant freezing
;;   4. Content-addressed SHA-256 incremental `.ecimg` module planner (`ec.dev.build.image`)
;;   5. Proof-directed AARA-to-MPK tenant launcher (`ec.dev.live.realm.policy`)
;; ============================================================================

;; 1. RegionArena slab burst + O(1) bulk reclamation + hard max-heap cap enforcement
(let [ok-run  (ec.mem/slab-burst 2000 131072)
      cap-run (ec.mem/slab-burst 10000 65536)]
  (ec.dev.check.test/assert-eq! "slab burst allocated all 2,000 objs" (:allocated ok-run) 2000)
  (ec.dev.check.test/assert-eq! "slab burst did not hit cap" (:cap-enforced ok-run) false)
  (ec.dev.check.test/assert-eq! "slab burst reclaimed slabs in O(1)" (>= (:slabs-reclaimed ok-run) 1) true)
  ;; 65536 B / 32 B = 2048 objects max -> requesting 10,000 enforces hard cap!
  (ec.dev.check.test/assert-eq! "hard max_bytes cap enforced" (:cap-enforced cap-run) true)
  (ec.dev.check.test/assert-eq! "allocated exactly 2048 objs in 64KiB slab" (:allocated cap-run) 2048))

;; 2. Opt-in Hardware MPK isolated realm + proof-directed AARA heap budget
(let [tenant-src "(ns tenant.job)\n(defn work [] (loop [i 0 acc 0] (if (< i 200) (recur (+ i 1) (+ acc 5)) acc)))"
      caps       {:net false :cmd false :max-actors 4}
      res        (rpol/run-certified-tenant tenant-src caps (fn [] (+ 40 2)))
      hw         (ec.sys/hw-caps)]
  (ec.dev.check.test/assert-eq! "MPK tenant computed exact result" (:result res) 42)
  (when (:mpk hw)
    (ec.dev.check.test/assert-eq! "hardware MPK active on MPK-capable CPU" (:mpk-active res) true)
    (ec.dev.check.test/assert-eq! "hardware pkey allocated (>= 0)" (>= (:mpk-pkey res) 0) true)))

;; 3. Zero-copy TAG_IMMORTAL promotion of world constants
(def *static-routes* {:health "/health" :api ["/v1/orders" "/v1/users"]})
(let [promoted (ec.mem/freeze-world-constants!)]
  (ec.dev.check.test/assert-eq! "promoted read-only world constants" (> promoted 0) true)
  (ec.dev.check.test/assert-eq! "static routes map now TAG_IMMORTAL" (ec.mem/immortal? *static-routes*) true)
  (ec.dev.check.test/assert-eq! "immortal map still readable" (:health *static-routes*) "/health"))

;; 4. Content-addressed SHA-256 incremental `.ecimg` planner
(let [files-v1 {"a.ec" "(def cfg {:v 1})\n(defn f [x] (+ x 1))"
                "b.ec" "(defn g [x] (* x 2))"}
      p1       (imgb/plan-incremental {} files-v1)
      ;; Modify ONLY b.ec -> a.ec must hit SHA-256 cache!
      files-v2 (assoc files-v1 "b.ec" "(defn g [x] (* x 3))")
      p2       (imgb/plan-incremental (:manifest p1) files-v2)]
  (ec.dev.check.test/assert-eq! "cold build rebuilds both files" (count (:rebuild p1)) 2)
  (ec.dev.check.test/assert-eq! "cold build detected immortal candidate cfg"
                 (:immortal-candidates (get (:manifest p1) "a.ec")) ["cfg"])
  (ec.dev.check.test/assert-eq! "incremental build caches unchanged a.ec" (:cached p2) ["a.ec"])
  (ec.dev.check.test/assert-eq! "incremental build rebuilds only b.ec" (:rebuild p2) ["b.ec"]))

(println "ALL slab_and_mpk_realm_test checks passed!")
