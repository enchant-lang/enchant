(ns example.proof.live-affine (:require [dev.verify.affine :as affine] [logic.kernel :as kernel] [logic.lean :as lean]))
(defn first-bound [x y] (<= (* 2 x) y))
(defn ceiling [a b] (<= b -5))
(defn goal [m n] (<= (+ m m) -5))
(let [lib (File/read! (str (first (ec.sys/argv)) "/transfer.ndjson"))
      result (affine/check "example.proof.live-affine" ["first-bound" "ceiling"] "goal" lib kernel/propext)]
  (prn (dissoc result :model :definitions))
  (let [model (:model result)]
    (when-not (= [:conditional :checked 801 ["arg0" "arg1"] false]
                 [(:status result) (:status model) (:checked model) (:columns model)
                  (:compiler-proof-authority result)])
      (throw "Expected a conditional live result with a checked model"))
    (ec.io.files/write (str (first (ec.sys/argv)) "/live-bound.ndjson") (lean/encode (:graph model)))))
