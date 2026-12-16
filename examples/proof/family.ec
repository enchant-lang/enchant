(ns example.proof.family
  (:require [logic.lean :as lean] [logic.lean.family :as family] [logic.kernel :as kernel]))

(def dir (first (ec.sys/argv)))
(def source (File/read! "tests/fixtures/lean/fieldless.ndjson"))
(def library (File/read! (str dir "/declared.ndjson")))
(defn candidate [text name]
  (family/propose text {} ["Enchant" name] library ["recoveredToken"]))

;; An invalid proof anywhere in the source prevents a proposal.
(let [bad (string/replace source "\"arg\":9,\"fn\":107" "\"arg\":3,\"fn\":107")]
  (when-not (= :source (try (candidate bad "Token") (catch Exception e (:reason (ex-data e)))))
    (throw "Expected failed source replay")))

(doseq [[name file verdict] [["Token" "token" {:status :checked :checked 568 :axioms [["propext"]]}]
                             ["Box" "bad-token" {:status :unverified :checked 567
                                                 :reason :argument-type :declaration ["recoveredToken"]}]]]
  (let [proposal (candidate source name)
        path (str dir "/" file ".ndjson")]
    (when-not (= [:proposed 12 [] false [["Enchant" name] ["Enchant" name "mk"]]]
                 (mapv #(get proposal %) [:status :source-checked :source-axioms
                                          :compiler-proof-authority :symbols]))
      (throw "Source evidence mismatch"))
    (ec.io.files/write path (lean/encode (:graph proposal)))
    (let [actual (select-keys (kernel/replay-file path kernel/propext) (keys verdict))]
      (prn name actual)
      (when-not (= actual verdict) (throw "Unexpected family verdict")))))

;; Rii has a universe parameter. Keep the derivation, but lower the
;; parameter universe in the quoted block from u+1 to u.
(let [r (family/propose (File/read! "tests/fixtures/lean/rii.ndjson") {}
                        ["Std" "Rii"] library ["recoveredRange"])
      text (lean/encode (:graph r))
      bad (string/replace text "\"arg\":32076,\"fn\":125},\"ie\":32077"
                               "\"arg\":16800,\"fn\":125},\"ie\":32077")]
  (when-not (= [3 [] [["u"]] false false]
               [(:source-checked r) (:source-axioms r) (:universes r)
                (:compiler-proof-authority r) (= text bad)])
    (throw "Unexpected polymorphic source or missing level mutation"))
  (doseq [[file body expected] [["range" text {:status :checked :checked 568 :axioms [["propext"]]}]
                                ["bad-range" bad {:status :unverified :checked 567 :reason :argument-type
                                                  :declaration ["recoveredRange"]}]]]
    (let [path (str dir "/" file ".ndjson")]
      (ec.io.files/write path body)
      (let [actual (select-keys (kernel/replay-file path kernel/propext) (keys expected))]
        (prn file actual)
        (when-not (= actual expected) (throw "Unexpected universe verdict"))))))
