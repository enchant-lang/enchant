(ns test.lean-differential
  (:require [logic.kernel :as kernel] [logic.lean :as lean]
            [logic.lean.inventory :as inventory]))

;; Both checkers read the exact same files, including the negative cases.
(def dir (first (ec.sys/argv)))
(def fixtures "tests/fixtures/lean/")
(def list-proof (lean/decode (File/read! (str fixtures "reverse.ndjson"))))
(def last-index (dec (count (:records list-proof))))

(defn verify! [label path policy expected & [limit]]
  (let [result (kernel/replay-file path policy (or limit 30000))
        verdict (select-keys result (keys expected))]
    (println label (pr-str verdict))
    (when-not (= expected verdict)
      (throw (ex-info "Unexpected Enchant judgment" {:case label :result verdict})))))

(def poly-policy (select-keys kernel/classical [["propext"] ["Quot" "sound"]]))

;; The direct command runs every case. CI starts one process per group
;; with disjoint output files. Keep the bundle and its mutations together.
(def group (or (second (ec.sys/argv)) "all"))
(when-not (contains? #{"all" "core" "algebra" "strings" "counterexamples" "omega" "subarray" "typing" "structures"} group)
  (throw (str "Unknown differential group " group)))
(defn selected? [g] (or (= group "all") (= group g)))

;; Stop at the first theorem. The smaller counterexample keeps exactly
;; the same expression IDs while replacing large literals by five and four.
(def primitive-rows (:records (lean/decode (File/read! (str fixtures "primitives.ndjson")))))
(def end (first (keep-indexed #(when (= 139 (get-in %2 ["thm" "name"])) %1) primitive-rows)))
(defn altered-sub! [label edits]
  (let [path (str dir "/" label ".ndjson")
        alter (fn [row]
                (if-let [[field value] (get edits (get row "ie"))]
                  (assoc-in row field value) row))]
    (ec.io.files/write path (lean/encode {:records (mapv alter (take (inc end) primitive-rows))}))
    (verify! label path {} {:status :unverified :checked 30 :declaration ["truncatedSub"]
                            :reason :conclusion})))

(def rawle (lean/decode (File/read! (str fixtures "rawle.ndjson"))))
(def operand (first (keep-indexed #(when (= 224 (get %2 "ie")) %1) (:records rawle))))
(def falsele (str dir "/falsele.ndjson"))

(doseq [[worker label source expected policy limit workers]
        [["subarray" "subarray" (str dir "/subarray.ndjson") 1637 poly-policy]
         ["omega" "powdiv" (str dir "/powdiv.ndjson") 1629 poly-policy 150000]
         ["core" "hashnode" (str dir "/hashnode.ndjson") 66 {}]
         ["core" "memo" (str dir "/memo.ndjson") 134 {}]
         ["core" "ordered" (str dir "/ordered.ndjson") 122 {} 30000 4]
         ["core" "itermpost" (str dir "/itermpost.ndjson") 515 kernel/classical]
         ["algebra" "largest" (str fixtures "largest.ndjson") 206 kernel/classical]
         ["algebra" "buildlimit" (str dir "/buildlimit.ndjson") 672 kernel/classical]
         ["algebra" "fork2" (str dir "/fork2.ndjson") 909 kernel/classical]
         ["algebra" "min64" (str dir "/min64.ndjson") 332 {}]
         ["strings" "decode2" (str dir "/decode2.ndjson") 1860 poly-policy]
         ["strings" "encode12" (str dir "/encode12.ndjson") 1533 poly-policy]
         ["counterexamples" "notnegone" (str dir "/notnegone.ndjson") 616 poly-policy]
         ["core" "native-list" (str fixtures "native-list.ndjson") 87 {}]
         ["counterexamples" "rename" (str dir "/rename.ndjson") 598 kernel/propext]
         ["counterexamples" "guard" (str dir "/guard.ndjson") 461 kernel/propext]
         ["typing" "head" (str dir "/head.ndjson") 570 kernel/propext]
         ["typing" "congr" (str dir "/congr.ndjson") 597 kernel/propext]
         ["typing" "equations" (str dir "/equations.ndjson") 658 kernel/propext]
         ["structures" "declared" (str dir "/declared.ndjson") 567 kernel/propext]
         ["structures" "suffix" (str dir "/suffix.ndjson") 92 {}]
         ["structures" "allocator" (str dir "/allocator.ndjson") 203 {}]
         ["structures" "cells" (str dir "/cells.ndjson") 284 kernel/propext]
         ["structures" "digits" (str dir "/digits.ndjson") 386 kernel/propext]
         ["structures" "unique" (str dir "/unique.ndjson") 652 kernel/propext]
         ["typing" "meter" (str dir "/meter.ndjson") 606 kernel/propext]
         ["typing" "batch" (str dir "/batch.ndjson") 373 kernel/propext]
         ["typing" "typing" (str dir "/typing.ndjson") 531 kernel/propext]
         ["core" "holder" (str fixtures "holder.ndjson") 5 {}]
         ["core" "tally" (str dir "/tally.ndjson") 133 {}]
         ["core" "bill" (str dir "/bill.ndjson") 135 {}]
         ["core" "price" (str dir "/price.ndjson") 194 kernel/propext]
         ["core" "slice" (str dir "/slice.ndjson") 860 kernel/propext]
         ["algebra" "results" (str dir "/results.ndjson") 534 kernel/propext]
         ["algebra" "pending" (str dir "/pending.ndjson") 152 {}]
         ["algebra" "reader" (str dir "/reader.ndjson") 122 {}]
         ["algebra" "stack" (str dir "/stack.ndjson") 162 {}]
         ["algebra" "edges" (str dir "/edges.ndjson") 137 {}]
         ["algebra" "erase" (str dir "/erase.ndjson") 666 kernel/propext]
         ["algebra" "eta" (str dir "/eta.ndjson") 585 kernel/propext]
         ["algebra" "fixed" (str dir "/fixed.ndjson") 158 {}]
         ["core" "scan" (str dir "/scan.ndjson") 123 {}]
         ["core" "levelnames" (str dir "/levelnames.ndjson") 439 {}]
         ["core" "levelplan" (str dir "/levelplan.ndjson") 396 {}]
         ["counterexamples" "levelsound" (str dir "/levelsound.ndjson") 351 {}]
         ["counterexamples" "sqrt" (str dir "/sqrt.ndjson") 1534 poly-policy]]]
  (when (selected? worker)
    (let [log (str dir "/" label "-audit.jsonl")
          events (atom [])
          summary (kernel/audit-file source policy (or limit 30000) #(swap! events conj %) (or workers 1))]
      (ec.io.files/write log (lean/encode {:records (conj @events {:summary summary})}))
      (let [evidence (inventory/reconcile (inventory/manifest source) log)]
        (println label (pr-str evidence))
        (when-not (and (= :checked (:status summary)) (= expected (:total evidence))
                       (= (set (keys policy)) (set (:admitted-axioms evidence))))
          (throw (str "Unexpected inventory for " label)))))))

(when (selected? "core")
  (let [path (str fixtures "fieldless.ndjson")
        bad (str dir "/bad-fieldless.ndjson")]
    (verify! "fieldless" path {} {:status :checked :checked 12 :axioms []})
    (ec.io.files/write bad (string/replace (File/read! path) "\"arg\":9,\"fn\":107" "\"arg\":3,\"fn\":107"))
    (verify! "bad-fieldless" bad {}
             {:status :unverified :checked 11 :reason :conclusion :declaration ["Enchant" "same"]}))
  ;; Same number of fields, different computation rule.
  (let [source (File/read! (str dir "/hashnode.ndjson"))
        path (str dir "/bad-hashnode.ndjson")]
    (ec.io.files/write path (string/replace source "\"rhs\":1308" "\"rhs\":1080"))
    (verify! "bad-hashnode" path {}
             {:status :unverified :checked 59 :reason :iota-equations
              :declaration ["Lean" "PersistentHashMap" "Node"]}))
  ;; Without promotion the older entry is evicted on the next rotation.
  (let [source (File/read! (str dir "/memo.ndjson"))
        changed (string/replace source "\"arg\":4184,\"fn\":4183" "\"arg\":4173,\"fn\":4183")
        path (str dir "/bad-memo.ndjson")]
    (when (= source changed) (throw "Missing eviction assertion"))
    (ec.io.files/write path changed)
    (verify! "bad-memo" path {}
             {:status :unverified :checked 133 :reason :conclusion
              :declaration ["Enchant" "Memo" "lost"]}))
  ;; A reader of the previous judgment cannot start from its predecessor's snapshot.
  (let [source (File/read! (str dir "/ordered.ndjson"))
        changed (string/replace source "\"arg\":221,\"fn\":2915" "\"arg\":223,\"fn\":2915")
        path (str dir "/bad-ordered.ndjson")]
    (when (= source changed) (throw "Missing independence assertion"))
    (ec.io.files/write path changed)
    (verify! "bad-ordered" path {}
             {:status :unverified :checked 118 :reason :conclusion
              :declaration ["Enchant" "Ordered" "blocked"]})))

(defn reject-self-proof! [label signature replacement policy n name limit]
  ;; The last type is a valid expression, but it is not a proof of itself.
  (let [source (File/read! (str dir "/" label ".ndjson"))
        changed (string/replace source signature replacement)
        path (str dir "/bad-" label ".ndjson")]
    (when (= source changed) (throw (str "Missing proof for " label)))
    (ec.io.files/write path changed)
    (verify! (str "bad-" label) path policy
             {:status :unverified :checked n :reason :conclusion :declaration name} limit)))

(when (selected? "counterexamples")
  ;; The range of the dependent product must still refer past the new local.
  (let [source (File/read! (str dir "/rename.ndjson"))
        changed (string/replace source "\"arg\":33538,\"fn\":33537" "\"arg\":33533,\"fn\":33537")
        path (str dir "/bad-rename.ndjson")]
    (when (= source changed) (throw "Missing weakened product"))
    (ec.io.files/write path changed)
    (verify! "bad-rename" path kernel/propext
             {:status :unverified :checked 597 :reason :conclusion
              :declaration ["Enchant" "Typing" "shifted"]}))
  ;; A failed comparison can influence the result just as a success can.
  (let [source (File/read! (str dir "/guard.ndjson"))
        changed (string/replace source "\"arg\":3534,\"fn\":15010" "\"arg\":1089,\"fn\":15010")
        path (str dir "/bad-guard.ndjson")]
    (when (= source changed) (throw "Missing blocked index count"))
    (ec.io.files/write path changed)
    (verify! "bad-guard" path kernel/propext
             {:status :unverified :checked 459 :reason :conclusion
              :declaration ["Enchant" "Typing" "blocked"]})))

(when (selected? "structures")
  ;; Let the largest variable collide with the first application digit.
  (let [source (File/read! (str dir "/digits.ndjson"))
        changed (string/replace source "262128" "262129")
        path (str dir "/bad-digits.ndjson")]
    (when (= source changed) (throw "Missing variable bound"))
    (ec.io.files/write path changed)
    (verify! "bad-digits" path kernel/propext
             {:status :unverified :checked 343 :reason :conclusion
              :declaration ["Enchant" "Bundle" "varHigh"]}))
  ;; A triple of maximum digits reaches 2^60 - 1.
  (let [source (File/read! (str dir "/cells.ndjson"))
        changed (string/replace source "1152921504606846976" "1152921504606846975")
        path (str dir "/bad-cells.ndjson")]
    (when (= source changed) (throw "Missing cell bound"))
    (ec.io.files/write path changed)
    (verify! "bad-cells" path kernel/propext
             {:status :unverified :checked 283 :reason :argument-type
              :declaration ["Enchant" "Bundle" "cell_bound"]}))
  ;; Publish the new bindings under the old generation's ceiling.
  (let [source (File/read! (str dir "/allocator.ndjson"))
        changed (string/replace source "\"arg\":52,\"fn\":6497" "\"arg\":52,\"fn\":4619")
        path (str dir "/bad-allocator.ndjson")]
    (when (= source changed) (throw "Missing generation ceiling mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-allocator" path {}
             {:status :unverified :checked 202 :reason :conclusion
              :declaration ["Enchant" "Bundle" "rotate"]}))
  ;; Give both keys the same proof root. The suffixes are already empty.
  (let [source (File/read! (str dir "/suffix.ndjson"))
        changed (string/replace source "\"arg\":1980,\"fn\":1977" "\"arg\":1976,\"fn\":1977")
        path (str dir "/bad-suffix.ndjson")]
    (when (= source changed) (throw "Missing empty suffix mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-suffix" path {}
             {:status :unverified :checked 91 :reason :conclusion
              :declaration ["Enchant" "Bundle" "emptySuffix"]}))
  (let [source (File/read! (str dir "/unique.ndjson"))
        changed (string/replace source "\"arg\":33522,\"fn\":14633" "\"arg\":31568,\"fn\":14633")
        path (str dir "/bad-registry.ndjson")]
    (when (= source changed) (throw "Missing canonical constructor mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-registry" path kernel/propext
             {:status :unverified :checked 651 :reason :conclusion
              :declaration ["Enchant" "Typing" "valid"]}))
  (let [source (File/read! (str dir "/unique.ndjson"))
        changed (string/replace source "\"arg\":335,\"fn\":33552" "\"arg\":337,\"fn\":33552")
        path (str dir "/bad-unique.ndjson")]
    (when (= source changed) (throw "Missing unregistered structure mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-unique" path kernel/propext
             {:status :unverified :checked 601 :reason :conclusion
              :declaration ["Enchant" "Typing" "not_registered"]}))
  ;; Replace the hidden-field declaration by the valid one, keeping
  ;; the assertion that no constructor is available.
  (let [source (File/read! (str dir "/declared.ndjson"))
        changed (string/replace source "\"arg\":1095,\"fn\":32063" "\"arg\":1095,\"fn\":32045")
        path (str dir "/bad-declared.ndjson")]
    (when (= source changed) (throw "Missing constructor telescope mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-declared" path kernel/propext
             {:status :unverified :checked 566 :reason :conclusion
              :declaration ["Enchant" "Typing" "hidden_field"]})))

(when (selected? "typing")
  ;; Let a definition enter the context-independent reduction cache.
  (let [source (File/read! (str dir "/head.ndjson"))
        changed (string/replace source "\"body\":335,\"name\":3808" "\"body\":337,\"name\":3808")
        path (str dir "/bad-head.ndjson")]
    (when (= source changed) (throw "Missing neutral context mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-head" path kernel/propext
             {:status :unverified :checked 567 :reason :argument-type
              :declaration ["Enchant" "Typing" "absent"]}))
  ;; Raising the depth allows conversion under the binder.
  (let [source (File/read! (str dir "/congr.ndjson"))
        changed (string/replace source "\"arg\":3376,\"fn\":33073" "\"arg\":13885,\"fn\":33073")
        path (str dir "/bad-congr.ndjson")]
    (when (= source changed) (throw "Missing comparison depth mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-congr" path kernel/propext
             {:status :unverified :checked 596 :reason :conclusion
              :declaration ["Enchant" "Typing" "shallow"]}))
  ;; A bucket collision must miss when a local value has changed.
  (let [source (File/read! (str dir "/equations.ndjson"))
        changed (string/replace source "\"arg\":404,\"fn\":36675" "\"arg\":406,\"fn\":36675")
        path (str dir "/bad-equations.ndjson")]
    (when (= source changed) (throw "Missing stale equation mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-equations" path kernel/propext
             {:status :unverified :checked 657 :reason :conclusion
              :declaration ["Enchant" "Typing" "collision"]}))
  ;; Three requests suffice even when two child comparisons are cache hits.
  (let [source (File/read! (str dir "/meter.ndjson"))
        changed (string/replace source "\"arg\":13442,\"fn\":25797" "\"arg\":13671,\"fn\":25797")
        path (str dir "/bad-meter.ndjson")]
    (when (= source changed) (throw "Missing request allowance mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-meter" path kernel/propext
             {:status :unverified :checked 605 :reason :conclusion
              :declaration ["Enchant" "Typing" "shortfall"]}))
  ;; Capture a caller variable under a binder by setting the shift to zero.
  (let [source (File/read! (str dir "/batch.ndjson"))
        changed (string/replace source "\"arg\":12,\"fn\":3769}" "\"arg\":683,\"fn\":3769}")
        path (str dir "/bad-batch.ndjson")]
    (when (= source changed) (throw "Missing telescope mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-batch" path kernel/propext
             {:status :unverified :checked 361 :reason :argument-type
              :declaration ["Enchant" "Typing" "cancel"]}))
  ;; Keep the function and argument. Change only the claimed codomain.
  (let [source (File/read! (str dir "/typing.ndjson"))
        changed (string/replace source "\"arg\":14297,\"fn\":26368" "\"arg\":14288,\"fn\":26368")
        path (str dir "/bad-typing.ndjson")]
    (when (= source changed) (throw "Missing typing mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-typing" path kernel/propext
             {:status :unverified :checked 529 :reason :argument-type
              :declaration ["Enchant" "Typing" "example_typed"]})))

(when (selected? "core")
  ;; The second domain would grow past the substitution limit.
  (let [source (File/read! (str fixtures "holder.ndjson"))]
    (doseq [[label before after why]
            [["bad-holder" "\"arg\":5,\"fn\":49" "\"arg\":0,\"fn\":49" :argument-type]
             ["wrong-holder" "\"value\":5}" "\"value\":1}" :conclusion]]]
      (let [changed (string/replace source before after)
            path (str dir "/" label ".ndjson")]
        (when (= source changed) (throw "Missing statement mutation"))
        (ec.io.files/write path changed)
        (verify! label path {} {:status :unverified :checked 4 :reason why
                                :declaration ["Enchant" "Statement" "check"]}))))
  ;; Replace the original fuel by the remainder in the conclusion.
  (let [source (File/read! (str dir "/tally.ndjson"))
        changed (string/replace source "\"arg\":8,\"fn\":2998" "\"arg\":5,\"fn\":2998")
        path (str dir "/bad-tally.ndjson")]
    (when (= source changed) (throw "Missing tally mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-tally" path {}
             {:status :unverified :checked 132 :reason :conclusion
              :declaration ["Enchant" "Scope" "exact_remaining"]}))
  ;; Reset only the counting traversal's starting depth to zero.
  (let [source (File/read! (str dir "/bill.ndjson"))
        changed (string/replace source "\"arg\":5,\"fn\":8084" "\"arg\":6,\"fn\":8084")
        path (str dir "/bad-bill.ndjson")]
    (when (= source changed) (throw "Missing argument charge mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-bill" path {}
             {:status :unverified :checked 134 :reason :conclusion
              :declaration ["Enchant" "Scope" "exact_bill"]}))
  ;; Always take slot zero when interpreting a variable price.
  (let [source (File/read! (str dir "/price.ndjson"))
        changed (string/replace source "\"arg\":5,\"fn\":2895" "\"arg\":6,\"fn\":2895")
        path (str dir "/bad-price.ndjson")]
    (when (= source changed) (throw "Missing argument charge mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-price" path kernel/propext
             {:status :unverified :checked 185 :reason :argument-type
              :declaration ["Enchant" "Typing" "shape_many"]}))
  ;; Leave an outer index unchanged after removing the argument slice.
  (let [source (File/read! (str dir "/slice.ndjson"))
        changed (string/replace source "\"arg\":27941,\"fn\":9560" "\"arg\":1257,\"fn\":9560")
        path (str dir "/bad-slice.ndjson")]
    (when (= source changed) (throw "Missing slot mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-slice" path kernel/propext
             {:status :unverified :checked 859 :reason :argument-type
              :declaration ["Enchant" "Typing" "slot_after"]}))
  (let [source (File/read! (str dir "/scan.ndjson"))]
    (doseq [[label before after count-ok theorem]
            [["scan" "\"body\":281,\"name\":270,\"type\":913" "\"body\":283,\"name\":270,\"type\":913" 119 "invariant"]
             ["reuse" "\"arg\":5990,\"fn\":5986" "\"arg\":5,\"fn\":5986" 122 "reuse_eq"]]]
      (let [changed (string/replace source before after)
            path (str dir "/bad-" label ".ndjson")]
        (when (= source changed) (throw "Missing scope mutation"))
        (ec.io.files/write path changed)
        (verify! (str "bad-" label) path {} {:status :unverified :checked count-ok :reason :argument-type
                                              :declaration ["Enchant" "Scope" theorem]}))))
  ;; Remove the buffer reversal. Two calls still round-trip, so the
  ;; primitive correspondence itself must catch this implementation.
  (let [source (File/read! (str fixtures "native-list.ndjson"))
        changed (string/replace source "\"arg\":850,\"fn\":845" "\"arg\":849,\"fn\":845")
        path (str dir "/bad-native-list.ndjson")]
    (when (= source changed) (throw "Missing primitive buffer reversal"))
    (ec.io.files/write path changed)
    (verify! "bad-native-list" path {} {:status :unverified :checked 84 :reason :argument-type
                                        :declaration ["Enchant" "NativeList" "primitive"]}))
  ;; Keep the conclusion about v but provide the right reading for u.
  (let [source (File/read! (str dir "/levelnames.ndjson"))
        changed (string/replace source "\"arg\":8,\"fn\":17132" "\"arg\":18,\"fn\":17132")
        path (str dir "/bad-levelnames.ndjson")]
    (when (= source changed) (throw "Missing right operand of named_bound"))
    (ec.io.files/write path changed)
    (verify! "bad-levelnames" path {} {:status :unverified :checked 437 :reason :argument-type
                                       :declaration ["Enchant" "Level" "named_bound"]}))
  (let [source (File/read! (str dir "/levelplan.ndjson"))
        changed (string/replace source "\"arg\":226,\"fn\":14767" "\"arg\":224,\"fn\":14767")
        path (str dir "/bad-levelplan.ndjson")]
    (when (= source changed) (throw "Missing run_sound premise"))
    (ec.io.files/write path changed)
    (verify! "bad-levelplan" path {} {:status :unverified :checked 395 :reason :argument-type
                                      :declaration ["Enchant" "Level" "run_sound"]})))

(when (selected? "counterexamples")
  ;; Keep the reflexivity proof and replace its expected zero with one.
  (let [source (File/read! (str dir "/notnegone.ndjson"))
        changed (string/replace source "\"arg\":20151,\"fn\":20148" "\"arg\":20145,\"fn\":20148")
        path (str dir "/wrong-complement.ndjson")]
    (when (= source changed) (throw "Missing UInt32 complement result"))
    (ec.io.files/write path changed)
    (verify! "wrong-complement" path poly-policy
             {:status :unverified :checked 615 :reason :conclusion
              :declaration ["UInt32" "not_neg_one"]}))
  ;; A missing key and a present offset of zero have different encodings.
  (let [source (File/read! (str dir "/levelsound.ndjson"))
        changed (string/replace source "\"arg\":824,\"fn\":5086" "\"arg\":5,\"fn\":5086")
        path (str dir "/bad-lookup.ndjson")]
    (when (= source changed) (throw "Missing lookup_here offset"))
    (ec.io.files/write path changed)
    (verify! "bad-lookup" path {} {:status :unverified :checked 194 :reason :conclusion
                                   :declaration ["Enchant" "Level" "lookup_here"]}))
  ;; Swap only lhs and rhs in the conclusion. Keep the original proof
  ;; and the complete zero/positive cover of the valuations.
  (let [source (File/read! (str dir "/levelsound.ndjson"))
        lhs "\"arg\":55,\"fn\":1468},\"ie\":10976"
        rhs "\"arg\":53,\"fn\":10976},\"ie\":10977"
        first-edit (string/replace source lhs "\"arg\":53,\"fn\":1468},\"ie\":10976")
        changed (string/replace first-edit rhs "\"arg\":55,\"fn\":10976},\"ie\":10977")
        path (str dir "/bad-levelsound.ndjson")]
    (when (or (= source first-edit) (= first-edit changed))
      (throw "Missing operands of cover_sound"))
    (ec.io.files/write path changed)
    (verify! "bad-levelsound" path {} {:status :unverified :checked 350 :reason :conclusion
                                       :declaration ["Enchant" "Level" "cover_sound"]})))

(when (selected? "subarray")
  (reject-self-proof! "subarray" "\"type\":78680,\"value\":80295" "\"type\":78680,\"value\":78680"
                      poly-policy 1636
                      ["_private" "Init" "Data" "Slice" "Array" "Lemmas" 0
                       "SubarrayIterator" "step_eq"] 30000))

(when (selected? "omega")
  (reject-self-proof! "powdiv" "\"type\":80680,\"value\":84136" "\"type\":80680,\"value\":80680"
                      poly-policy 1628
                      ["_private" "Init" "Data" "Nat" "Bitwise" "Lemmas" 0
                       "Nat" "two_pow_succ_sub_succ_div_two" "_proof_1_1"] 150000))

(when (selected? "core")
  (doseq [[name n theorem before after]
          [["nestedcompute" 26 "groveLeaf" "\"arg\":31,\"fn\":575" "\"arg\":13,\"fn\":575"]
           ["diamond" 48 "same" "\"name\":45,\"safety\":\"safe\",\"type\":43,\"value\":47"
                                "\"name\":45,\"safety\":\"safe\",\"type\":43,\"value\":49"]
           ["branch" 49 "oneLayer" "\"arg\":579,\"fn\":608" "\"arg\":560,\"fn\":608"]
           ["garden" 26 "visitTip" "\"arg\":2,\"fn\":586" "\"arg\":1,\"fn\":586"]
           ["nestedpairs" 21 "forkTips" "\"arg\":343,\"fn\":342" "\"arg\":2,\"fn\":342"]]]
    (let [path (str fixtures name ".ndjson")
          source (File/read! path)
          changed (string/replace source before after)
          bad (str dir "/bad-" name ".ndjson")]
      (verify! name path {} {:status :checked :checked n :axioms []})
      (when (= source changed) (throw (str "Missing mutation target for " name)))
      (ec.io.files/write bad changed)
      (verify! (str "bad-" name) bad {} {:status :unverified :checked (dec n) :reason :conclusion
                                         :declaration [theorem]})))

  (let [path (str dir "/bad-field.ndjson")
        source (File/read! (str fixtures "branch.ndjson"))
        changed (string/replace source "\"arg\":1,\"fn\":181}" "\"arg\":125,\"fn\":181}")]
    (when (= source changed) (throw "Missing dependent field"))
    (ec.io.files/write path changed)
    (verify! "bad-field" path {} {:status :unverified :checked 14 :reason :iota-equations
                                   :declaration ["Document"]}))

  (let [path (str dir "/swapped-garden.ndjson")
        source (File/read! (str fixtures "garden.ndjson"))
        swapped (-> source
                    (string/replace "\"rhs\":234" "\"rhs\":999999")
                    (string/replace "\"rhs\":283" "\"rhs\":234")
                    (string/replace "\"rhs\":999999" "\"rhs\":283"))]
    (ec.io.files/write path swapped)
    (verify! "swapped-garden" path {} {:status :unverified :checked 7 :reason :iota-equations
                                       :declaration ["Orchard"]}))

  ;; Generate two open terms over the exact same exported arithmetic.
  ;; Both checkers must prove the successor case and reject the lost step.
  (let [base (lean/decode (File/read! (str fixtures "offsetbase.ndjson")))
        nat [:const ["Nat"] []] x [:var 0] u [[:succ :zero]]
        lhs [:app [:app [:const ["Nat" "sub"] []]
                   [:app [:app [:const ["Nat" "add"] []] x] [:nat "17"]]] [:nat "16"]]]
    (doseq [[label rhs expected]
            [["offset" [:app [:const ["Nat" "succ"] []] x] {:status :checked :checked 33}]
             ["bad-offset" x {:status :unverified :checked 32 :reason :conclusion
                              :declaration ["offset"]}]]]
      (let [goal [:pi nat [:app [:app [:app [:const ["Eq"] u] nat] lhs] rhs]]
            proof [:lambda nat [:app [:app [:const ["Eq" "refl"] u] nat] rhs]]
            path (str dir "/" label ".ndjson")]
        (ec.io.files/write path (lean/encode (lean/propose base ["offset"] [] goal proof)))
        (verify! label path {} expected 1200))))

  (reject-self-proof! "itermpost" "\"type\":40891,\"value\":47064" "\"type\":40891,\"value\":40891"
                      kernel/classical 514 ["Std" "IterM" "forIn_filterMapWithPostcondition"] 30000)
  (doseq [[name n policy] [["reverse" 41 kernel/propext]
                            ["functions" 60 kernel/classical]
                            ["rawle" 24 {}]
                            ["poly" 262 poly-policy]
                            ["look" 4 {}]
                            ["primitives" 41 {}]
                            ["division" 192 {}]
                            ["wide" 197 {}]
                            ["openprod" 30 {}]
                            ["sparse" 144 {}]
                            ["universes" 2 {}]
                            ["prime" 695 kernel/propext]]]
    (verify! name (str fixtures name ".ndjson") policy {:status :checked :checked n}))

  (let [source (File/read! (str fixtures "look.ndjson"))
        path (str dir "/bad-look.ndjson")]
    (ec.io.files/write path (string/replace source "\"value\":18" "\"value\":10"))
    (verify! "bad-look" path {} {:status :unverified :checked 3 :reason :conclusion
                                 :declaration ["Nat" "add"]}))

  (doseq [[field replacement reason] [["value" 792 :conclusion]
                                      ["type" 643 :conclusion]
                                      ["levelParams" [] :unbound-universe]]]
    (let [path (str dir "/" field ".ndjson")
          changed (assoc-in list-proof [:records last-index "thm" field] replacement)]
      (ec.io.files/write path (lean/encode changed))
      (verify! field path kernel/propext
               {:status :unverified :checked 40 :declaration ["List" "reverse_reverse"]
                :reason reason})))

  (altered-sub! "wrong-number" {389 [["natVal"] "7"]})
  (altered-sub! "projection-sub" {362 [["lam" "body"] 2]
                                  378 [["natVal"] "5"] 383 [["natVal"] "4"]})

  (verify! "missing" (str fixtures "missing.ndjson") kernel/classical
           {:status :unverified :checked 4 :reason :axiom :declaration ["sorryAx"]})

  (ec.io.files/write falsele (lean/encode (assoc-in rawle [:records operand "app" "arg"] 12)))
  (verify! "falsele" falsele {} {:status :unverified :checked 23 :reason :conclusion
                                :declaration ["String" "Pos" "Raw" "le_iff"]})

  ;; Replace the proof with the proposition itself.
  (let [g (lean/decode (File/read! (str fixtures "poly.ndjson")))
        last-row (dec (count (:records g)))
        path (str dir "/badpoly.ndjson")]
    (ec.io.files/write path (lean/encode (assoc-in g [:records last-row "thm" "value"] 6533)))
    (verify! "badpoly" path poly-policy
             {:status :unverified :checked 261 :reason :conclusion
              :declaration ["Nat" "Internal" "Linear" "Expr" "denote_toPoly_go"]}))

  (let [g (lean/decode (File/read! (str fixtures "largest.ndjson")))
        pair (first (keep-indexed #(when (= 7653 (get %2 "ie")) %1) (:records g)))
        path (str dir "/shifted.ndjson")]
    (ec.io.files/write path (lean/encode (assoc-in g [:records pair "app" "arg"] 5)))
    (verify! "shifted" path kernel/classical
             {:status :unverified :checked 205 :reason :argument-type
              :declaration ["WellFounded" "partialExtrinsicFix₃_eq_partialExtrinsicFix"]}))

  ;; These are the two roots deeper than 256 in the filtered Init export.
  (verify! "repr-deep" (str dir "/repr-deep.ndjson") {} {:status :checked :checked 502})
  (let [source (str dir "/grind-deep.ndjson")
        g (lean/decode (File/read! source))
        row (first (keep-indexed #(when (= 5552 (get %2 "ie")) %1) (:records g)))
        path (str dir "/deep-wrong.ndjson")]
    (verify! "grind-deep" source kernel/propext {:status :checked :checked 37})
    (ec.io.files/write path (lean/encode (assoc-in g [:records row "app" "arg"] 7)))
    (verify! "deep-wrong" path kernel/propext
             {:status :unverified :checked 36 :reason :argument-type
              :declaration ["Lean" "Grind" "Config" "mk" "injEq"]}))

  ;; Check both proof terms in a single invocation, then repeat the second.
  ;; Nanoda separately checks the identity application. The altered proof
  ;; from the negative test must still fail after a valid local admission.
  (let [original (str fixtures "reverse.ndjson")
        path (str dir "/variant.ndjson")
        rows (:records list-proof)
        extra (conj (vec (butlast rows))
                    {"ie" 835 "lam" {"binderInfo" "default" "name" 3 "type" 792 "body" 3}}
                    {"ie" 836 "app" {"fn" 835 "arg" 834}}
                    (assoc-in (last rows) ["thm" "value"] 836))]
    (ec.io.files/write path (lean/encode {:records extra}))
    (let [result (kernel/replay-bundle [original path path] kernel/propext 30000 nil 4)
          bad (kernel/replay-bundle [original (str dir "/value.ndjson")] kernel/propext 30000 nil 4)]
      (println "bundle" (pr-str result))
      (when-not (and (= :checked (:status result)) (= 123 (:total result)) (= 104 (:checked result))
                     (= 19 (:reused result)) (= 1 (:proof-variants result))
                     (= :unverified (:status bad)) (= :conclusion (:reason bad)))
        (throw (ex-info "Unexpected proof reuse" {:positive result :negative bad})))))

  ;; Pin the matched application so a stale edit cannot pass as a rejection.
  (let [source (str dir "/add-semiring.ndjson")
        original (File/read! source)
        changed (string/replace original
                                "{\"app\":{\"arg\":2,\"fn\":30774},\"ie\":30775}"
                                "{\"app\":{\"arg\":3,\"fn\":30774},\"ie\":30775}")
        path (str dir "/bad-semiring.ndjson")]
    (when (= original changed) (throw "Missing semiring application 30775"))
    (ec.io.files/write path changed)
    (verify! "add-semiring" source poly-policy {:status :checked :checked 889})
    (verify! "bad-semiring" path poly-policy
             {:status :unverified :checked 888 :reason :argument-type
              :declaration ["Lean" "Grind" "Ring" "OfSemiring" "add" "_proof_1"]}))

  (let [rows (:records (lean/decode (File/read! (str fixtures "division.ndjson"))))]
    (doseq [[label id field value n theorem]
            [["projection-div" 4379 ["lam" "body"] 2 178 "divideBelow"]
             ["projection-mod" 4550 ["lam" "body"] 2 190 "remainExact"]
             ["missing-increment" 4351 ["app" "arg"] 990 179 "divideExact"]
             ["wrong-remainder" 4612 ["natVal"] "17" 191 "remainTail"]]]
      (let [i (first (keep-indexed #(when (= id (get %2 "ie")) %1) rows))
            path (str dir "/" label ".ndjson")]
        (ec.io.files/write path (lean/encode {:records (assoc-in rows (into [i] field) value)}))
        (verify! label path {} {:status :unverified :checked n :declaration [theorem]
                                :reason :conclusion}))))

  (let [source (str fixtures "project.ndjson")
        rows (:records (lean/decode (File/read! source)))]
    (verify! "project" source {} {:status :checked :checked 10})
    (doseq [[id body n name] [[81 59 8 "keepData"] [88 69 9 "keepTruth"]]]
      (let [i (first (keep-indexed #(when (= id (get %2 "ie")) %1) rows))
            label (str "project-" id) path (str dir "/" label ".ndjson")]
        (ec.io.files/write path (lean/encode {:records (assoc-in rows [i "lam" "body"] body)}))
        (verify! label path {} {:status :unverified :reason :projection-data
                                :checked n :declaration [name]}))))

  (let [source (File/read! (str fixtures "universes.ndjson"))
        changed (string/replace source "\"imax\":[46,32]" "\"imax\":[46,2]")
        path (str dir "/bad-universes.ndjson")]
    (when (= source changed) (throw "Missing universe guard"))
    (ec.io.files/write path changed)
    (verify! "bad-universes" path {} {:status :unverified :checked 1 :reason :conclusion
                                      :declaration ["guardedSort"]}))

  (let [source (File/read! (str fixtures "sparse.ndjson"))
        changed (string/replace source "\"arg\":1644,\"fn\":1657" "\"arg\":1644,\"fn\":1637")
        path (str dir "/bad-sparse.ndjson")]
    (when (= source changed) (throw "Missing negative coefficient"))
    (ec.io.files/write path changed)
    (verify! "bad-sparse" path {} {:status :unverified :checked 115 :reason :conclusion
                                   :declaration ["sparseCoeffs"]}))

  (let [source (File/read! (str fixtures "openprod.ndjson"))
        changed (string/replace source "\"natVal\":\"511\"" "\"natVal\":\"510\"")
        path (str dir "/bad-product.ndjson")]
    (when (= source changed) (throw "Missing open multiplier"))
    (ec.io.files/write path changed)
    (verify! "bad-product" path {} {:status :unverified :checked 29 :reason :conclusion
                                    :declaration ["openProduct"]}))

  (let [source (File/read! (str fixtures "wide.ndjson"))
        changed (string/replace source "\"natVal\":\"71\"" "\"natVal\":\"72\"")
        path (str dir "/bad-wide.ndjson")]
    (when (= source changed) (throw "Missing wide remainder"))
    (ec.io.files/write path changed)
    (verify! "bad-wide" path {} {:status :unverified :checked 196 :reason :conclusion
                                 :declaration ["wideResidue"]})))

(when (selected? "algebra")
  ;; Replace the escaping binder result with the domain atom.
  (let [source (File/read! (str dir "/fixed.ndjson"))
        changed (string/replace source "\"arg\":10945,\"fn\":10956" "\"arg\":10955,\"fn\":10956")
        path (str dir "/bad-fixed.ndjson")]
    (when (= source changed) (throw "Missing fixed mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-fixed" path {}
             {:status :unverified :checked 157 :reason :conclusion
              :declaration ["Enchant" "Scope" "escapes"]}))
  ;; Assert eta conversion despite a different domain.
  (let [source (File/read! (str dir "/eta.ndjson"))
        changed (string/replace source "\"arg\":335,\"fn\":27429" "\"arg\":337,\"fn\":27429")
        path (str dir "/bad-eta.ndjson")]
    (when (= source changed) (throw "Missing eta mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-eta" path kernel/propext
             {:status :unverified :checked 583 :reason :conclusion
              :declaration ["Enchant" "Typing" "wrongDomain"]}))
  ;; Assert that the original expression misses its own saved conversion.
  (let [source (File/read! (str dir "/erase.ndjson"))
        changed (string/replace source "\"arg\":37066,\"fn\":37065" "\"arg\":37031,\"fn\":37065")
        path (str dir "/bad-erase.ndjson")]
    (when (= source changed) (throw "Missing erase mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-erase" path kernel/propext
             {:status :unverified :checked 665 :reason :conclusion
              :declaration ["Enchant" "Typing" "collision_rejected"]}))
  ;; Drop the dependency on the argument under a projection.
  (let [source (File/read! (str dir "/edges.ndjson"))
        changed (string/replace source "\"arg\":430,\"fn\":3831" "\"arg\":428,\"fn\":3831")
        path (str dir "/bad-edges.ndjson")]
    (when (= source changed) (throw "Missing projection mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-edges" path {}
             {:status :unverified :checked 135 :reason :conclusion
              :declaration ["Enchant" "Ordered" "argument_needed"]}))
  ;; Claim success with only four ticks, one short.
  (let [source (File/read! (str dir "/stack.ndjson"))
        changed (string/replace source "\"arg\":7035,\"fn\":7028" "\"arg\":7035,\"fn\":7017")
        path (str dir "/bad-stack.ndjson")]
    (when (= source changed) (throw "Missing stack budget mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-stack" path {}
             {:status :unverified :checked 161 :reason :conclusion
              :declaration ["Enchant" "Ordered" "enough"]}))
  ;; Claim the shared parent is clear when its child reads a pending name.
  (let [source (File/read! (str dir "/reader.ndjson"))
        changed (string/replace source "\"arg\":171,\"fn\":3619" "\"arg\":173,\"fn\":3619")
        path (str dir "/bad-reader.ndjson")]
    (when (= source changed) (throw "Missing verdict mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-reader" path {}
             {:status :unverified :checked 120 :reason :conclusion
              :declaration ["Enchant" "Ordered" "shared"]}))
  ;; Assert a conflict even though neither name is pending.
  (let [source (File/read! (str dir "/pending.ndjson"))
        changed (string/replace source "\"arg\":277,\"fn\":3996" "\"arg\":275,\"fn\":3996")
        path (str dir "/bad-pending.ndjson")]
    (when (= source changed) (throw "Missing verdict mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-pending" path {}
             {:status :unverified :checked 151 :reason :conclusion
              :declaration ["Enchant" "Ordered" "unrelated"]}))
  ;; Flip the stored failure to a success in the model.
  (let [source (File/read! (str dir "/results.ndjson"))
        changed (string/replace source "\"arg\":402,\"fn\":20027" "\"arg\":404,\"fn\":20027")
        path (str dir "/bad-results.ndjson")]
    (when (= source changed) (throw "Missing verdict mutation"))
    (ec.io.files/write path changed)
    (verify! "bad-results" path kernel/propext
             {:status :unverified :checked 530 :reason :conclusion
              :declaration ["Enchant" "Typing" "blocked"]}))
  ;; Keep the shared type intact and return the binder instead of the proof.
  (let [original (File/read! (str dir "/buildlimit.ndjson"))
        changed (string/replace original "\"body\":37915," "\"body\":3,")
        path (str dir "/bad-limit.ndjson")]
    (when (= original changed) (throw "Missing buildIsLimit lambda"))
    (ec.io.files/write path changed)
    (verify! "bad-limit" path kernel/classical
             {:status :unverified :checked 671 :reason :conclusion
              :declaration ["CategoryTheory" "Limits" "HasLimitOfHasProductsOfHasEqualizers"
                            "buildIsLimit" "_proof_3"]}))

  (let [original (File/read! (str dir "/fork2.ndjson"))
        changed (string/replace original "\"body\":37213," "\"body\":3,")
        path (str dir "/bad-fork.ndjson")]
    (when (= original changed) (throw "Missing fork proof"))
    (ec.io.files/write path changed)
    (verify! "bad-fork" path kernel/classical
             {:status :unverified :checked 908 :reason :conclusion
              :declaration ["CategoryTheory" "Preadditive" "isLimitForkOfKernelFork" "_proof_2"]})))

(when (selected? "counterexamples")
  (let [original (File/read! (str dir "/encode12.ndjson"))
        changed (string/replace original "\"body\":75560," "\"body\":5,")
        path (str dir "/bad-encoder.ndjson")]
    (when (= original changed) (throw "Missing UTF-8 encoder proof"))
    (ec.io.files/write path changed)
    (verify! "bad-encoder" path poly-policy
             {:status :unverified :checked 1532 :reason :conclusion
              :declaration ["_private" "Init" "Data" "String" "Decode" 0 "String"
                            "utf8EncodeChar_eq_utf8EncodeCharFast" "_proof_1_12"]})))
