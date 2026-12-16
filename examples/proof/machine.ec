(ns example.proof.machine
  (:require [dev.verify.affine :as affine] [logic.kernel :as kernel] [logic.lean :as lean]))

(defn first-bound [x y] (<= (* x 2) y))
(defn ceiling [a b] (<= (- b 1) -6))
(defn goal [m n] (<= (+ m m) -5))

(let [dir (first (ec.sys/argv))
      lib (File/read! (str dir "/tree.ndjson"))
      result (affine/check-machine "example.proof.machine" ["first-bound" "ceiling"] "goal"
                                   lib (kernel/policy "quot"))
      model (:model result)]
  (prn (dissoc result :model :definitions))
  (prn (select-keys model [:scope :status :checked :reason :declaration :columns]))
  (when-not (= [:conditional :integer-machine-implication :checked 1944 ["arg0" "arg1"] false]
               [(:status result) (:scope model) (:status model) (:checked model) (:columns model)
                (:compiler-proof-authority result)])
    (throw "Expected a checked integer machine implication"))
  (when-not (= :matched-live-syntax (:source-connection model))
    (throw "Expected the checked statement to match the live clauses"))
  ;; Change x+x to x-x. The implication fails for x = -3 and y = -5.
  (let [text (lean/encode (:graph model))
        bad (string/replace text "\"arg\":100867,\"fn\":30850},\"ie\":100868"
                                 "\"arg\":100867,\"fn\":30858},\"ie\":100868")
        path (str dir "/bad-machine.ndjson")]
    (when (= bad text) (throw "Missing machine goal"))
    (ec.io.files/write (str dir "/machine.ndjson") text)
    (ec.io.files/write path bad)
    (let [verdict (kernel/replay-file path (kernel/policy "quot"))]
      (prn (select-keys verdict [:status :reason :checked :declaration]))
      (when-not (= [:unverified 1943 :argument-type ["machineBound"]]
                   (mapv #(get verdict %) [:status :checked :reason :declaration]))
        (throw "Expected rejection of the changed machine operation")))))
