(ns example.proof.inventory (:require [logic.lean.inventory :as inventory]))

;; The manifest fingerprints names and kinds. Pin the export bytes
;; separately before comparing results from two processes.
(let [[source log reference :as args] (ec.sys/argv)
      _ (when-not (<= 1 (count args) 3)
          (throw "Expected an export path and optional audit and Nanoda log paths"))
      entries (inventory/manifest source)
      info {:total (count entries)
            :declared-axioms (mapv first (filter #(= "axiom" (second %)) entries))
            :ordered-names-and-kinds-sha256
            (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (ec.data.json/encode entries)))
            :compiler-proof-authority false}
      report (when log (inventory/reconcile entries log))
      independent (when reference (inventory/compare-reference entries (File/read! reference)))]
  (println (ec.data.json/encode (merge info report independent)))
  (when (and log (not= "checked" (:reported-status report)))
    (throw "Matched an incomplete audit")))
