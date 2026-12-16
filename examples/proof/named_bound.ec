(ns example.proof.named-bound
  (:require [logic.lean.partition :as partition] [logic.lean :as lean]
            [logic.kernel :as kernel]))

(let [[dir :as args] (ec.sys/argv)
      _ (when-not (= 1 (count args)) (throw "Supply the directory containing levelnames.ndjson"))
      source (File/read! (str dir "/levelnames.ndjson"))
      _ (when-not (= "86f07fc6e0d2675ab3f53dad47544e1effd1791d405403a2132e60635353a33d"
                     (ec.io.crypto/hex-encode (ec.io.crypto/sha256 source)))
          (throw "Unexpected path model"))
      x [:param ["A" 1]] y [:param ["A" "1"]] two [:succ [:succ :zero]]
      result (partition/propose-named (lean/decode source) ["NamedExample"]
                                      [:imax two [:max x :zero]] [:max [:max two x] y])
      _ (when-not (= {["A" 1] [:nat "0"] ["A" "1"] [:nat "1"]} (:parameters result))
          (throw "Unexpected path numbering"))
      body (lean/encode (:graph result))
      ;; Alias both positions to the text path, leaving the goal alone.
      damaged (string/replace body "\"arg\":17325,\"fn\":17326" "\"arg\":17325,\"fn\":17324")]
  (when (= body damaged) (throw "Missing path table"))
  (doseq [[label text verdict]
          [["named-bound" body {:status :checked :checked 440 :axioms []}]
           ["bad-named-bound" damaged {:status :unverified :checked 439 :reason :argument-type
                                       :declaration ["NamedExample"]}]]]
    (let [path (str dir "/" label ".ndjson")]
      (ec.io.files/write path text)
      (let [actual (select-keys (kernel/replay-file path {}) (keys verdict))]
        (println label (pr-str actual))
        (when-not (= verdict actual) (throw "Unexpected named comparison result"))))))
