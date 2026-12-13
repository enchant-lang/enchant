(ns ec.compiler.tier-shadowing-test
  (:require [ec.runtime.compiler.lower :as lower]))

;; A local may shadow an operator the tier rewrites:
;;
;;   (defn probe [count x] (count x))     ; count is the caller's function
;;
;; Every call must then give what the first call gave. This reads each
;; builtin-lowering arm of emit_call in ec_vm.rs, so it covers the whole tier
;; without a declaration per operator. The pin before the local check in
;; emit_call rewrote 57 of these 64 operators from the fourth call.

(def special-forms
  #{"quote" "do" "if" "let" "let*" "loop" "loop*" "recur" "fn" "fn*"
    "def" "var" "throw" "try" "case" "deref"})

(defn emit-call-lines [path]
  (let [lines (vec (String/split (File/read! path) "\n"))
        start (first (keep-indexed (fn [i l] (when (re-find #"fn emit_call\(" l) i)) lines))
        end (first (keep-indexed (fn [i l] (when (and (> i start) (re-find #"^    fn " l)) i)) lines))]
    (subvec lines start end)))

(defn operators
  "{name arity} for unqualified operators with a lowering arm."
  [path]
  (into (sorted-map)
        (for [line (emit-call-lines path)
              :let [[_ head guard] (re-find #"^\s+((?:\"[^\"]+\"\s*\|\s*)*\"[^\"]+\")\s*(?:if\s+(.*?))?\s*=>" line)]
              :when head
              :let [n (some-> (re-find #"args\.len\(\) (?:==|>=) (\d+)" (or guard "")) second read-string)
                    gt (some-> (re-find #"args\.len\(\) > (\d+)" (or guard "")) second read-string)]
              [_ op] (re-seq #"\"([^\"]+)\"" head)
              :when (and (re-find #"^[a-z*+!<>=?-][a-z0-9*+!<>=?-]*$" op)
                         (not (contains? special-forms op)))]
          [op (cond n n gt (inc gt) :else 1)])))

(defn program [ops]
  (str "(defn outcome [f] (try [:ok (pr-str (f))] (catch e [:threw])))\n"
       (apply str
              (map-indexed
                (fn [i [op arity]]
                  (let [xs (apply str (interpose " " (map #(str "x" %) (range arity))))]
                    (str "(defn probe-" i " [" op " " xs "] (" op " " xs "))\n")))
                ops))
       "(println (pr-str (vec (keep identity [\n"
       (apply str
              (map-indexed
                (fn [i [op arity]]
                  (str "(let [rs (mapv (fn [_] (outcome #(probe-" i " (fn [& _] :mine) "
                       (apply str (interpose " " (repeat arity "1"))) "))) (range " lower/calls "))]"
                       " (when-not (apply = rs) [" (pr-str op) " (first rs) (some #(when (not= % (first rs)) %) rs)]))\n"))
                ops))
       "]))))\n"))

(let [ops (vec (operators "enchant-native/src/ec_vm.rs"))
      result (lower/run-program! (program ops))]
  (assert (>= (count ops) 50) (str "found only " (count ops) " lowering arms; did emit_call move?"))
  (assert (vector? result) (str "probe failed: " (:error result)))
  (assert (empty? result) (str "the tier rewrites a local that shadows: " (pr-str result)))
  (println (str "tier shadowing: " (count ops) " operators keep their local binding")))
