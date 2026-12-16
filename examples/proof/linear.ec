(ns example.proof.linear
  (:require [logic.proof :as proof] [logic.proof.term :as t]
            [logic.proof.query :as q] [logic.proof.reconstruction :as r]
            [logic.lean :as lean] [logic.kernel :as kernel]))

;; The solver handles a Boolean premise, then combines two integer bounds.
(def dir (first (ec.sys/argv)))
(def x (t/variable "x" t/Int))
(def y (t/variable "y" t/Int))
(def active (t/variable "active" t/Bool))
(def problem (q/prove (t/le x (t/int 5))
               {:assumptions [active (t/implies active (t/le (t/add x x) y)) (t/le y (t/int 10))]}))
(def base (File/read! (str dir "/linear.ndjson")))
(def certificate (:certificate (proof/produce problem)))
(defn verify [evidence policy]
  (r/check-linear base ["transitiveBound"] problem evidence policy))
(when-not (= :reconstruction (:reason (verify (assoc certificate :statement "changed") kernel/propext)))
  (throw "A certificate from another statement passed reconstruction"))
(let [denied (verify certificate {})]
  (when-not (= [:unverified :axiom ["propext"]]
               (mapv #(get denied %) [:status :reason :declaration]))
    (throw "A replay without permission for propext must stop at that axiom")))
(def result (verify certificate kernel/propext))
(when-not (= [:normalized-integer-refutation :not-established false]
             (mapv #(get result %) [:scope :source-connection :compiler-proof-authority]))
  (throw "Unexpected proof scope"))
(when-not (= [["x" "y"] ["active"]] [(:columns result) (:booleans result)])
  (throw "Unexpected parameter order"))
(def original (lean/encode (:graph result)))
;; Ten is fresh in this graph. Change y ≤ 10 to y ≤ 12 everywhere in
;; the new declaration. At x = 6 and y = 12 the proposed conclusion is false.
(def changed (string/replace original "\"natVal\":\"10\"" "\"natVal\":\"12\""))
(when (= changed original) (throw "Missing bound"))
;; The pinned graph shares each unit weight. Only the last row uses
;; weight 2. Change its predecessor from 1 to 2 in both the row and
;; its proof. The hypotheses still hold but the x coefficients no
;; longer cancel. No part of the proposition changes.
(def wrong-weight
  (-> original
      (string/replace "\"arg\":2408,\"fn\":28251" "\"arg\":11227,\"fn\":28251")
      (string/replace "\"arg\":2408,\"fn\":104}" "\"arg\":11227,\"fn\":104}")))
(def rejection {:status :unverified :checked 744 :reason :argument-type
                :declaration ["transitiveBound"]})
(doseq [[name source expected]
        [["transitive" original {:status :checked :checked 745 :axioms [["propext"]]}]
         ["bad-transitive" changed rejection]
         ["bad-weight" wrong-weight rejection]]]
  (let [path (str dir "/" name ".ndjson")]
    (ec.io.files/write path source)
    (let [actual (if (= name "transitive") result (kernel/replay-file path kernel/propext))]
      (println name (pr-str (select-keys actual [:status :checked :reason :declaration :axioms])))
      (when-not (= expected (select-keys actual (keys expected)))
        (throw "Unexpected integer certificate replay result")))))
