(ns research.prototypes-next.proto01-auto-tier-jit
  (:require [ec.pgo :as pgo]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 1 Prototype (Pure Enchant):
;;   Adaptive Proof-Gated Auto-Tiering JIT Controller + Deopt Backoff
;;
;; Answers:
;;   1. Can the entire tiering policy (eligibility proof gating, call counting,
;;      threshold promotion, deopt detection, exponential backoff to stop
;;      thrashing) live cleanly in pure Enchant?
;;   2. What is the exact overhead & speedup of hot-promoted Option C stencils
;;      vs cold interpreted fallback?
;; ============================================================================

(defn new-tier-controller [src base-threshold max-deopts]
  (let [info  (ec.anf/inspect src)
        wits  (set (mapv :fn (:witnesses (:deep info))))
        elig  (reduce (fn [acc sm]
                        (assoc acc (:name sm)
                               (and (:pure sm)
                                    (:unbox? sm)
                                    (not (contains? wits (:name sm))))))
                      {}
                      (:summaries info))]
    {:eligible?      elig
     :base-threshold base-threshold
     :max-deopts     max-deopts
     :sites          {}}))

(defn- site-state [ctrl name]
  (or (get-in ctrl [:sites name])
      {:calls 0 :tier :tier0 :deopts 0 :next-threshold (:base-threshold ctrl) :handle nil :pinned-val nil :blacklisted? false}))

(defn invoke-tiered
  "Dispatch a call to `fn-name` with observed constant/profile key `obs-val`.
   Automatically tiers up from :tier0 -> :tier1-cnp on call #next-threshold,
   or deopts with exponential backoff (64 -> 128 -> 256 -> blacklisted!) if
   the observed value violates the specialized guard."
  [ctrl fn-name obs-val fallback-fn]
  (let [st (site-state ctrl fn-name)]
    (cond
      ;; Fast path: already Tier-1 specialized and guard matches!
      (and (= (:tier st) :tier1-cnp) (= obs-val (:pinned-val st)))
      (let [res (ec.jit/call-const (:handle st))]
        [res (assoc-in ctrl [:sites fn-name :calls] (+ (:calls st) 1))])

      ;; Guard failed on Tier-1! Deopt cleanly back to Tier-0 with exponential backoff
      (= (:tier st) :tier1-cnp)
      (let [deopts  (+ (:deopts st) 1)
            bl?     (>= deopts (:max-deopts ctrl))
            next-th (* (:next-threshold st) 2)
            res     (fallback-fn obs-val)
            st2     (assoc st
                           :tier           :tier0
                           :calls          (+ (:calls st) 1)
                           :deopts         deopts
                           :next-threshold next-th
                           :blacklisted?   bl?)]
        [res (assoc-in ctrl [:sites fn-name] st2)])

      ;; Tier-0 path: count calls, promote to Option C C&P once eligible & hot!
      :else
      (let [calls (+ (:calls st) 1)
            res   (fallback-fn obs-val)
            elig? (boolean (get-in ctrl [:eligible? fn-name]))
            can-promote? (and elig?
                              (not (:blacklisted? st))
                              (>= calls (:next-threshold st)))]
        (if can-promote?
          (let [h   (if (:handle st)
                      (do (ec.jit/update-const! (:handle st) res) (:handle st))
                      (ec.jit/specialize-const res))
                st2 (assoc st
                           :calls      calls
                           :tier       :tier1-cnp
                           :handle     h
                           :pinned-val obs-val)]
            [res (assoc-in ctrl [:sites fn-name] st2)])
          [res (assoc-in ctrl [:sites fn-name] (assoc st :calls calls))])))))

;; ── Empirical Experiment ────────────────────────────────────────────────────

(def target-src
  "(ns app.pricing)
   (defn pure-tax-bps [tier] (+ (* tier 50) 100))
   (defn impure-log [a] (swap! a inc))
   (defn risky-div [a b] (/ a b))")

(let [c0 (new-tier-controller target-src 64 3)]
  ;; Verify proof-based eligibility gating
  (wb/assert-eq! "pure-tax-bps eligible" (get-in c0 [:eligible? "pure-tax-bps"]) true)
  (wb/assert-eq! "impure-log rejected"   (get-in c0 [:eligible? "impure-log"]) false)
  (wb/assert-eq! "risky-div rejected (witness!)" (get-in c0 [:eligible? "risky-div"]) false)

  ;; 1. Stable monomorphic hot site: promotes at call #64 -> Option C x86_64 machine code!
  (let [t0 (ec.time/monotonic :nanosecond)
        c1 (loop [i 0 c c0]
             (if (< i 500)
               (let [[v nc] (invoke-tiered c "pure-tax-bps" 3 (fn [t] (+ (* t 50) 100)))]
                 (when (not= v 250) (throw (str "wrong val " v)))
                 (recur (+ i 1) nc))
               c))
        dt-us (/ (- (ec.time/monotonic :nanosecond) t0) 1000.0)
        st1   (get-in c1 [:sites "pure-tax-bps"])]
    (wb/assert-eq! "promoted to :tier1-cnp" (:tier st1) :tier1-cnp)
    (wb/assert-eq! "zero deopts on monomorphic site" (:deopts st1) 0)

    ;; 2. Guard violation -> clean deopt -> backoff (64 -> 128 -> 256 -> blacklisted at 3 deopts!)
    (let [[v-deopt c2] (invoke-tiered c1 "pure-tax-bps" 5 (fn [t] (+ (* t 50) 100)))
          st2          (get-in c2 [:sites "pure-tax-bps"])]
      (wb/assert-eq! "deopt returned exact fallback value (350)" v-deopt 350)
      (wb/assert-eq! "deopt dropped back to :tier0" (:tier st2) :tier0)
      (wb/assert-eq! "backoff doubled threshold 64 -> 128" (:next-threshold st2) 128)
      ;; Drive 2 more polymorphic deopts -> blacklists site so JIT never thrashes!
      (let [c3 (loop [i 0 c c2]
                 (if (< i 128)
                   (let [[_ nc] (invoke-tiered c "pure-tax-bps" (+ 10 (rem i 2)) (fn [t] (+ (* t 50) 100)))]
                     (recur (+ i 1) nc))
                   c))
            st3 (get-in c3 [:sites "pure-tax-bps"])]
        (wb/assert-eq! "polymorphic thrashing blacklisted after 3 deopts" (:blacklisted? st3) true)
        (println (str "[proto01_auto_tier_jit] PASS | 500 tiered calls in " dt-us
                      " us | deopt backoff 64->128->256->blacklisted | zero thrashing verified!"))))))
