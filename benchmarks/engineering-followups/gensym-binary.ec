(ns bench.gensym-binary (:require [compiler]))

(defn sample [action names]
 (let [started (ec.core.time/monotonic-time :microsecond)
       before (elem (ec.system.process/info (ec.system.process/self) :reductions) 1)
       checksum (reduce (fn [sum name] (let [answer (action name)] (+ sum (if answer (ec.str/byte-size answer) 0)))) 0 names)]
  {:wall-us (- (ec.core.time/monotonic-time :microsecond) started)
   :reductions (- (elem (ec.system.process/info (ec.system.process/self) :reductions) 1) before)
   :calls (count names) :checksum checksum}))
(defn run []
 (assert (= :error (BeamLisp.Env/lookup (tuple "compiler" "gensym-re"))))
 (println "GENSYM_METADATA" (pr-str
   {:revision (String/trim (elem (System/cmd "git" (list "rev-parse" "HEAD")) 0))
    :compiler-key (BeamLisp.AOTCache/compiler_key) :schedulers (ec.system/info :schedulers_online)}))
 (let [parsed (BeamLisp.Env/fetch_exact! "compiler" "gensym-base")
       parser (fn [name] (BeamLisp.Ns.Rt/invoke parsed (list name)))
       regex (Regex/compile! "^(.+)__[0-9]+__auto$")
       oracle (fn [name] (let [match (Regex/run regex name)] (when match (second match))))
       names (vec (for [base ["" "x" "_" "__" "x_" "é" "💡" "\u0000" "\n" "\r"]
                       digits ["0" "01" "" "x" "١"]
                       suffix ["__auto" "__auto\n" "__auto\n\n" "__c"]]
                 (str base "__" digits suffix)))]
  (doseq [name names]
   (assert (= (oracle name) (parser name)) (str "PARSER_MISMATCH " (Kernel/inspect (ec.data.bytes/to-list name)))))
  (println "GENSYM_PARITY_OK" (count names))
  (let [ordinary (vec (map (fn [n] (str "normal-symbol-" n)) (range 1000)))
        baked (vec (map (fn [n] (str "é__base___" n "__auto")) (range 1000)))
        edge (vec (map (fn [n] (nth names (rem n (count names)))) (range 1000)))]
   (doseq [input [ordinary baked edge]] (sample oracle input) (sample parser input))
   (doseq [round (range 8)]
    (doseq [[label input] [[:ordinary ordinary] [:baked baked] [:edge edge]]]
     (doseq [[mode action] (if (even? round) [[:regex oracle] [:binary parser]] [[:binary parser] [:regex oracle]])]
      (println "GENSYM_SAMPLE" round label mode (pr-str (sample action input)))))))
  (println "GENSYM_BENCH_OK")))
(run)
