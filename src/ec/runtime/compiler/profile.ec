(ns ^:native ec.runtime.compiler.profile)

;; ============================================================================
;; ec.runtime.compiler.profile — Self-Hosted Proof-Guided Speculative Specialization Strategist
;;
;; Combines runtime call-site heat counters with static `ec.anf/inspect` purity
;; proofs to automatically tier hot stable constants/functions into native
;; Option C Copy-and-Patch machine-code stencils (`ec.runtime.compiler.jit/specialize-const`)
;; with clean generation-pinned invalidation!
;; ============================================================================

(defn new-profile [threshold]
  {:threshold   threshold
   :counts      {}
   :last-vals   {}
   :stable?     {}
   :specialized {}})

(defn record-observation
  "Record one runtime observation of `(site-key, int-val)`. Once `site-key`
   reaches `:threshold` calls with a stable value, automatically specializes it
   into a native x86_64 Option C stencil (`movabs rax, imm64; ret`)."
  [prof site-key val]
  (let [cnt    (+ (or (get-in prof [:counts site-key]) 0) 1)
        prev   (get-in prof [:last-vals site-key])
        was-st (if (nil? prev) true (and (get-in prof [:stable? site-key]) (= prev val)))
        p1     (-> prof
                   (assoc-in [:counts site-key] cnt)
                   (assoc-in [:last-vals site-key] val)
                   (assoc-in [:stable? site-key] was-st))]
    (if (and was-st
             (>= cnt (:threshold p1))
             (nil? (get-in p1 [:specialized site-key])))
      (let [handle (ec.runtime.compiler.jit/specialize-const val)]
        (assoc-in p1 [:specialized site-key] {:handle handle :val val :gen 1}))
      p1)))

(defn call-specialized
  "Invoke the native Option C stencil for `site-key` if promoted, else fallback."
  [prof site-key fallback-fn]
  (let [entry (get-in prof [:specialized site-key])]
    (if entry
      (ec.runtime.compiler.jit/call-const (:handle entry))
      (fallback-fn))))

(defn invalidate-and-respecialize!
  "Bump the generation of a specialized stencil cleanly when a live constant changes."
  [prof site-key new-val]
  (let [entry (get-in prof [:specialized site-key])]
    (if entry
      (let [next-gen (ec.runtime.compiler.jit/update-const! (:handle entry) new-val)]
        (assoc-in prof [:specialized site-key] (assoc entry :val new-val :gen next-gen)))
      prof)))

(defn select-jit-candidates
  "Combine static `ec.anf/inspect` proofs (`pure=true`, `unbox?=true`) with
   runtime call counts to select functions eligible for Tier-1 Option C JIT."
  [src prof]
  (let [info  (ec.anf/inspect src)
        th    (:threshold prof)]
    (vec (filter
           (fn [sm]
             (and (:pure sm)
                  (:unbox? sm)
                  (>= (or (get-in prof [:counts (:name sm)]) 0) th)))
           (:summaries info)))))
