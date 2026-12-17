(ns test.ec.compiler.prove-k08-mutation
  "K08 negative control: mutating a reconstructed piecewise linear branch proof
   body must fail logic.kernel replay without trusting any solver verdict."
  (:require [logic.proof.term :as t] [logic.proof.query :as q]
            [logic.proof :as proof] [logic.proof.reconstruction :as r]
            [logic.kernel :as kernel]))

(let [linear-base (ec.data.bytes/gunzip (File/read! "tests/fixtures/lean/linear.ndjson.gz"))
      x (t/variable "arg0" t/Int)
      y (t/variable "arg1" t/Int)
      query (q/prove (t/le x y) {:assumptions [(t/le x y)]})
      cert (:certificate (proof/produce query))
      proposal (r/propose-linear-batch linear-base
                                       [{:name ["Enchant" "Branch" "b0"]
                                         :problem query :certificate cert}])
      records (:records (:graph proposal))
      last-thm (get (peek records) "thm")
      bad-graph {:records (conj (vec (butlast records))
                                {"thm" (assoc last-thm "value" (get last-thm "type"))})}
      verdict (kernel/replay bad-graph kernel/propext)]
  (assert (= :unverified (:status verdict)))
  (assert (= ["Enchant" "Branch" "b0"] (:declaration verdict))))
