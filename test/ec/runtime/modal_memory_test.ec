(ns test.ec.runtime.modal-memory-test)

;; ============================================================================
;; Modal Memory (`TAG_IMMORTAL` + FBIP Telemetry) & LoCal `PackedTree` Tests
;; ============================================================================

(defn assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " expected " got " actual))))

(defn assert-true! [label cond]
  (when (not cond)
    (throw (str "FAIL " label ": expected truthy"))))

;; 1. TAG_IMMORTAL read-only constant pool (zero atomic RC on Clone/Drop!)
(let [cfg      {:env "prod" :ports [8080 8443] :nested {:name "enchant-core-service"}}
      imm      (ec.mem/freeze-immortal cfg)
      imm-vec  (ec.mem/freeze-immortal [10 20 30])
      imm-str  (ec.mem/freeze-immortal "long-immortal-configuration-string")]
  (assert-true! "normal map not immortal" (not (ec.mem/immortal? cfg)))
  (assert-true! "frozen map is immortal" (ec.mem/immortal? imm))
  (assert-true! "frozen vec is immortal" (ec.mem/immortal? imm-vec))
  (assert-true! "frozen long str is immortal" (ec.mem/immortal? imm-str))
  ;; Equality & hash parity with normal heap values
  (assert-eq! "immortal map equals original" imm cfg)
  (assert-eq! "immortal lookup works" (:env imm) "prod")
  (assert-eq! "immortal nested lookup works" (get-in imm [:nested :name]) "enchant-core-service")
  (let [keyed {imm-str :found}]
    (assert-eq! "immortal str hashes identically to heap str"
                (get keyed "long-immortal-configuration-string") :found))
  ;; COW safety: assoc/conj on immortal value MUST NOT mutate immortal original!
  (let [updated-map (assoc imm :env "staging")
        updated-vec (conj imm-vec 40)]
    (assert-eq! "COW map has new value" (:env updated-map) "staging")
    (assert-eq! "immortal map unchanged" (:env imm) "prod")
    (assert-eq! "COW vec has new item" (count updated-vec) 4)
    (assert-eq! "immortal vec unchanged" (count imm-vec) 3)))

;; 2. Perceus FBIP + Modal telemetry via ec.mem/stats
(ec.mem/reset-fbip-stats!)
(let [v (loop [i 0 acc []]
          (if (< i 500)
            (recur (+ i 1) (conj acc i))
            acc))
      st (ec.mem/stats)]
  (assert-eq! "loop built 500 elements" (count v) 500)
  (assert-true! "immortal-objects telemetry > 0" (> (:immortal-objects st) 0))
  (assert-true! "fbip stats present" (and (>= (:fbip-reuse-hits st) 0)
                                          (>= (:fbip-clones st) 0))))

;; 3. LoCal PackedTree: zero-pointer contiguous byte-buffer AST encoding & evaluation
(let [expr   [:add [:mul [:sub 20 5] 3] [:xor 10 3]]
      packed (ec.packed/encode-expr expr)
      res    (ec.packed/eval packed)]
  ;; (20 - 5) * 3 + (10 ^ 3) = 45 + 9 = 54
  (assert-eq! "packed tree exact eval" res 54)
  ;; 4 op tags (4 B) + 5 i64 literals (5 * 9 B = 45 B) = 49 bytes flat!
  (assert-eq! "packed tree compact byte size" (ec.str/byte-size packed) 49))

(println "ALL modal_memory_test checks passed!")
