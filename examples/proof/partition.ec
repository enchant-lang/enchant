(ns example.proof.partition
  (:require [logic.lean.partition :as partition] [logic.lean :as lean]
            [logic.kernel :as kernel]))

;; Specialize a checked universal theorem inside Enchant. No Lean
;; process is needed to build the new term or replay the resulting file.
(let [[dir :as args] (ec.sys/argv)
      _ (when-not (= 1 (count args)) (throw "Supply the directory containing levelplan.ndjson"))
      source (File/read! (str dir "/levelplan.ndjson"))
      _ (when-not (= "829ab6bcb9b41703d6c174edd49106e672574a220cba52ba9d857cd86feb94d9"
                     (ec.io.crypto/hex-encode (ec.io.crypto/sha256 source)))
          (throw "Unexpected universe model"))
      x [:param ["A"]] two [:succ [:succ :zero]]
      base (lean/decode source)
      proposal (partition/propose base ["exampleBound"] [:imax two [:max x :zero]] [:max two x])
      _ (when-not (and (= [["A"] :leaf :leaf] (:plan proposal))
                       (= {["A"] [:nat "0"]} (:parameters proposal))
                       (nil? (partition/propose base ["invalidBound"] [:max two x] [:imax two [:max x :zero]])))
          (throw "Unexpected universe plan"))
      body (lean/encode (:graph proposal))
      damaged (string/replace body "\"arg\":14808,\"fn\":14811" "\"arg\":151,\"fn\":14811")]
  (when (= body damaged) (throw "Missing split witness"))
  (doseq [[label text verdict]
          [["bound" body {:status :checked :checked 397 :axioms []}]
           ["bad-bound" damaged {:status :unverified :checked 396 :reason :argument-type
                                 :declaration ["exampleBound"]}]]]
    (let [path (str dir "/" label ".ndjson")]
      (ec.io.files/write path text)
      (let [actual (select-keys (kernel/replay-file path {}) (keys verdict))]
        (println label (pr-str actual))
        (when-not (= verdict actual) (throw "Unexpected plan replay result"))))))
