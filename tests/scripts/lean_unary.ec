(ns test.scripts.lean-unary (:require [logic.lean :as lean] [logic.kernel :as kernel]))

;; Keep the original declaration order and all name and level indices.
;; Re-intern expressions after expanding literals. A constructor chain
;; may already be present elsewhere in the same file.
(defn expand [rows]
  (let [g (lean/decode (lean/encode {:records rows}))
        names (zipmap (:names g) (range (count (:names g))))
        ids (atom {}) intern (atom {}) output (atom [])
        emit (fn [row] (or (get @intern row)
                           (let [id (count @intern)]
                             (swap! intern assoc row id)
                             (swap! output conj (assoc row "ie" id))
                             id)))
        ctor (fn [tag] (emit {"const" {"name" (get names ["Nat" tag]) "us" []}}))
        numeral (fn [text]
                  (let [n (parse-long text)]
                    (when-not (and (int? n) (<= 0 n 128) (= text (str n)))
                      (throw "Expected a small canonical numeral"))
                    (loop [i 0 t (ctor "zero")]
                      (if (= i n) t
                        (recur (inc i) (emit {"app" {"fn" (ctor "succ") "arg" t}}))))))]
    (letfn [(rewrite [v]
              (cond
                (vector? v) (mapv rewrite v)
                (map? v)
                (reduce-kv (fn [m k x]
                             (assoc m k
                               (if (contains? #{"fn" "arg" "struct" "expr" "type" "value" "body" "rhs"} k)
                                 (or (get @ids x) (throw "Unknown expression reference"))
                                 (rewrite x)))) {} v)
                :else v))]
      (doseq [row rows]
        (if-let [i (get row "ie")]
          (swap! ids assoc i (if-let [n (get row "natVal")] (numeral n)
                               (emit (rewrite (dissoc row "ie")))))
          (swap! output conj (rewrite row))))
      (lean/encode {:records @output}))))

(let [dir (first (ec.sys/argv))
      fixture #(str "tests/fixtures/lean/" % ".ndjson")
      path #(str dir "/" % ".ndjson")
      rows #(:records (lean/decode (File/read! %)))
      edit (fn [r] (case (get r "ie")
                     378 (assoc r "natVal" "5")
                     383 (assoc r "natVal" "4") r))
      all (rows (fixture "primitives"))
      end (first (keep-indexed #(when (= 139 (get-in %2 ["thm" "name"])) %1) all))]
  (doseq [[name n rejected]
          [["truncated" 31 nil] ["projection-sub" 30 "truncatedSub"]
           ["division" 192 nil] ["projection-div" 178 "divideBelow"]
           ["projection-mod" 190 "remainExact"] ["missing-increment" 179 "divideExact"]]]
    (let [source (case name
                   "truncated" (mapv edit (take (inc end) all))
                   "division" (rows (fixture name))
                   (rows (path name)))
          target (path (str "unary-" name))
          text (expand source)]
      (ec.io.files/write target text)
      (let [result (kernel/replay-file target {} 30000)
            expected (if rejected
                       {:status :unverified :checked n :declaration [rejected] :reason :conclusion}
                       {:status :checked :checked n :axioms []})
            actual (select-keys result (keys expected))]
        (prn name actual)
        (when-not (= expected actual) (throw "Unexpected constructor arithmetic verdict"))))))
