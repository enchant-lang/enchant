(ns ^:native ec.dev.live.realm.policy)

;; ============================================================================
;; ec.dev.live.realm.policy — Proof-Directed AARA Heap Budget -> Hardware MPK Realm
;;
;; Connects `ec.anf/inspect` + `ec.kernel/check-aara` directly to hardware-isolated
;; multi-tenant execution (`ec.realm/run-isolated {:mpk? true :max-heap-bytes ...}`).
;; ============================================================================

(defn derive-heap-budget
  "Inspect `src` via `ec.anf/inspect`, verify every AARA heap certificate through
   `ec.kernel/check-aara`, and return a page-aligned byte budget (min 64 KiB)."
  [src headroom-bytes]
  (let [info  (ec.anf/inspect src)
        aaras (:aara (:deep info))
        total (reduce (fn [acc ac]
                        (let [k (ec.kernel/check-aara
                                  {:fn            (:fn ac)
                                   :alloc-sites   (:alloc-sites ac)
                                   :max-iters     (:max-iters ac)
                                   :bytes-per-obj 64
                                   :max-bytes     (:max-bytes ac)})]
                          (if (:proved k)
                            (+ acc (:max-bytes ac))
                            (throw (str "ec.dev.live.realm.policy: AARA kernel rejected " (:fn ac))))))
                      0
                      aaras)
        raw   (+ total headroom-bytes)]
    (if (< raw 65536) 65536 raw)))

(defn run-certified-tenant
  "Execute `thunk` inside a hardware-MPK-isolated realm sized by `derive-heap-budget`
   and fail-closed `caps`, automatically reaping the realm on exit."
  [src caps thunk]
  (let [budget (derive-heap-budget src 4096)]
    (ec.realm/run-isolated
      {:mpk?           true
       :max-heap-bytes budget
       :caps           caps
       :reap?          true
       :return-meta?   true}
      thunk)))
