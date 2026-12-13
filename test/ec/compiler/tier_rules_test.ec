(ns ec.compiler.tier-rules-test
  (:require [ec.runtime.compiler.lower :as lower]))

;; Every declared tier rule, held to this binary: each rule's pattern runs as
;; ordinary functions (arguments, inline literals, a shadowing local) over
;; every pair of pool values, past both tier-ups, in a fresh process. The
;; regex String/split bug and String/slice's negative start both failed here.

(let [results (lower/check-all)
      broken (remove #(= :checked (:verdict %)) results)]
  (assert (>= (count results) 14) "the rule table lost rules")
  (assert (empty? broken)
          (apply str "tier rules changed an answer once compiled:\n"
                 (for [r broken]
                   (str "  " (:rule r) " " (name (:verdict r)) " " (or (:detail r) "")
                        (apply str (for [w (:witnesses r)]
                                     (str "\n    " (pr-str (:shape w)) " " (pr-str (:args w)) ": "
                                          (pr-str (:first w)) " then " (pr-str (:later w)))))
                        "\n"))))
  (println (str "tier rules: " (count results) " rules, "
                (reduce + (map :cases results)) " probes, every call agrees")))
