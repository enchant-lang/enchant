(ns example.proof.normalize
  (:require [logic.proof.certificate :as cert] [logic.proof.term :as t]
            [logic.proof.reconstruction :as r] [logic.proof.query :as q]
            [logic.lean :as lean] [logic.kernel :as kernel]))

;; Truncating -5/2 would admit x = -2. Check the exact floor for all x.
(let [dir (first (ec.sys/argv)) base (File/read! (str dir "/normalize.ndjson"))
      x (t/variable "x" t/Int) term (t/le (t/add x x) (t/int -5))
      p (r/check-normalization base ["roundDown"] term kernel/propext)
      verdict (select-keys p [:status :checked :reason :declaration :columns :factor :row :remainder])]
  (println "round" (pr-str verdict))
  (when-not (and (= :checked (:status p)) (= 763 (:checked p))
                 (= [(:row p)] (:atoms (cert/prepare (q/prove term))))
                 (= -3 (get-in p [:row :bound])))
    (throw "Failed to check integer rounding"))
  (let [text (lean/encode (:graph p))
        wrong (string/replace text "\"arg\":11260,\"fn\":43},\"ie\":29380"
                                  "\"arg\":2442,\"fn\":43},\"ie\":29380")
        path (str dir "/bad-round.ndjson")]
    (when (= text wrong) (throw "Missing bound mutation"))
    (ec.io.files/write (str dir "/round.ndjson") text)
    (ec.io.files/write path wrong)
    (let [result (kernel/replay-file path kernel/propext)]
      (println "bad-round" (pr-str (select-keys result [:status :checked :reason :declaration])))
      (when-not (= [:unverified 762 :argument-type ["roundDown"]]
                   (mapv #(get result %) [:status :checked :reason :declaration]))
        (throw "Unexpected integer rounding verdict")))))
