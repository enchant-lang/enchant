(ns example.proof.affine
  (:require [logic.proof :as proof] [logic.proof.term :as t]
            [logic.proof.query :as q] [logic.proof.reconstruction :as r]
            [logic.lean :as lean] [logic.kernel :as kernel]))
(let [dir (first (ec.sys/argv)) base (File/read! (str dir "/transfer.ndjson"))
      x (t/variable "x" t/Int) y (t/variable "y" t/Int)
      problem (q/prove (t/le (t/add x x) (t/int -5))
                       {:assumptions [(t/le (t/mul (t/int 2) x) y) (t/le y (t/int -5))]})
      cert (:certificate (proof/produce problem))
      p (r/check-affine base ["originalBound"] problem cert kernel/propext)
      path (str dir "/bad-original.ndjson")]
  (prn (select-keys p [:status :reason :checked :columns :scope]))
  (when-not (= [:checked 801 ["x" "y"] :affine-implication]
               (mapv #(get p %) [:status :checked :columns :scope]))
    (throw "Expected a checked implication"))
  (when-not (= :reconstruction (:reason (r/check-affine base ["altered"] problem
                                                       (assoc cert :statement "changed") kernel/propext)))
    (throw "Accepted a certificate for a different statement"))
  ;; Keep the proof, but replace x+x by x in the final inequality.
  ;; The resulting implication fails at x = -3, y = -5.
  (let [text (lean/encode (:graph p))
        bad (string/replace text "\"arg\":30525,\"fn\":30526},\"ie\":30527"
                                 "\"arg\":30523,\"fn\":30526},\"ie\":30527")]
    (when (= bad text) (throw "Missing reflected goal"))
    (ec.io.files/write (str dir "/original.ndjson") text)
    (ec.io.files/write path bad)
    (let [result (kernel/replay-file path kernel/propext)]
      (prn (select-keys result [:status :reason :checked :declaration]))
      (when-not (= [:unverified 800 :conclusion ["originalBound"]]
                   (mapv #(get result %) [:status :checked :reason :declaration]))
        (throw "Expected a failed conclusion")))))
