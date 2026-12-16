(ns example.proof.program
  (:require [dev.verify.law :as law] [logic.kernel :as kernel] [logic.lean :as lean]
            [datom :as d]))

(defn restore [xs] (reverse (reverse xs)))
(def dir (first (ec.sys/argv)))
(def library (File/read! "tests/fixtures/lean/program.ndjson"))
(def graph (lean/decode library))
(def result
  (let [conn (law/open nil)]
    (try (law/check! conn "example.proof.program" "restore" library)
         (finally (d/close! conn)))))
(when-not (and (= :conditional (:status result)) (= :resolved-list-program (:semantics result)))
  (throw "Live definition was not resolved"))

;; The empty program also preserves its input. Its certificate must
;; still be rejected when supplied for two calls.
(doseq [[name pairs expected]
        [["restored" 1 {:status :checked :checked 106 :axioms []}]
         ["bad-restored" 0 {:status :unverified :checked 105 :reason :argument-type}]]]
  (let [path (str dir "/" name ".ndjson")
        proposal (law/program-proposal graph (:form result) pairs)]
    (ec.io.files/write path (lean/encode proposal))
    (let [actual (select-keys (kernel/replay-file path) (keys expected))]
      (println name (pr-str actual))
      (when-not (= expected actual) (throw "Unexpected program replay result")))))

;; An identity implementation could pass the double reversal check.
;; Compare a single live call and try substituting its unchanged input.
(defn once [xs] (reverse xs))
(def input '(-4 -4 8))
(def observation (law/observe "example.proof.program" "once" library input))
(when-not (= [:matched :single-execution '(8 -4 -4)]
             (mapv #(get observation %) [:status :scope :observed]))
  (throw "The live call did not match the program model"))
(doseq [[name output expected]
        [["observed" (:observed observation) {:status :checked :checked 106 :axioms []}]
         ["bad-observed" input {:status :unverified :checked 105 :reason :conclusion
                                :declaration ["Enchant" "observedList"]}]]]
  (let [path (str dir "/" name ".ndjson")
        proposal (law/observation-proposal graph (:form observation) input output)]
    (ec.io.files/write path (lean/encode proposal))
    (let [actual (select-keys (kernel/replay-file path) (keys expected))]
      (println name (pr-str actual))
      (when-not (= expected actual) (throw "Unexpected observation verdict")))))
