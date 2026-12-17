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
  ;; Locate Enchant.Linear.Tree.{add,sub} semantically rather than hardcoding
  ;; JSON key order or transient graph node IDs.
  (let [g (:graph model)
        text (lean/encode g)
        find-const-id (fn [target-name]
                        (some (fn [rec]
                                (when-let [ie (get rec "ie")]
                                  (when (= [:const target-name []] (lean/term g ie))
                                    ie)))
                              (:records g)))
        add-id (find-const-id ["Enchant" "Linear" "Tree" "add"])
        sub-id (find-const-id ["Enchant" "Linear" "Tree" "sub"])
        target-ie (some (fn [rec]
                          (when-let [ie (get rec "ie")]
                            (when (and (> ie 100000) (= add-id (get-in rec ["app" "fn"])))
                              ie)))
                        (reverse (:records g)))
        _ (when-not (and add-id sub-id target-ie) (throw "Missing machine goal"))
        bad-records (mapv (fn [rec]
                            (if (= target-ie (get rec "ie"))
                              (assoc-in rec ["app" "fn"] sub-id)
                              rec))
                          (:records g))
        bad (lean/encode (assoc g :records bad-records))
        path (str dir "/bad-machine.ndjson")]
    (ec.io.files/write (str dir "/machine.ndjson") text)
    (ec.io.files/write path bad)
    (let [verdict (kernel/replay-file path (kernel/policy "quot"))]
      (prn (select-keys verdict [:status :reason :checked :declaration]))
      (when-not (= [:unverified 1943 :argument-type ["machineBound"]]
                   (mapv #(get verdict %) [:status :checked :reason :declaration]))
        (throw "Expected rejection of the changed machine operation")))))
