(ns research.prototypes-wave2.proto07-mpk-mesh-policy
  (:require [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 7 Prototype (Pure Enchant QTT Linearity Transport Router):
;;   Uses `ec.anf/inspect` QTT linearity proofs (`:qtt-linear` / `:qtt-total`)
;;   to decide whether a cross-realm handoff can safely use zero-copy Hardware
;;   MPK pointer transfer (`:mpk-zero-copy`, 23.4 ns!) vs. copying TCP framing.
;; ============================================================================

(defn decide-mesh-transport
  "Inspect single-fn `fn-src` via `ec.anf/inspect` QTT linearity.
   Routes same-host + all-params-QTT-linear to `:mpk-zero-copy`,
   same-host aliased/multi-use to `:mpk-copy-on-transfer`,
   and remote-host to `:cluster-tcp`."
  [fn-src same-host?]
  (let [info  (ec.anf/inspect fn-src)
        deep  (:deep info)
        lin   (:qtt-linear deep)
        tot   (:qtt-total deep)
        lin?  (and (> tot 0) (= lin tot))]
    {:qtt-linear lin
     :qtt-total  tot
     :linear?    lin?
     :same-host  same-host?
     :transport  (cond
                   (not same-host?) :cluster-tcp
                   lin?             :mpk-zero-copy
                   :else            :mpk-copy-on-transfer)}))

(let [lin-src "(ns mesh.lin)\n(defn linear-forward [payload] (+ payload 1))"
      dup-src "(ns mesh.dup)\n(defn aliased-dup [payload] (+ payload payload))"
      r-lin-local  (decide-mesh-transport lin-src true)
      r-dup-local  (decide-mesh-transport dup-src true)
      r-lin-remote (decide-mesh-transport lin-src false)]
  (wb/assert-eq! "linear local -> zero-copy MPK" (:transport r-lin-local) :mpk-zero-copy)
  (wb/assert-eq! "aliased local -> safe copy-on-transfer" (:transport r-dup-local) :mpk-copy-on-transfer)
  (wb/assert-eq! "remote -> cluster TCP" (:transport r-lin-remote) :cluster-tcp)
  (println "[proto07_mpk_mesh_policy] PASS |"
           {:linear-local  r-lin-local
            :aliased-local r-dup-local
            :remote        r-lin-remote}))
