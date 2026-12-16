(ns example.proof.receipt (:require [logic.kernel :as kernel] [logic.lean.receipts :as receipts]))

;; Pass the exact expected axiom set and limit followed by the log and
;; original file paths in submission order. Check the pinned bytes too.
(let [[policy limit log & paths] (ec.sys/argv)
      axioms (kernel/policy-names policy)]
  (println (ec.data.json/encode (receipts/reconcile paths log (parse-long limit) axioms))))
